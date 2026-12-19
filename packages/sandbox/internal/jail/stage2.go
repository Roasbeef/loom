package jail

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"syscall"

	"github.com/roasbeef/loom/sandbox/internal/llock"
	"github.com/roasbeef/loom/sandbox/internal/policy"
	"github.com/roasbeef/loom/sandbox/internal/seccompf"

	"golang.org/x/sys/unix"
)

// Stage2Config is the restrict-and-exec configuration, passed on the
// command line by the supervising helper (the policy itself arrives on
// fd 3 — the spec's own contract for the helper, reused verbatim for
// the inner stage).
type Stage2Config struct {
	Cwd  string
	Argv []string
	// ScratchMounted says that bubblewrap mounted the tmpfs scratch at
	// ScratchMount for this execution. Landlock is applied from inside
	// the jail but knows nothing about the mount namespace it runs in,
	// so this is the one fact stage 2 cannot observe and the supervising
	// helper has to state: a tmpfs scratch exists only under bwrap, and
	// in degraded mode the same path is the host's shared /tmp, which no
	// policy granted.
	ScratchMounted bool

	// EgressRelay is the proxy relay to start inside the jail before the
	// execve, in network mode proxy on Linux. Nil in every other case. The
	// supervising helper chose both values: the TCP address the relay
	// listens on and the AF_UNIX socket it carries connections to.
	EgressRelay *EgressRelayConfig

	// EgressPort is the port of the helper's proxy listener on a platform
	// with no relay, where that listener is the whole of the wire and only a
	// stage 2 that got past the profile can report it. Empty in every other
	// case; stage 2 builds the applied entry from it.
	EgressPort string
}

// EgressRelayConfig is where the jail-side relay listens and what it
// connects to. See Stage2Config.EgressRelay.
type EgressRelayConfig struct {
	Listen  string
	Connect string
}

const (
	policyFD = 3
	reportFD = 4
)

// ScratchMountedFlag is the stage-2 argument the supervising helper adds
// when bubblewrap mounted the tmpfs scratch. See Stage2Config.
const ScratchMountedFlag = "--scratch-mounted"

// DarwinLifecycleSkip records the one containment property Seatbelt cannot
// provide. The profile follows every fork, so a missed descendant remains
// filesystem- and network-confined, but macOS has no PID namespace or
// subreaper. A daemonizing double-fork can therefore be reparented between
// process-table samples and outlive the execution. FullEnforcement must see
// that limitation rather than accept sampled cleanup as a kernel guarantee.
const DarwinLifecycleSkip = "darwin-process-lifecycle: macOS has no PID " +
	"namespace, subreaper, or stable process handle; rapid reparenting can " +
	"evade sampled cleanup and PID reuse remains racy while the Seatbelt " +
	"profile persists"

// darwinProcessLimitHeadroom absorbs the helper itself and ordinary account
// churn between the process-table sample and setrlimit. It reduces, but cannot
// eliminate, RLIMIT_NPROC's account-wide check/install race.
const darwinProcessLimitHeadroom = 16

// RunStage2 is the spec's helper in its purest form: parse the policy
// from fd 3, apply every in-process restriction to *ourselves*, report
// what was applied on fd 4, then execve the target. Landlock domains,
// seccomp filters, rlimits, and no_new_privs all persist across execve,
// which is why restrict-then-exec composes: the target starts life
// already inside the cage with no code of ours left in its address
// space.
//
// On success this function does not return. A missing kernel feature is
// not an error — it is reported and skipped (degraded enforcement is
// the broker's call to refuse); only real failures (bad policy, exec
// failure, a layer that *should* work erroring) return.
func RunStage2(cfg Stage2Config) error {
	if len(cfg.Argv) == 0 {
		return fmt.Errorf("stage2: empty argv")
	}

	policyFile := os.NewFile(policyFD, "policy")
	if policyFile == nil {
		return fmt.Errorf("stage2: fd 3 (policy) not open")
	}
	pol, err := policy.ReadFrom(policyFile)
	policyFile.Close()
	if err != nil {
		return err
	}

	var rep Report

	// Working directory first: a bad cwd should fail loudly before any
	// restriction muddies the diagnosis.
	if cfg.Cwd != "" {
		if err := os.Chdir(cfg.Cwd); err != nil {
			return fmt.Errorf("stage2: chdir: %w", err)
		}
	}

	// rlimits: per-process ceilings that need no kernel opt-in.
	// RLIMIT_FSIZE turns runaway file growth into SIGXFSZ/EFBIG;
	// RLIMIT_CPU turns CPU spins into SIGXCPU (and SIGKILL at the hard
	// ceiling). Both inherited across fork+exec by all descendants.
	if n := pol.Limits.FsizeBytes; n > 0 {
		lim := unix.Rlimit{Cur: n, Max: n}
		if err := unix.Setrlimit(unix.RLIMIT_FSIZE, &lim); err != nil {
			return fmt.Errorf("stage2: setrlimit fsize: %w", err)
		}
		rep.Applied = append(rep.Applied, "rlimit-fsize")
	}
	if n := pol.Limits.CPUSeconds; n > 0 {
		lim := unix.Rlimit{Cur: n, Max: n + 1}
		if err := unix.Setrlimit(unix.RLIMIT_CPU, &lim); err != nil {
			return fmt.Errorf("stage2: setrlimit cpu: %w", err)
		}
		rep.Applied = append(rep.Applied, "rlimit-cpu")
	}
	raiseSoftNofile()

	switch runtime.GOOS {
	case "linux":
		// Landlock is the second filesystem layer on Linux, and the first in
		// degraded mode.
		if abi, reason := llock.ABIVersion(); abi > 0 {
			view := landlockView(pol, cfg.ScratchMounted)
			if err := llock.Apply(llock.Rules(view)); err != nil {
				return fmt.Errorf("stage2: landlock: %w", err)
			}
			rep.Applied = append(rep.Applied, "landlock:abi="+strconv.Itoa(abi))
		} else {
			rep.Skipped = append(rep.Skipped, "landlock: "+reason)
		}

		// no_new_privs prevents privilege gain through setuid binaries and
		// file capabilities, and seccomp blocks direct sockets under the two
		// network-restricted policies.
		switch reason, err := noNewPrivs(); {
		case err != nil:
			return fmt.Errorf("stage2: set no_new_privs: %w", err)
		case reason != "":
			rep.Skipped = append(rep.Skipped, reason)
		default:
			rep.Applied = append(rep.Applied, "no-new-privs")
		}
		if BlocksDirectNetwork(pol.Network.Mode) {
			if seccompf.Supported() {
				install := seccompf.Install
				if pol.Network.Mode == policy.NetworkLoopback ||
					pol.Network.Mode == policy.NetworkProxy {
					// Proxy mode admits the same sockets loopback does, for
					// the relay's sake: AF_UNIX to reach the proxy's socket
					// outside the jail and IPv4 TCP to offer the jail's own
					// loopback a port to connect to. The namespace is fresh
					// and holds only `lo`, so those sockets reach nothing on
					// the host.
					install = seccompf.InstallLoopback
				}
				if err := install(); err != nil {
					return fmt.Errorf("stage2: seccomp: %w", err)
				}
				rep.Applied = append(rep.Applied, "seccomp-net")
			} else {
				rep.Skipped = append(rep.Skipped,
					"seccomp: kernel lacks seccomp filter support")
			}
		}

		// The relay is started after the filter and Landlock above are
		// applied and before the execve below, so the forked child inherits
		// both. It is started before the report is written, because the
		// applied entry is the claim that the jail can reach the proxy, and
		// the relay listening is the only thing that makes it true.
		if cfg.EgressRelay != nil {
			// fd 4 is the helper's report pipe, the write end, and the
			// helper reads its EOF as "the report is complete". It is
			// handed to stage 2 without close-on-exec so that execve below
			// can carry it to nothing, but the relay is forked before that
			// execve. The relay lives as long as the jail, so a relay that
			// inherited fd 4 would hold the write end open for that whole
			// time and the helper would never see EOF. Marking it here is
			// what keeps the fork below from inheriting it; stage 2 itself
			// still holds it for the report a few lines down.
			syscall.CloseOnExec(reportFD)
			selfExe, err := os.Executable()
			if err != nil {
				return fmt.Errorf("stage2: egress relay: resolve own executable: %w", err)
			}
			if err := startRelay(selfExe, cfg.EgressRelay.Listen,
				cfg.EgressRelay.Connect); err != nil {
				return err
			}
			rep.Applied = append(rep.Applied, egressAppliedEntry(
				portOf(cfg.EgressRelay.Listen), EgressModeUnixRelay))
		}

	case "darwin":
		// Seatbelt owns filesystem and network confinement outside this
		// stage. Current Darwin kernels expose RLIMIT_AS but reject a finite
		// value, so that known unsupported result is reported instead of
		// aborting an otherwise confined execution. If a future kernel accepts
		// the limit, the same path reports it applied. RLIMIT_NPROC is
		// inherited, though it is a per-user rather than per-execution ceiling;
		// the report names the exact mechanism rather than pretending Linux
		// cgroups exist here.
		if n := pol.Limits.MemBytes; n > 0 {
			lim := unix.Rlimit{Cur: n, Max: n}
			if err := unix.Setrlimit(unix.RLIMIT_AS, &lim); err != nil {
				rep.Skipped = append(rep.Skipped,
					"rlimit-address-space: "+err.Error()+
						"; mem_bytes was NOT applied")
			} else {
				rep.Applied = append(rep.Applied, "rlimit-address-space")
			}
		}
		if n := pol.Limits.Pids; n > 0 {
			current, countErr := CurrentUserProcessCount()
			switch {
			case countErr != nil:
				rep.Skipped = append(rep.Skipped,
					"rlimit-processes: count current uid processes: "+
						countErr.Error()+"; pids was NOT applied")
			case current >= n:
				rep.Skipped = append(rep.Skipped, fmt.Sprintf(
					"rlimit-processes: current uid already has %d processes, "+
						"not below requested limit %d; pids was NOT applied",
					current, n))
			case n-current <= darwinProcessLimitHeadroom:
				rep.Skipped = append(rep.Skipped, fmt.Sprintf(
					"rlimit-processes: current uid has %d processes and limit "+
						"%d leaves no %d-process concurrency reserve; pids was "+
						"NOT applied", current, n, darwinProcessLimitHeadroom))
			default:
				lim := unix.Rlimit{Cur: n, Max: n}
				if err := unix.Setrlimit(unix.RLIMIT_NPROC, &lim); err != nil {
					rep.Skipped = append(rep.Skipped,
						"rlimit-processes: "+err.Error()+
							"; pids was NOT applied")
				} else {
					rep.Applied = append(rep.Applied, "rlimit-processes")
				}
			}
		}
		rep.Skipped = append(rep.Skipped, DarwinLifecycleSkip)

	default:
		rep.Skipped = append(rep.Skipped,
			"platform-restrictions: no in-process driver for "+runtime.GOOS)
	}

	// On macOS the helper's listener is the whole wire and stage 2 has no
	// relay to start, so the applied entry is the helper's claim restated
	// from inside the profile: only a stage 2 that got past the profile can
	// report, so the report cannot arrive unless the jail was built.
	if cfg.EgressPort != "" {
		rep.Applied = append(rep.Applied, egressAppliedEntry(
			cfg.EgressPort, EgressModeLoopbackListener))
	}

	// Report, then sever the plumbing: fds 3 and 4 must not leak into
	// the target (fd 4 doubles as the parent's EOF signal that the
	// report is complete).
	reportFile := os.NewFile(reportFD, "report")
	if reportFile != nil {
		_ = WriteReport(reportFile, rep)
		reportFile.Close()
	}

	path, err := exec.LookPath(cfg.Argv[0])
	if err != nil {
		return fmt.Errorf("stage2: resolve %q: %w", cfg.Argv[0], err)
	}
	// execve: the restrictions above ride along; our code does not.
	if err := syscall.Exec(path, cfg.Argv, os.Environ()); err != nil {
		return fmt.Errorf("stage2: exec %q: %w", path, err)
	}
	return nil // unreachable
}

// landlockView derives the Landlock grant set from the decoded policy.
// Pure and total, unlike the rest of RunStage2, so its grants are unit-testable
// without a kernel that speaks Landlock at all (see stage2_test.go).
//
// /dev/null is the one synthetic-mount exception. Programs need a null sink
// in both bwrap and degraded mode, and granting that single harmless file is
// safe in either: it does not widen the rest of the host's /dev tree. /proc
// deliberately remains read-only because even a private PID mount exposes
// host-global kernel knobs under /proc/sys.
//
// The tmpfs form of scratch is granted only when bwrap actually mounted it.
// Landlock's write rules are the reason this matters at all: the ruleset
// grants read on "/" and write nowhere else, so without a rule for
// ScratchMount the scratch area the policy asked for is unwritable, which is
// what a jail with landlock:abi=1 measured before this argument existed. The
// grant cannot be unconditional, because in degraded mode nothing is mounted
// there and the path is the host's shared /tmp.
func landlockView(pol policy.Policy, scratchMounted bool) llock.PolicyView {
	view := llock.PolicyView{
		WritableRoots: pol.WritableRoots,
		ReadableRoots: pol.ReadableRoots,
		WritableFiles: []string{"/dev/null"},
	}
	switch {
	case !pol.ScratchIsTmpfs():
		view.ScratchPath = pol.Scratch
	case scratchMounted:
		view.ScratchPath = ScratchMount
	}
	return view
}

// portOf reads the port of a host:port address, for the proxy's applied
// entry. The address is one the helper built, so it is always well formed;
// an address without a port yields the whole string rather than a panic.
func portOf(addr string) string {
	if _, port, err := net.SplitHostPort(addr); err == nil {
		return port
	}
	return addr
}

// defaultSoftNofile is the descriptor soft ceiling stage 2 raises low inherited
// soft limits (such as macOS's 256 non-interactive child default) toward, matching
// Darwin's per-process OPEN_MAX without lowering higher limits on Linux.
const defaultSoftNofile uint64 = 10240

// targetSoftNofile computes the raised RLIMIT_NOFILE pair when lim.Cur sits below
// min(defaultSoftNofile, lim.Max), avoiding RLIM_INFINITY in Cur (rejected with
// EINVAL by Darwin's setrlimit) and leaving higher soft limits untouched.
func targetSoftNofile(lim unix.Rlimit) (unix.Rlimit, bool) {
	want := defaultSoftNofile
	if lim.Max != unix.RLIM_INFINITY && lim.Max < want {
		want = lim.Max
	}
	if lim.Cur >= want {
		return lim, false
	}
	return unix.Rlimit{Cur: want, Max: lim.Max}, true
}

// raiseSoftNofile lifts a low inherited soft descriptor ceiling before execve so
// concurrent child test suites do not fail with EMFILE at 256 open files.
func raiseSoftNofile() {
	var lim unix.Rlimit
	if err := unix.Getrlimit(unix.RLIMIT_NOFILE, &lim); err != nil {
		return
	}
	next, ok := targetSoftNofile(lim)
	if !ok {
		return
	}
	_ = unix.Setrlimit(unix.RLIMIT_NOFILE, &next)
}
