package jail

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/cgroup"
	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// Request describes one execution.
type Request struct {
	Argv   []string
	Env    map[string]string
	Cwd    string
	Policy policy.Policy
	// ID distinguishes per-exec resources (cgroup names).
	ID uint64
}

// OutputSink receives chunks of child output as they arrive. total is
// the cumulative admitted byte count for the stream including this
// chunk; truncated marks the single chunk on which the cap was hit
// (data may be non-empty and partial on that chunk). Called from pump
// goroutines; implementations must be safe for concurrent use across
// the two streams.
type OutputSink func(stream string, data []byte, total uint64, truncated bool)

// Result is the outcome of one execution.
type Result struct {
	Code            int
	Signal          int
	StdoutBytes     uint64
	StderrBytes     uint64
	StdoutTruncated bool
	StderrTruncated bool
	Enforcement     []string
	Degraded        bool
	WallMs          uint64
	TimedOut        bool
	// Cancelled reports that the helper stopped this execution rather
	// than the execution ending of its own accord — an explicit cancel,
	// or the wall-clock deadline, which climbs the same ladder (TimedOut
	// separates the two causes).
	//
	// It exists because the exit status cannot carry it. A cancelled run
	// whose payload had backgrounded its work reported `code=0 signal=0`
	// — a clean success for an execution that was forcibly truncated —
	// and `code=143` is no better in the other direction: `sh -c 'exit
	// 143'` produces it with no cancel involved. Only the helper knows,
	// and now it says so (#53).
	Cancelled bool
	// PidsMaxEvents is the number of forks the cgroup pids controller
	// denied (0 when no cgroup was attached). Diagnostic; not on the wire.
	PidsMaxEvents uint64
	// ObservedDescendantKill reports that the Darwin process-table tracker
	// delivered SIGKILL to at least one birth-matched descendant. It proves
	// only the observed cleanup case, never complete descendant ownership.
	// Diagnostic; not on the wire.
	ObservedDescendantKill bool
}

// Exec is a running jailed execution.
type Exec struct {
	cmd     *exec.Cmd
	pgid    int
	started time.Time

	// stdin is the FIFO and writer goroutine in front of the child's stdin
	// pipe. It has its own lock, so nothing here waits on a pipe write.
	stdin   *stdinQueue
	stdinW  *os.File
	reportR *os.File
	stdoutR *os.File
	stderrR *os.File

	stdout *StreamLimiter
	stderr *StreamLimiter

	mu       sync.Mutex
	esc      *Escalation
	killT    *time.Timer
	wallT    *time.Timer
	timedOut bool

	pumps  sync.WaitGroup
	feat   Features
	cgDir  string
	cg     cgroupOutcome
	mounts MountReport
	// seatbelt holds the generated macOS plan's enforcement entries. They
	// are published only when stage 2 reports from inside the profile.
	seatbelt   []string
	scratchDir string
	tracker    *processTracker
	// egress is this execution's proxy listener. It is closed as the
	// execution settles so a listener never outlives its execution.
	egress *EgressSidecar
}

// cgroupOutcome records what became of the per-exec cgroup for one
// execution: whether the policy asked for a ceiling only cgroups can
// hold, whether one was actually attached, and — when it was wanted and
// missing — why. All three are needed to report honestly, because
// "no cgroup" means nothing without "and one was asked for".
type cgroupOutcome struct {
	// ceilings names which of memory.max and pids.max the policy asked
	// for. Which, not whether: a skip that names a ceiling the policy
	// never wanted is a false statement about what was dropped.
	ceilings CgroupCeilings
	attached bool
	reason   string
}

func (c cgroupOutcome) wanted() bool { return c.ceilings.any() }

// CgroupCeilings names which of the two ceilings only cgroups can hold
// a policy asked for.
type CgroupCeilings struct {
	Mem  bool
	Pids bool
}

func (c CgroupCeilings) any() bool { return c.Mem || c.Pids }

// names renders the ceilings for a report entry, in the order
// FileWrites applies them.
func (c CgroupCeilings) names() string {
	switch {
	case c.Mem && c.Pids:
		return "memory.max and pids.max"
	case c.Mem:
		return "memory.max"
	case c.Pids:
		return "pids.max"
	}
	return "no cgroup ceiling"
}

// CgroupSkipPrefix opens every cgroup skip entry, so a reader (and the
// self-test, and CI) can recognise the layer without matching a reason
// that varies by machine.
const CgroupSkipPrefix = "cgroup-v2"

const startGateScript = `IFS= read -r _ <&5 || exit 125
exec 5<&-
exec "$@"`

// withStartGate wraps argv in a constant shell program that waits on
// fd 5, closes it, and then replaces itself with argv. The original arguments
// are positional parameters, never shell source, so model-controlled bytes do
// not cross an interpolation boundary.
func withStartGate(argv []string) []string {
	// Privileged shell mode does not grant a new privilege here. It prevents
	// startup hooks and exported functions from replacing the read builtin
	// before the shell enters the cgroup.
	wrapped := []string{"/bin/sh", "-p", "-c", startGateScript, "loom-start-gate"}
	return append(wrapped, argv...)
}

// releaseStartGate sends the one valid release token and closes the
// parent's pipe end. Closing without the token makes the shell's read fail, so
// error cleanup cannot accidentally launch the command it is trying to abort.
func releaseStartGate(release *os.File) error {
	_, writeErr := release.Write([]byte{'\n'})
	closeErr := release.Close()
	if writeErr != nil {
		return writeErr
	}
	return closeErr
}

// CgroupSkip is the enforcement-report entry the helper emits when a
// policy asked for a memory or process ceiling and no cgroup was
// attached to hold it. Surfaced to the broker as "skip:" + this string,
// which fails a full-enforcement demand — the alternative, saying
// nothing, lets a policy that demanded both ceilings pass strict
// enforcement with neither in place.
func CgroupSkip(reason string, ceilings CgroupCeilings) string {
	if reason == "" {
		reason = "no per-exec cgroup was attached"
	}
	return CgroupSkipPrefix + ": " + reason + "; " + ceilings.names() +
		" NOT applied"
}

// Start launches req under the strongest jail the environment offers.
//
// Process shape (bwrap mode):
//
//	helper ──spawn(setsid)──> [cgroup gate] ──execve──> bwrap
//	bwrap ──> loom-exec --exec (stage 2) ──execve──> target
//
// The gate exists only when a cgroup ceiling and usable delegated base both
// exist. Degraded mode drops the bwrap link. The policy travels to stage 2 as
// msgpack on fd 3 (the same contract the spec gives the helper itself); stage 2
// sends its enforcement report back on fd 4 and then execs, so the
// seccomp/Landlock/rlimit state it built persists into the target. The whole
// subtree lives in one fresh session/pgroup owned by the direct child;
// cancellation and cleanup signal the group, never a single pid — an orphaned
// grandchild is still ours to kill.
func Start(req Request, feat Features, selfExe string, sink OutputSink) (*Exec, error) {
	if len(req.Argv) == 0 {
		return nil, fmt.Errorf("jail: empty argv")
	}

	polBytes, err := policy.Encode(req.Policy)
	if err != nil {
		return nil, err
	}

	// fd 3: policy for stage 2. Written fully before the child starts;
	// SandboxPolicyV1 is far below pipe capacity, so this cannot block.
	policyR, policyW, err := os.Pipe()
	if err != nil {
		return nil, fmt.Errorf("jail: policy pipe: %w", err)
	}
	if _, err := policyW.Write(polBytes); err != nil {
		policyR.Close()
		policyW.Close()
		return nil, fmt.Errorf("jail: write policy: %w", err)
	}
	policyW.Close()

	// fd 4: enforcement report from stage 2.
	reportR, reportW, err := os.Pipe()
	if err != nil {
		policyR.Close()
		return nil, fmt.Errorf("jail: report pipe: %w", err)
	}

	// Stage 2 is told whether the tmpfs scratch is really mounted,
	// because its Landlock rules have to grant write on it and it cannot
	// see the mount namespace it was placed in. Only the bwrap branch
	// below mounts one, so every other branch says no.
	var stage2ProxyArgs []string
	stage2Argv := func(scratchMounted bool) []string {
		argv := []string{selfExe, "--exec", "--cwd", req.Cwd}
		if scratchMounted {
			argv = append(argv, ScratchMountedFlag)
		}
		// The proxy flags name how stage 2 reaches the proxy: on Linux they
		// start a relay, on macOS they carry the entry to restate. They are
		// the helper's own values and precede the payload's argv.
		argv = append(argv, stage2ProxyArgs...)
		return append(append(argv, "--"), req.Argv...)
	}
	// The bwrap and Seatbelt branches build their own stage 2 argv after the
	// proxy flags are known; this snapshot is the one the unsupported-platform
	// branch execs, where proxy mode has already been refused.
	stage2 := stage2Argv(false)

	var argv []string
	var mounts MountReport
	var seatbelt []string
	var scratchDir string
	removeScratch := true
	handedOver := false
	defer func() {
		if removeScratch && scratchDir != "" {
			_ = os.RemoveAll(scratchDir)
		}
	}()
	// A required mount whose source is absent refuses the execution
	// before any jail is built, on every platform. The sender asked for
	// that path specifically — the cap socket is the motivating case —
	// and a jail that quietly lacks it fails later as a satellite that
	// never connects, which is the anonymous failure protocol-change/004
	// exists to prevent. See MissingRequiredMounts.
	if bad := MissingRequiredMounts(req.Policy); len(bad) > 0 {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		return nil, fmt.Errorf("jail: the policy requires %s to be "+
			"mounted into the jail, and the source does not exist on "+
			"this host; create the path or mark the mount optional",
			strings.Join(bad, ", "))
	}

	// Loopback mode is a seccomp program that admits TCP sockets, and
	// what keeps those sockets off the host network is the fresh network
	// namespace bwrap creates. Seatbelt has no such namespace, and the
	// degraded Linux path (no bwrap) runs in the host's, so there the
	// filter alone would hand out host sockets. Refused, never narrowed.
	if req.Policy.Network.Mode == policy.NetworkLoopback &&
		feat.Platform.GOOS == "linux" && feat.BwrapPath != "" &&
		!feat.LoopbackReady {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		return nil, fmt.Errorf("jail: network mode loopback requires bwrap "+
			"with its own user namespace, no nested user namespaces and no "+
			"capabilities, and that is not available here (%s); refusing "+
			"to run it with less", feat.LoopbackReason)
	}
	if req.Policy.Network.Mode == policy.NetworkLoopback &&
		!(feat.Platform.GOOS == "linux" && feat.BwrapPath != "") {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		return nil, fmt.Errorf("jail: network mode loopback needs a fresh " +
			"network namespace, which only the Linux bubblewrap jail " +
			"provides; refusing to run it on this platform or in degraded mode")
	}

	// The loopback filter is the only thing that limits the sockets the
	// jail may open, and stage 2 skips a missing seccomp filter and execs
	// anyway. Without filtering the mode would hand out every socket.
	if req.Policy.Network.Mode == policy.NetworkLoopback && !feat.Seccomp {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		return nil, fmt.Errorf("jail: network mode loopback needs seccomp " +
			"filtering, which is not available here; refusing to run it " +
			"without the socket filter")
	}

	var egress *EgressSidecar
	if req.Policy.Network.Mode == policy.NetworkProxy {
		// The proxy is the only way out, so proxy mode runs nowhere the
		// jail cannot keep a direct socket from the host network: Linux
		// under bubblewrap with the seccomp loopback program, or macOS
		// under Seatbelt. Each is refused by name, never narrowed to a
		// weaker jail that would still report a proxy.
		if refusal := egressRefusal(feat); refusal != "" {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, errors.New(refusal)
		}

		// An invalid host glob, or a `proxy` address this helper does not
		// serve, refuses the execution before a listener is started.
		sidecar, err := newEgressSidecar(req.Policy)
		if err != nil {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, err
		}
		egress = sidecar
		// Every refusal between here and the Exec below owns the listener
		// it just started; the Exec takes it over once the child is running.
		defer func() {
			if !handedOver {
				egress.Close()
			}
		}()
	}

	switch {
	case feat.Platform.GOOS == "linux" && feat.BwrapPath != "":
		// The mount plan is built from a policy whose protected paths
		// have been resolved through their symlinks; see resolveProtected.
		jailed := req.Policy
		jailed.Protected = resolveProtected(req.Policy.Protected)
		kinds := statKinds(jailed.Protected)

		// A protected entry covering the helper binary masks the very
		// executable stage 2 is, so bwrap builds the namespace and then
		// fails with an anonymous `execvp failed` for a path the payload
		// never chose. The policy is refused here instead, naming the
		// entry; see HelperUnderProtected.
		if prot := HelperUnderProtected(jailed.Protected, selfExe); prot != "" {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, fmt.Errorf("jail: protected path %s covers the "+
				"helper binary %s, and the jail runs that binary as its "+
				"own stage 2, so the mask would leave nothing to exec; "+
				"remove the entry from protected or install the helper "+
				"outside it", prot, selfExe)
		}

		// In proxy mode the proxy's socket reaches the jail as a mount the
		// helper supplies, not as a policy mount: the broker did not send
		// it, so it must not be counted among the mounts it did. It rides
		// in the explicit phase, after the masks and the scratch tmpfs,
		// which is what keeps the socket visible inside the jail.
		var helperMounts []MountOp
		if egress != nil {
			// On Linux the proxy is carried across the namespace boundary
			// by a mount of its socket and a relay stage 2 starts; on macOS
			// neither exists and the Seatbelt profile is the whole wire.
			if m := egress.SocketMount(); m.Class == ClassHelperMount {
				helperMounts = append(helperMounts, m)
			}
			stage2ProxyArgs = egress.RelayArgs()
		}

		plan := mountPlanWithSystemRoots(jailed, kinds, selfExe,
			systemRootsFor(jailed, SystemRoots), helperMounts...)

		// A PathMissing protected path bwrap cannot actually mask —
		// creating its mount point needs write access to the parent
		// directory, and the plan leaves that parent read-only — refuses
		// the whole jail with a bare `Can't mkdir parents for PATH:
		// Read-only file system` and exit 1, no different from the
		// payload's own command failing. `~/.ssh`, a default protected
		// path, hits this on any policy that does not also grant write
		// under $HOME: the ordinary case, not an edge one (#60). Loom
		// refuses in its own words, naming the path, before bwrap ever
		// runs; see UnmountableProtected and the "which path lists
		// tolerate a missing path" comment in bwrap.go.
		if bad := UnmountableProtected(kinds, plan); len(bad) > 0 {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, fmt.Errorf("jail: protected path(s) %s do not "+
				"exist and the region covering their parent directory is "+
				"not writable, so bwrap cannot create the mask for them; "+
				"grant write under the parent directory or remove the "+
				"entry from protected", strings.Join(bad, ", "))
		}

		// The same anonymity from the other direction: a
		// `writable_roots` entry or a host-path `scratch` that is not
		// on this host has nothing for `--bind` to bind from, and bwrap
		// refuses with a bare `Can't bind mount SRC: No such file or
		// directory` and exit 1. Refusing is the decision, not the
		// defect — a tool that believes it has write access it does not
		// have is a correctness hazard — so what this adds is the
		// diagnosis (#63). See MissingMountSources.
		if bad := MissingMountSources(jailed); len(bad) > 0 {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, fmt.Errorf("jail: the policy asks to bind %s "+
				"read-write, and bwrap requires the source of a "+
				"read-write bind to exist; create the path on this "+
				"host or remove the entry from the policy",
				strings.Join(bad, ", "))
		}

		// Audited here, reported only if stage 2 later proves the plan
		// was actually executed. See mounts.go for both halves.
		mounts = AuditMounts(jailed, plan)
		argv = append([]string{feat.BwrapPath}, bwrapArgsForPlan(jailed, plan)...)
		argv = append(argv, stage2Argv(jailed.ScratchIsTmpfs())...)
	case feat.Platform.GOOS == "darwin":
		if feat.SeatbeltPath != SeatbeltExecutable {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, fmt.Errorf("jail: macOS Seatbelt is unavailable at %s; "+
				"refusing to run without a filesystem and network jail",
				SeatbeltExecutable)
		}
		if req.Policy.ScratchIsTmpfs() {
			scratchDir, err = os.MkdirTemp(SeatbeltScratchParent, "loom-exec-scratch-")
			if err != nil {
				policyR.Close()
				reportR.Close()
				reportW.Close()
				return nil, fmt.Errorf("jail: create private macOS scratch: %w", err)
			}
			if err := os.Chmod(scratchDir, 0o700); err != nil {
				policyR.Close()
				reportR.Close()
				reportW.Close()
				return nil, fmt.Errorf("jail: protect private macOS scratch: %w", err)
			}
		}
		plan := seatbeltPlanWithProxy(req.Policy, scratchDir, selfExe, egressProxyPort(egress))
		// Stage 2 restates the helper's listener from inside the profile.
		stage2ProxyArgs = egressAppliedArgs(egress)
		// The argv is built after the proxy flags are set, not from the
		// snapshot taken before this switch: a snapshot built earlier carries
		// no --egress-port, and stage 2 would then never learn the port and
		// never report the proxy layer.
		argv = plan.Args(stage2Argv(false))
		seatbelt = plan.Enforcement(req.Policy.Network.Mode)
	default:
		// No jail on this platform runs stage 2 through a wrapper, so the
		// payload's argv is stage 2's own. Proxy mode is refused above on
		// every platform that reaches this branch, so there is no proxy
		// flag that a snapshot could have missed.
		argv = stage2
	}

	var cg cgroupOutcome
	if feat.Platform.GOOS == "linux" {
		cg.ceilings = CgroupCeilings{
			Mem:  req.Policy.Limits.MemBytes > 0,
			Pids: req.Policy.Limits.Pids > 0,
		}
	}
	if cg.wanted() {
		cg.reason = feat.CgroupReason
	}

	// A delegated base plus a requested ceiling makes the start gate
	// load-bearing. The shell is the only process allowed to start before
	// cgroup.Enter, and it can only perform the builtin read while blocked. Once
	// moved, it execs argv without forking, so bwrap and every payload descendant
	// are born in the per-exec cgroup.
	var gateR, gateW *os.File
	if feat.Platform.GOOS == "darwin" || feat.CgroupDir != "" && cg.wanted() {
		gateR, gateW, err = os.Pipe()
		if err != nil {
			policyR.Close()
			reportR.Close()
			reportW.Close()
			return nil, fmt.Errorf("jail: cgroup start gate: %w", err)
		}
		argv = withStartGate(argv)
	}

	// The payload's PATH is rebuilt rather than forwarded as the broker
	// sent it: BuildPath (internal/jail/env.go) folds the requested PATH
	// and the helper's own inherited PATH — the daemon's, which is where
	// the operator's toolchain actually lives — in with a fixed floor,
	// filtered to existing directories outside everything the jail makes
	// writable. The request leads because it is the half that can name a
	// bundled toolchain the daemon's PATH has never heard of, and it is
	// harness-authored rather than model-authored, so folding it in keeps
	// PATH resolution out of the model's reach. This runs
	// unconditionally; FilterEnv still drops the result unless "PATH" is
	// in the policy's env_allow, so a policy that never allowed PATH
	// still sees none.
	writableRoots := pathExcludedRoots(req.Policy, feat.Platform.GOOS)
	if scratchDir != "" {
		writableRoots = append(writableRoots, scratchDir)
	}
	env := make(map[string]string, len(req.Env)+1)
	for k, v := range req.Env {
		env[k] = v
	}
	env["PATH"] = strings.Join(
		BuildPath(req.Env["PATH"], os.Getenv("PATH"), writableRoots), ":",
	)

	// Only the helper knows the private directory created for this call.
	// Replace any caller value, including when no scratch exists, before
	// filtering: the policy must still grant the name, and a degraded jail
	// must not advertise a caller's path as helper-provided scratch.
	delete(env, scratchEnv)
	if scratch := executionScratch(req.Policy, feat, scratchDir); scratch != "" {
		env[scratchEnv] = scratch
	}

	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Env = FilterEnv(env, req.Policy.EnvAllow)
	if egress != nil {
		// Added after the filter, so env_allow cannot withhold the proxy's
		// own address: a proxy mode whose payload cannot find the proxy is
		// a mode with no route. The broker still decides every other name.
		cmd.Env = append(cmd.Env, egress.Env()...)
	}
	// Start in the directory the request named rather than in whatever
	// the helper's own working directory happens to be. Stage 2 chdirs
	// there itself, but the outer process is inside the jail already on
	// Darwin, and an inherited working directory the profile does not
	// grant makes every `getcwd(3)` in the payload fail: measured as
	// `shell-init: error retrieving current directory` from /bin/sh, and
	// as `cannot start loader` from an `erl` whose launcher script cds to
	// its own directory. Under the old host-readable base view no working
	// directory could be outside the jail, so this never came up.
	//
	// A working directory that is not on this host stays unset, so the
	// refusal is still stage 2's `chdir` naming the path rather than an
	// opaque failure to spawn.
	if fi, err := os.Stat(req.Cwd); err == nil && fi.IsDir() {
		cmd.Dir = req.Cwd
	}
	// New session ⇒ new process group with pgid = child pid, and no
	// controlling terminal. Everything the jail spawns stays in this
	// group unless it setsids itself — and bwrap's PID namespace covers
	// even that escape in non-degraded mode.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	cmd.ExtraFiles = []*os.File{policyR, reportW} // fds 3 and 4
	if gateR != nil {
		cmd.ExtraFiles = append(cmd.ExtraFiles, gateR) // fd 5
	}

	stdinR, stdinW, err := os.Pipe()
	if err != nil {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		if gateR != nil {
			gateR.Close()
			gateW.Close()
		}
		return nil, fmt.Errorf("jail: stdin pipe: %w", err)
	}
	stdoutR, stdoutW, err := os.Pipe()
	if err != nil {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		stdinR.Close()
		stdinW.Close()
		if gateR != nil {
			gateR.Close()
			gateW.Close()
		}
		return nil, fmt.Errorf("jail: stdout pipe: %w", err)
	}
	stderrR, stderrW, err := os.Pipe()
	if err != nil {
		policyR.Close()
		reportR.Close()
		reportW.Close()
		stdinR.Close()
		stdinW.Close()
		stdoutR.Close()
		stdoutW.Close()
		if gateR != nil {
			gateR.Close()
			gateW.Close()
		}
		return nil, fmt.Errorf("jail: stderr pipe: %w", err)
	}
	cmd.Stdin = stdinR
	cmd.Stdout = stdoutW
	cmd.Stderr = stderrW

	if err := cmd.Start(); err != nil {
		for _, f := range []*os.File{policyR, reportR, reportW, stdinR, stdinW, stdoutR, stdoutW, stderrR, stderrW, gateR, gateW} {
			if f == nil {
				continue
			}
			f.Close()
		}
		return nil, fmt.Errorf("jail: start: %w", err)
	}
	// Close the parent's copies of the child-held ends so pipe EOFs
	// track the child subtree's lifetime, not ours.
	policyR.Close()
	reportW.Close()
	stdinR.Close()
	stdoutW.Close()
	stderrW.Close()
	if gateR != nil {
		gateR.Close()
	}

	var tracker *processTracker
	if feat.Platform.GOOS == "darwin" {
		tracker, err = startProcessTracker(cmd.Process.Pid)
		if err != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			_ = cmd.Wait()
			stdinW.Close()
			reportR.Close()
			stdoutR.Close()
			stderrR.Close()
			if gateW != nil {
				gateW.Close()
			}
			return nil, err
		}
	}

	e := &Exec{
		cmd:        cmd,
		pgid:       cmd.Process.Pid, // Setsid ⇒ pgid == child pid
		started:    time.Now(),
		stdin:      newStdinQueue(stdinW),
		stdinW:     stdinW,
		reportR:    reportR,
		stdoutR:    stdoutR,
		stderrR:    stderrR,
		stdout:     NewStreamLimiter(req.Policy.Limits.OutputBytes),
		stderr:     NewStreamLimiter(req.Policy.Limits.OutputBytes),
		esc:        NewEscalation(KillGrace),
		feat:       feat,
		cg:         cg,
		mounts:     mounts,
		seatbelt:   seatbelt,
		scratchDir: scratchDir,
		tracker:    tracker,
		egress:     egress,
	}
	handedOver = true

	// Best-effort cgroup membership: configure and enter the blocked shell,
	// then release it to exec the real argv. Setup or Enter failure still
	// releases degraded execution, with the reason retained for Enforcement.
	if feat.CgroupDir != "" && e.cg.wanted() {
		name := "exec-" + strconv.FormatUint(req.ID, 10) + "-" + strconv.Itoa(cmd.Process.Pid)
		candidate := filepath.Join(feat.CgroupDir, name)
		dir, err := cgroup.Setup(feat.CgroupDir, name, cgroup.LimitsView{
			MemBytes: req.Policy.Limits.MemBytes,
			Pids:     req.Policy.Limits.Pids,
		})
		switch {
		case err != nil:
			e.cg.reason = err.Error()
			_ = cgroup.Cleanup(candidate)
		default:
			if err := cgroup.Enter(dir, cmd.Process.Pid); err == nil {
				e.cgDir = dir
				e.cg.attached = true
			} else {
				e.cg.reason = err.Error()
				_ = cgroup.Cleanup(dir)
			}
		}
	}
	if gateW != nil {
		if err := releaseStartGate(gateW); err != nil {
			_ = syscall.Kill(-e.pgid, syscall.SIGKILL)
			if e.tracker != nil {
				e.tracker.close()
			}
			_ = e.cmd.Wait()
			e.stdinW.Close()
			e.reportR.Close()
			stdoutR.Close()
			stderrR.Close()
			if e.cgDir != "" {
				_ = cgroup.Cleanup(e.cgDir)
			}
			return nil, fmt.Errorf("jail: release cgroup start gate: %w", err)
		}
	}

	e.pumps.Add(2)
	go e.pump("stdout", stdoutR, e.stdout, sink)
	go e.pump("stderr", stderrR, e.stderr, sink)

	if wall := req.Policy.Limits.WallSeconds; wall > 0 {
		e.wallT = time.AfterFunc(time.Duration(wall)*time.Second, func() {
			e.mu.Lock()
			e.timedOut = true
			e.mu.Unlock()
			e.Cancel()
		})
	}

	removeScratch = false
	return e, nil
}

// pump moves one output stream from the child to the sink, enforcing
// the truncation cap. After the cap it keeps reading and discards so
// the child never blocks on a full pipe.
func (e *Exec) pump(name string, r *os.File, lim *StreamLimiter, sink OutputSink) {
	defer e.pumps.Done()
	defer r.Close()
	buf := make([]byte, 32*1024)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			allow, justTruncated := lim.Admit(n)
			if allow > 0 || justTruncated {
				chunk := make([]byte, allow)
				copy(chunk, buf[:allow])
				sink(name, chunk, lim.Admitted(), justTruncated)
			}
		}
		if err != nil {
			return // EOF or read error: stream is over either way
		}
	}
}

// WriteStdin queues a stdin chunk for the child; eof closes the child's
// stdin once everything queued before it has been written. Writes after
// eof are rejected.
//
// It returns when the chunk is accepted, not when the child has read it:
// the pipe write happens on the execution's writer goroutine (stdin.go),
// because the caller is the helper's frame loop and a payload that does not
// read stdin would otherwise hold it, and Cancel with it, behind a full
// pipe. Saturated queues refuse admission immediately so sibling control
// traffic remains serviceable. A failed
// write is reported by the next call, since the failing chunk was already
// accepted.
func (e *Exec) WriteStdin(data []byte, eof bool) error {
	return e.stdin.put(data, eof)
}

// Cancel starts (or re-requests, idempotently) TERM→KILL escalation of
// the child's process group.
//
// The two rungs are addressed differently, and cancel.go is the whole
// argument for why: TERM goes to the payload and spares the jail's
// scaffolding, because killing the bwrap supervisor tears the PID
// namespace down and turns the grace into an instant SIGKILL for
// everything inside it. KILL goes to the group, because at that point
// demolishing the cage is the point.
func (e *Exec) Cancel() {
	e.mu.Lock()
	defer e.mu.Unlock()
	now := time.Now()
	if e.esc.Cancel(now) == SigTerm {
		e.term()
		deadline, _ := e.esc.KillDeadline()
		e.killT = time.AfterFunc(deadline.Sub(now), func() {
			e.mu.Lock()
			defer e.mu.Unlock()
			if e.esc.Tick(time.Now()) == SigKill {
				if e.tracker != nil {
					e.tracker.signal(syscall.SIGKILL)
				}
				_ = syscall.Kill(-e.pgid, syscall.SIGKILL)
			}
		})
	}
}

// term delivers the TERM rung. In degraded mode the group leader is the
// payload itself and the whole group is the right addressee; under bwrap
// the leader is the supervisor, which must be spared, and the payload is
// found by descent rather than by process group — a group is something
// a payload can leave with one syscall, and descent is not (see
// cancel.go). A selection that comes back empty — no procfs, a race
// before the payload appeared — falls back to the group, because a TERM
// that was silently not sent is worse than one sent too widely: the
// caller would wait out a grace nobody was asked to use.
//
// A non-empty selection is not by itself evidence that the scan saw the
// whole jail, and #135 is what that costs: one row lost to a transient
// `/proc` read failure orphans the payload subtree from the walk while
// some unrelated descendant keeps the answer non-empty, so TERM lands on
// the wrong subset and the grace runs out with nobody having been asked
// to stop. The selection is therefore checked against the payload roots
// the kernel reports directly, and a live root it does not contain
// demotes it to the same whole-group fallback an empty one takes.
func (e *Exec) term() {
	if e.feat.BwrapPath != "" {
		targets := TermTargets(scanProcesses(), e.pgid)
		if len(targets) > 0 &&
			termTargetsAreTrusted(targets, payloadRoots(e.pgid)) {

			for _, pid := range targets {
				_ = syscall.Kill(pid, syscall.SIGTERM)
			}
			return
		}
	}
	if e.tracker != nil {
		// Darwin has no PID namespace. The process group reaches every
		// ordinary descendant immediately; the tracker additionally reaches
		// descendants that escaped it with setsid. Neither is a substitute for
		// the other, so TERM must cover both sets.
		e.tracker.signal(syscall.SIGTERM)
		_ = syscall.Kill(-e.pgid, syscall.SIGTERM)
		return
	}
	_ = syscall.Kill(-e.pgid, syscall.SIGTERM)
}

// outputDrainGrace preserves output already in the pipes after the process
// sweep without letting an untracked escapee hold Wait open forever.
const outputDrainGrace = 500 * time.Millisecond

// Wait blocks until the direct child exits, then sweeps the process group and
// drains the output pumps. Order matters: waitpid first, then SIGKILL, then a
// bounded drain. Linux PID namespaces normally close every writer. Darwin's
// sampled tracker cannot promise that, so the parent closes its read ends when
// the grace expires and turns an escaped writer into a broken pipe instead of
// an unbounded helper hang.
func (e *Exec) Wait() Result {
	res, release := e.Settle()
	release()
	return res
}

// Settle is Wait with the per-exec cgroup's removal handed back as
// release rather than performed. Removal waits for the jail's killed
// namespace builder to leave the cgroup (see cgroup.Cleanup), about 50 ms
// per execution on a Linux host, and a caller that reports the result
// first keeps that teardown off the critical path of whoever is waiting
// for the report. The caller must call release exactly once.
func (e *Exec) Settle() (Result, func()) {
	err := e.cmd.Wait()

	observedDescendantKill := false
	if e.tracker != nil {
		observedDescendantKill = e.tracker.signal(syscall.SIGKILL)
		e.tracker.close()
	}
	// The direct child is gone; anything left in the group is an orphan
	// (and in bwrap mode the dying PID namespace has already taken the
	// whole subtree with it). ESRCH is the happy case.
	_ = syscall.Kill(-e.pgid, syscall.SIGKILL)

	e.waitForOutputPumps()

	e.mu.Lock()
	if e.wallT != nil {
		e.wallT.Stop()
	}
	if e.killT != nil {
		e.killT.Stop()
	}
	e.esc.Exited()
	cancelled := e.esc.Cancelled()
	timedOut := e.timedOut
	e.mu.Unlock()

	// Closing the pipe is also what interrupts a stdin write blocked on a
	// payload that never read, so abandon both closes and joins the writer.
	// It sits before Settle returns, hence before the exit frame and before
	// the server's waitDone, so no writer outlives its execution.
	_ = e.stdin.abandon()

	s2 := readStage2Report(e.reportR)
	e.reportR.Close()

	var pidsMax uint64
	release := func() {}
	if e.cgDir != "" {
		pidsMax = cgroup.ReadPidsEventsMax(e.cgDir)
		dir := e.cgDir
		release = func() { _ = cgroup.Cleanup(dir) }
	}
	if e.scratchDir != "" {
		_ = os.RemoveAll(e.scratchDir)
	}
	e.egress.Close()

	res := Result{
		PidsMaxEvents:          pidsMax,
		ObservedDescendantKill: observedDescendantKill,
		StdoutBytes:            e.stdout.Admitted(),
		StderrBytes:            e.stderr.Admitted(),
		StdoutTruncated:        e.stdout.Truncated(),
		StderrTruncated:        e.stderr.Truncated(),
		Degraded:               e.feat.Degraded(),
		WallMs:                 uint64(time.Since(e.started) / time.Millisecond),
		TimedOut:               timedOut,
		Cancelled:              cancelled,
	}

	res.Enforcement = enforcementEntries(e.feat, e.cg, e.mounts, e.seatbelt, s2)

	if err == nil {
		res.Code = 0
	} else if exitErr, ok := err.(*exec.ExitError); ok {
		ws, ok := exitErr.Sys().(syscall.WaitStatus)
		if ok && ws.Signaled() {
			res.Signal = int(ws.Signal())
			res.Code = 128 + res.Signal
		} else {
			res.Code = exitErr.ExitCode()
		}
	} else {
		// Wait itself failed; report as a synthetic failure code.
		res.Code = 127
	}
	return res, release
}

func (e *Exec) waitForOutputPumps() {
	done := make(chan struct{})
	go func() {
		e.pumps.Wait()
		close(done)
	}()

	timer := time.NewTimer(outputDrainGrace)
	defer timer.Stop()
	select {
	case <-done:
		return
	case <-timer.C:
	}

	// Close is safe against a blocked Read and makes that Read return. The pump
	// owns the ordinary close-on-exit path, so these closes are intentionally
	// best-effort and may race with EOF.
	if e.stdoutR != nil {
		_ = e.stdoutR.Close()
	}
	if e.stderrR != nil {
		_ = e.stderrR.Close()
	}
	<-done
}

// stage2Report is what came back on fd 4, and whether anything did.
//
// The distinction is the whole point. A stage 2 that dies before writing
// its report — a bwrap that could not exec it, a missing helper binary,
// a namespace setup that failed — produced an *empty* report, which the
// old code folded into "no skips" and a full-enforcement demand
// therefore accepted. Silence about a layer is not evidence the layer
// was applied, so it is recorded as its own condition and reported as a
// skip.
type stage2Report struct {
	rep Report
	// received is true only when stage 2 actually said something. It is
	// also the helper's only witness that bubblewrap built a namespace
	// and exec'd into it: the report can arrive from nowhere else.
	received bool
	// err carries a report that arrived but could not be read.
	err string
}

// readStage2Report drains fd 4 and classifies what it found.
func readStage2Report(r io.Reader) stage2Report {
	rep, err := ReadReport(r)
	switch {
	case err != nil:
		return stage2Report{err: err.Error()}
	case len(rep.Applied) == 0 && len(rep.Skipped) == 0:
		return stage2Report{}
	default:
		return stage2Report{rep: rep, received: true}
	}
}

// Stage2SkipPrefix opens the skip entry emitted when stage 2 said
// nothing, so a reader can recognise the condition without matching a
// reason that varies by cause.
const Stage2SkipPrefix = "stage2"

// Stage2Skip is the enforcement entry for a stage 2 that never reported.
// Everything the inner stage applies — rlimits, Landlock, no_new_privs,
// the seccomp network filter — is unknown when it is silent, and so is
// whether bubblewrap ever built the jail around it.
func Stage2Skip(reason string) string {
	if reason == "" {
		reason = "no enforcement report arrived on fd 4 before the " +
			"execution ended"
	}
	return Stage2SkipPrefix + ": " + reason +
		"; the in-process layers (rlimits, Landlock, no_new_privs, " +
		"seccomp) cannot be confirmed to have been applied"
}

// BwrapUnwitnessedSkip is the entry emitted when bubblewrap was on the
// path and asked to build a jail, but nothing witnessed it doing so.
const BwrapUnwitnessedSkip = "bwrap: stage 2 sent no enforcement report " +
	"on fd 4, so neither the namespaces nor the mount plan can be " +
	"confirmed to have been built"

// enforcementEntries assembles the per-exec enforcement summary the
// exec_exit frame carries: what the supervising helper applied around the
// execution, then what stage 2 applied inside it, then everything either
// of them skipped, each prefixed `skip:`.
//
// An unsupported platform is stated first and as a skip, because it is the
// entry that governs how to read every other one: on a build with no jail
// the rlimit and pgroup entries are true and are also the whole of the
// confinement, and a reader who missed that would take the list for a
// sandbox report.
//
// Every layer reports on the same terms: applied, or skipped with a
// reason — and, since #54, **presence is the claim and silence is a
// skip**. Two rules carry that:
//
//   - `bwrap` and the `mounts:` audit are claimed only when stage 2
//     reported, because that report is the one thing that could not have
//     arrived unless bubblewrap built the namespace and exec'd into it.
//     bwrap merely being on PATH proved nothing, and `[bwrap]` on its own
//     used to satisfy a full-enforcement demand.
//   - a stage 2 that said nothing yields `skip:stage2: …` rather than an
//     absent inner report, so the layers it owns are refused rather than
//     assumed.
//
// The cgroup layer is the one the helper itself owns, and it reports the
// same way. A policy that asked for `mem_bytes` or `pids` and got no
// cgroup has an unenforced ceiling, and saying nothing about it would let
// exactly that result satisfy a full-enforcement demand.
func enforcementEntries(feat Features, cg cgroupOutcome, mounts MountReport, seatbelt []string, s2 stage2Report) []string {
	var out []string
	if !feat.Platform.Implemented {
		out = append(out, "skip:"+feat.Platform.Reason)
	}
	if feat.BwrapPath != "" {
		if s2.received {
			out = append(out, "bwrap")
			if mounts.Applied != "" {
				out = append(out, mounts.Applied)
			}
		} else {
			out = append(out, "skip:"+BwrapUnwitnessedSkip)
		}
	}
	if feat.SeatbeltPath != "" {
		if s2.received {
			out = append(out, seatbelt...)
		} else {
			out = append(out, "skip:"+SeatbeltUnwitnessedSkip)
		}
	}
	if cg.attached {
		out = append(out, "cgroup-v2")
	}
	out = append(out, s2.rep.Applied...)
	if feat.BwrapPath != "" && s2.received {
		for _, m := range mounts.Skipped {
			out = append(out, "skip:"+m)
		}
	}
	if cg.wanted() && !cg.attached {
		out = append(out, "skip:"+CgroupSkip(cg.reason, cg.ceilings))
	}
	for _, s := range s2.rep.Skipped {
		out = append(out, "skip:"+s)
	}
	if !s2.received {
		out = append(out, "skip:"+Stage2Skip(s2.err))
	}
	return out
}

// Pgid exposes the process group id (tests only).
func (e *Exec) Pgid() int { return e.pgid }

// statKinds classifies protected paths for bwrap mask construction.
//
// os.Stat, not os.Lstat: the mask forms differ by inode type and the
// type that matters is the *target's*. A symlink to a directory that
// Lstat called a file would be masked with the file form — a bind of a
// character device over a directory, which the kernel refuses with
// ENOTDIR. That fails closed rather than open (the old file form was
// `--ro-bind dir dir`, which succeeded and left the directory readable),
// but a jail that will not start is still a jail nobody gets. Callers
// pass paths already resolved by resolveProtected, so the stat and the
// mount see the same inode.
func statKinds(paths []string) map[string]PathKind {
	kinds := make(map[string]PathKind, len(paths))
	for _, p := range paths {
		fi, err := os.Stat(filepath.Clean(p))
		switch {
		case err != nil:
			kinds[p] = PathMissing
		case fi.IsDir():
			kinds[p] = PathDir
		default:
			kinds[p] = PathFile
		}
	}
	return kinds
}

// resolveProtected rewrites each protected path through its symlinks, so
// the mask lands on the inode rather than on the name.
//
// bwrap resolves a mount's destination inside the pivot root it is
// building, where a symlink's target may not exist yet. Measured with
// real bubblewrap: `--ro-bind link link` on a symlink to a directory
// fails with "Can't bind mount ...: No such file or directory" and exit
// 1, the `--tmpfs` form fails identically, and for an *absolute* symlink
// every mask form fails. Masking the resolved target works — and it
// covers both names, because the symlink still resolves into the mask
// from inside the jail. A protected `~/.ssh` that is a symlink is not
// exotic, and the failure mode is a jail that will not start.
//
// A path that does not resolve keeps its cleaned original: that is the
// PathMissing case, where masking the name is exactly the point — a
// protected path that does not exist yet must stay uncreatable.
func resolveProtected(paths []string) []string {
	if len(paths) == 0 {
		return nil
	}
	out := make([]string, 0, len(paths))
	for _, p := range paths {
		resolved, err := filepath.EvalSymlinks(p)
		if err != nil {
			resolved = filepath.Clean(p)
		}
		out = append(out, resolved)
	}
	return out
}
