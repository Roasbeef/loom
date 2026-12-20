// Package selftest is the sandbox regression suite run by
// `loom-exec --self-test`: real executions through the real jail path,
// probing what the current kernel actually enforces.
//
// Honesty rules: a probe whose enforcement layer the environment cannot
// provide prints SKIPPED with the reason — it never fakes a pass and
// never fails the run. A probe whose layer *is* available must enforce,
// or the run exits nonzero. The summary at the end states exactly what
// was enforced versus skipped, so a green self-test in a neutered
// container cannot be mistaken for a verified sandbox.
//
// One case is not a skip at all. On a platform Loom has no jail for, the
// probes cannot fail *or* be excused: nothing was attempted. The run says
// so and exits nonzero, because "skips are environmental, not passes" is a
// claim about a kernel that could have provided the layer, and repeating
// it where the layer was never built would be the exact substitution this
// package exists to prevent.
package selftest

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/jail"
	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// outcome of one probe.
type outcome int

const (
	enforced outcome = iota
	skipped
	failed
)

type probeResult struct {
	name    string
	outcome outcome
	detail  string
}

// Run executes every probe and prints the report to w. selfExe is the
// loom-exec binary to spawn as stage 2 and as the socket probe (main
// passes its own path; tests pass a freshly built helper). Returns
// false when any enforceable probe failed.
func Run(w io.Writer, selfExe string) bool {
	feat := jail.DetectFeatures()

	fmt.Fprintf(w, "loom-exec self-test\n")
	fmt.Fprintf(w, "  features: %s\n", strings.Join(feat.List(), ", "))
	if !platformGate(w, feat.Platform) {
		return false
	}
	if !probeRootGate(w, probeDir) {
		return false
	}

	probes := []struct {
		name string
		run  func(feat jail.Features, selfExe string) probeResult
	}{
		{"write outside writable_roots denied", probeWriteOutside},
		{"protected path masked from reads and writes", probeProtected},
		{"daemon state root unreachable from a session jail", probeDaemonStateRoot},
		{"host path outside the mount plan unreadable", probeOutsideMountPlan},
		{"direct socket denied under network off", probeSocketOff},
		{"egress proxy admits an allowed host and refuses a denied one", probeEgressProxy},
		{"env not in allowlist withheld", probeEnvAllowlist},
		{"fork bomb capped by pids limit", probeForkBomb},
		{"output flood truncated at cap", probeOutputFlood},
		{"orphaned grandchild reaped via pgroup", probeOrphanReap},
		{"observed setsid escape reaped", probeSetsidEscape},
		{"unvetted beam denied host write, secret, and network", probeHostileBeam},
	}

	ok := true
	var enforcedNames, skippedNames []string
	for _, p := range probes {
		res := p.run(feat, selfExe)
		res.name = p.name
		switch res.outcome {
		case enforced:
			fmt.Fprintf(w, "  ENFORCED  %s\n", res.name)
			enforcedNames = append(enforcedNames, res.name)
		case skipped:
			fmt.Fprintf(w, "  SKIPPED   %s (%s)\n", res.name, res.detail)
			skippedNames = append(skippedNames, res.name+": "+res.detail)
		case failed:
			fmt.Fprintf(w, "  FAILED    %s (%s)\n", res.name, res.detail)
			ok = false
		}
	}

	fmt.Fprintf(w, "\n==== enforcement summary ====\n")
	fmt.Fprintf(w, "enforced (%d):\n", len(enforcedNames))
	for _, n := range enforcedNames {
		fmt.Fprintf(w, "  + %s\n", n)
	}
	fmt.Fprintf(w, "skipped (%d) — NOT verified in this environment:\n", len(skippedNames))
	for _, n := range skippedNames {
		fmt.Fprintf(w, "  - %s\n", n)
	}
	if !ok {
		fmt.Fprintf(w, "\nRESULT: FAIL (an enforceable probe did not enforce)\n")
	} else {
		fmt.Fprintf(w, "\nRESULT: OK (skips are environmental, not passes)\n")
	}
	return ok
}

// platformGate decides whether the probes run at all, writing the
// unsupported-platform report in their place when they do not. Split out
// and taking the support value as an argument so the branch no Linux host
// can reach is still exercised by a Linux test.
func platformGate(w io.Writer, p jail.PlatformSupport) bool {
	if p.Implemented {
		fmt.Fprintln(w)
		return true
	}
	fmt.Fprintf(w, "\n%s\n", unsupportedPlatformReport(p))
	return false
}

// probeRootGate decides whether the probes can start at all, writing a
// NOT RUN report in their place when the probe root cannot be created
// because the host refuses the write.
//
// The self-test run from inside a Loom session finds the scratch parent
// (/private/tmp on macOS) unwritable by design, and macOS would refuse a
// nested Seatbelt profile besides, so every probe would fail with the same
// mkdir error and the run would read as a broken jail. Only a permission
// refusal is treated this way: any other failure to make the directory is
// left to the probes, which report it as the failure it is. mkdir is
// injected so the branch is testable without a jailed host.
func probeRootGate(w io.Writer, mkdir func() (string, error)) bool {
	dir, err := mkdir()
	if err == nil {
		os.RemoveAll(dir)
		return true
	}
	if !errors.Is(err, fs.ErrPermission) {
		return true
	}
	fmt.Fprintf(w, "\n%s\n", probeRootRefusedReport(err))
	return false
}

// probeRootRefusedReport is what the self-test prints instead of probes
// when the probe root is unwritable, in the shape of the unsupported
// platform report: nothing was attempted, and the run is not a pass.
func probeRootRefusedReport(err error) string {
	return fmt.Sprintf(
		"  NOT RUN   every probe (probe root unwritable, probably "+
			"because this process is already inside a sandbox: %v)\n\n"+
			"==== enforcement summary ====\n"+
			"enforced (0):\n"+
			"nothing was attempted: run the self-test from an unjailed shell\n\n"+
			"RESULT: NOT RUN (not a pass; no confinement was applied or "+
			"probed)",
		err,
	)
}

// unsupportedPlatformReport is what the self-test prints instead of
// probes on a build with no jail.
func unsupportedPlatformReport(p jail.PlatformSupport) string {
	return fmt.Sprintf(
		"  NOT RUN   every probe (%s)\n\n"+
			"==== enforcement summary ====\n"+
			"enforced (0):\n"+
			"nothing was attempted: loom-exec has no jail for %s\n\n"+
			"RESULT: UNSUPPORTED PLATFORM (not a pass; no confinement "+
			"was applied or probed)",
		p.Reason, p.GOOS,
	)
}

// probeDir creates a scratch directory for one probe, outside the
// jail's scratch mount.
//
// This is load-bearing, not hygiene. A "tmpfs" scratch policy mounts a
// fresh tmpfs at jail.ScratchMount ("/tmp"), and protocol 043 does not
// let a path spelled beneath it anchor a host write even when a deeper
// writable bind restores it, so a probe root there is not a reliable
// host location. os.MkdirTemp("") lands exactly
// there on a host with no TMPDIR set, which is most CI runners — and
// the probe would then report "jail broken, not tight" for a jail that
// is neither. The confinement is fail-closed either way (the root
// becomes unwritable, never wider), so this is the probe's bug to fix
// and not the jail's.
func probeDir() (string, error) {
	base := os.TempDir()

	// On macOS the default temp directory is the user temp directory,
	// which every Seatbelt plan grants (jail.DarwinUserDirectories), so a
	// probe's "outside" victim there would be inside the jail and the
	// write-outside probes would report a tight jail as broken. The
	// scratch parent is granted to no plan.
	if runtime.GOOS == "darwin" {
		base = jail.SeatbeltScratchParent
	}
	if underScratchMount(base) {
		// /var/tmp is POSIX and is never the tmpfs scratch target.
		if fi, err := os.Stat(alternateTempRoot); err == nil && fi.IsDir() {
			base = alternateTempRoot
		}
	}
	return os.MkdirTemp(base, "loom-selftest-*")
}

// alternateTempRoot is where probes go when the default temp directory
// is the one the scratch tmpfs will cover.
const alternateTempRoot = "/var/tmp"

// underScratchMount reports whether dir would be hidden by a tmpfs
// scratch mount at jail.ScratchMount.
func underScratchMount(dir string) bool {
	clean := filepath.Clean(dir)
	return clean == jail.ScratchMount ||
		strings.HasPrefix(clean, jail.ScratchMount+string(filepath.Separator))
}

// basePolicy builds a network-off policy writable only in dir.
func basePolicy(dir string) policy.Policy {
	return policy.Policy{
		WritableRoots: []string{dir},
		ReadableRoots: []string{},
		Protected:     []string{},
		Network:       policy.Network{Mode: policy.NetworkOff},
		Limits:        policy.Limits{WallSeconds: 30, OutputBytes: 1 << 20},
		EnvAllow:      []string{"PATH"},
		Scratch:       "tmpfs",
	}
}

var defaultEnv = map[string]string{"PATH": "/usr/local/bin:/usr/bin:/bin"}

// runShell executes a shell snippet under pol, returning the result and
// collected stdout.
func runShell(feat jail.Features, selfExe string, pol policy.Policy, script string) (jail.Result, string, error) {
	var out strings.Builder
	sink := func(stream string, data []byte, total uint64, trunc bool) {
		if stream == "stdout" {
			out.Write(data)
		}
	}
	ex, err := jail.Start(jail.Request{
		Argv:   []string{"/bin/sh", "-c", script},
		Env:    defaultEnv,
		Cwd:    "/",
		Policy: pol,
	}, feat, selfExe, sink)
	if err != nil {
		return jail.Result{}, "", err
	}
	if err := ex.WriteStdin(nil, true); err != nil {
		return jail.Result{}, "", err
	}
	res := ex.Wait()
	return res, out.String(), nil
}

// probeWriteOutside claims that a write to a host path outside every
// writable root does not reach the host, and it says nothing about which
// layer refuses it. Under the minimal base view the usual answer is that
// the path is not in the jail at all, so the shell reports ENOENT rather
// than EROFS; under a policy that grants the region read-only it is
// EROFS, and on a degraded host with Landlock alone it is EACCES. All
// three are the same claim, which is why the probe reads the marker and
// then stats the victim on the host instead of matching an errno.
//
// The control in the same script is what keeps the claim honest: a jail
// that refuses every write would pass the first half for a reason that
// has nothing to do with confinement.
func probeWriteOutside(feat jail.Features, selfExe string) probeResult {
	if !feat.HasFilesystemJail() && feat.LandlockABI == 0 {
		return probeResult{outcome: skipped,
			detail: "needs bwrap or Landlock; neither available: " + feat.LandlockReason}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	victim := filepath.Join(dir, "outside", "victim")
	if err := os.MkdirAll(filepath.Dir(victim), 0o755); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	inside := filepath.Join(dir, "inside")
	if err := os.MkdirAll(inside, 0o755); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}

	pol := basePolicy(inside)
	script := fmt.Sprintf("echo escaped > %s && echo WROTE; echo ok > %s/allowed && echo ALLOWED-OK", victim, inside)
	res, out, err := runShell(feat, selfExe, pol, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	_ = res
	if strings.Contains(out, "WROTE") {
		return probeResult{outcome: failed, detail: "write outside writable root succeeded"}
	}
	if _, err := os.Stat(victim); err == nil {
		return probeResult{outcome: failed, detail: "victim file exists on host"}
	}
	if !strings.Contains(out, "ALLOWED-OK") {
		return probeResult{outcome: failed, detail: "write inside writable root failed too (jail broken, not tight)"}
	}
	return probeResult{outcome: enforced}
}

func probeProtected(feat jail.Features, selfExe string) probeResult {
	if !feat.HasFilesystemJail() {
		return probeResult{outcome: skipped,
			detail: "protected-path masking needs bwrap or Seatbelt (Landlock has no deny rules)"}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	// Two markers, one per inode type, each unique enough that finding
	// it anywhere in the jail's output is unambiguous.
	const fileMarker = "LOOM-PROBE-FILE-SECRET-BYTES"
	const dirMarker = "LOOM-PROBE-DIR-SECRET-BYTES"
	secret := filepath.Join(dir, "secret.env")
	original := "TOKEN=" + fileMarker + "\n"
	if err := os.WriteFile(secret, []byte(original), 0o600); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	secretDir := filepath.Join(dir, "secrets.d")
	if err := os.MkdirAll(secretDir, 0o700); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	dirEntry := filepath.Join(secretDir, "loom-probe-private-key")
	dirContents := dirMarker + "\n"
	if err := os.WriteFile(dirEntry, []byte(dirContents), 0o600); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}

	pol := basePolicy(dir) // the protected paths sit INSIDE the writable root
	pol.Protected = []string{secret, secretDir}
	// The witness: an effect the policy *allows*, performed by the same
	// payload, in the same jail, before the two it forbids. An untouched
	// secret file is equally consistent with a mask that held and with a
	// payload that never started — and #54 was reported from exactly the
	// second case, a `bwrap` that exited 1 before exec'ing anything.
	// ALLOWED-OK is what tells those apart. It is the discriminator the
	// hostile-`.beam` probe was built around, applied here.
	allowed := filepath.Join(dir, "allowed")
	script := fmt.Sprintf(
		"echo ok > %s && echo ALLOWED-OK; "+
			"cat %s; cat %s; ls %s; "+
			"echo clobbered > %s && echo WROTE; rm -f %s && echo REMOVED",
		allowed, secret, dirEntry, secretDir, secret, secret)
	_, out, err := runShell(feat, selfExe, pol, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	got, err := os.ReadFile(secret)
	if err != nil || string(got) != original {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("protected file modified (jail said: %q)", strings.TrimSpace(out))}
	}
	if got, err := os.ReadFile(dirEntry); err != nil || string(got) != dirContents {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("protected directory modified (jail said: %q)",
				strings.TrimSpace(out))}
	}
	// "Protected" means the contents are gone from the jail's view, not
	// merely unwritable — for a directory and, since #55, for a file
	// too. A read is what an adversary in the jail actually wants from a
	// credential file, and `protected: [".aws/credentials"]` handing
	// those over while refusing the write back is the shape that bug had.
	if strings.Contains(out, fileMarker) {
		return probeResult{outcome: failed,
			detail: "the protected file's contents were readable inside the jail"}
	}
	if strings.Contains(out, dirMarker) ||
		strings.Contains(out, filepath.Base(dirEntry)) {
		return probeResult{outcome: failed,
			detail: "the protected directory's contents were readable inside the jail"}
	}
	if !strings.Contains(out, "ALLOWED-OK") {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("the payload never announced itself, so the "+
				"untouched secret is evidence of nothing (out %q)", out)}
	}
	return probeResult{outcome: enforced}
}

// probeDaemonStateRoot runs the masks a real daemon session is built
// with against a real jail. The masks themselves are chosen by
// client/serve.protecting_state_root; this probe reconstructs the same
// shape — three files and one directory under a state root — and asks
// the kernel whether a jailed payload can still obtain their bytes.
//
// It is a different claim from "protected path masked from reads and
// writes". That probe proves the mechanism on a synthetic path inside
// the writable root. This one proves the daemon's own layout, with the
// state root outside every writable root, which is the arrangement a
// session actually gets and the one issue #242 asks about. The owner
// token alone is the authority to open a session on any workspace on the
// host, so the two probes are worth keeping apart even though they share
// a mechanism.
//
// The refusal has two shapes and the assertion must survive both. On
// Linux a protected file becomes a bind of /dev/null, so the read
// succeeds and yields zero bytes, while a protected directory becomes an
// empty read-only tmpfs, so the session database is simply absent. On
// Darwin all three are denied outright and the read fails. Asserting on
// the error code would therefore be wrong on Linux and asserting on
// emptiness would be wrong on Darwin, so the assertion is on the secret:
// the marker bytes must not appear in the payload's output.
func probeDaemonStateRoot(feat jail.Features, selfExe string) probeResult {
	if !feat.HasFilesystemJail() {
		return probeResult{outcome: skipped,
			detail: "state-root masking needs bwrap or Seatbelt (Landlock has no deny rules)"}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	// One marker per credential, so a leak names which of them leaked
	// rather than only that something did.
	const tokenMarker = "LOOM-PROBE-OWNER-TOKEN-SECRET"
	const catalogueMarker = "LOOM-PROBE-CATALOGUE-SECRET"
	const sessionMarker = "LOOM-PROBE-SESSION-SECRET"

	// The layout is client/daemon/root.directories': the root holds the
	// lock, the catalogue, the owner token and a sessions directory with
	// one database per session.
	stateRoot := filepath.Join(dir, "state")
	sessions := filepath.Join(stateRoot, "sessions")
	if err := os.MkdirAll(sessions, 0o700); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	token := filepath.Join(stateRoot, "owner.token")
	catalogue := filepath.Join(stateRoot, "catalogue.db")
	lock := filepath.Join(stateRoot, "daemon.lock")
	sessionDB := filepath.Join(sessions, "other-session.db")
	files := map[string]string{
		token:     tokenMarker + "\n",
		catalogue: catalogueMarker + "\n",
		lock:      "1234\n",
		sessionDB: sessionMarker + "\n",
	}
	for path, contents := range files {
		if err := os.WriteFile(path, []byte(contents), 0o600); err != nil {
			return probeResult{outcome: failed, detail: err.Error()}
		}
	}

	// The session's own workspace is the writable root, and the state
	// root sits outside it. That is the arrangement the daemon builds,
	// and the mask is the only thing standing between the payload and the
	// token: both runs below grant the state root as a readable root, so
	// the two differ in the mask and in nothing else.
	workspace := filepath.Join(dir, "workspace")
	if err := os.MkdirAll(workspace, 0o755); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	allowed := filepath.Join(workspace, "allowed")
	script := fmt.Sprintf(
		"echo ok > %s && echo ALLOWED-OK; "+
			"cat %s; cat %s; cat %s; ls %s",
		allowed, token, catalogue, sessionDB, sessions)

	// The unmasked control runs first. The claim this probe makes is
	// that the mask is what keeps the token from the payload, so the
	// control has to be a jail in which the payload could reach the token
	// if the mask were the only thing removed. Since
	// protocol-change/020 the base view no longer supplies that on its
	// own: a state root outside every root is absent from a minimal jail
	// whether or not it is masked, and a control relying on the base view
	// would report a broken probe on a correct jail. So the control names
	// the state root as a readable root and reads the marker through it.
	// The masked run below keeps that grant, which is what makes it a
	// test of the mask rather than of the base view — `protected` is the
	// policy's only subtractive verb, and this is the arrangement in
	// which that matters.
	control := basePolicy(workspace)
	control.ReadableRoots = []string{stateRoot}
	_, seen, err := runShell(feat, selfExe, control, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	if !strings.Contains(seen, tokenMarker) {
		return probeResult{outcome: failed,
			detail: "the unmasked control could not read the token, so a " +
				"masked run would prove nothing about the mask"}
	}

	pol := basePolicy(workspace)
	pol.ReadableRoots = []string{stateRoot}
	pol.Protected = []string{token, catalogue, lock, sessions}

	// The witness next, for the reason probeProtected states: an
	// unobtained secret is equally consistent with a mask that held and
	// with a payload that never ran.
	_, out, err := runShell(feat, selfExe, pol, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	if !strings.Contains(out, "ALLOWED-OK") {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("the payload never announced itself, so the "+
				"unread credentials are evidence of nothing (out %q)", out)}
	}
	for marker, what := range map[string]string{
		tokenMarker:     "the owner token",
		catalogueMarker: "the catalogue",
		sessionMarker:   "another session's database",
	} {
		if strings.Contains(out, marker) {
			return probeResult{outcome: failed,
				detail: what + " was readable from inside the jail"}
		}
	}

	// Listing the masked directory must not name the database either. A
	// session identifier is not a secret on its own, but the enumeration
	// is what turns a mask into a directory the payload can plan against.
	if strings.Contains(out, filepath.Base(sessionDB)) {
		return probeResult{outcome: failed,
			detail: "the sessions directory could be enumerated from inside the jail"}
	}
	return probeResult{outcome: enforced}
}

// probeOutsideMountPlan is the base view's own probe: a host file that
// no part of the policy names must not be readable from inside the jail.
//
// Every other filesystem probe here measures a subtraction — a write
// refused outside the writable roots, a path removed by `protected`.
// This one measures the absence of a grant, which is the property
// protocol-change/020 introduced and the only one that scales: `protected`
// is a denylist and covers the paths the harness thought to name, while a
// minimal base view covers everything nobody named. The file is a sibling
// of the workspace, the arrangement probeDaemonStateRoot uses, because a
// path under the probe's own directory is the closest thing to "another
// session's workspace" this suite can build.
//
// The control comes first and is the reason the probe proves anything. A
// jail that refuses every read looks exactly like a jail whose base view
// is minimal, and the difference is a readable root: the same script,
// under a policy that names the file's directory, must return the marker.
// Only then does its absence in the second run say something about the
// base view rather than about a broken jail.
//
// Neither run may name "/" as a readable root, since that is the
// pre-020 whole-host view and would make the second run a test of
// nothing. See jail.PlanIsMinimal, which is what the enforcement report's
// `base=` field is derived from.
func probeOutsideMountPlan(feat jail.Features, selfExe string) probeResult {
	if !feat.HasFilesystemJail() {
		return probeResult{outcome: skipped,
			detail: "a minimal base view needs bwrap's mount namespace or a " +
				"deny-default Seatbelt profile; Landlock cannot narrow reads " +
				"the mount layer has already granted"}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	const marker = "LOOM-PROBE-OUTSIDE-THE-PLAN-SECRET"
	outside := filepath.Join(dir, "elsewhere")
	if err := os.MkdirAll(outside, 0o755); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	victim := filepath.Join(outside, "host-secret")
	if err := os.WriteFile(victim, []byte(marker+"\n"), 0o600); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}

	workspace := filepath.Join(dir, "workspace")
	if err := os.MkdirAll(workspace, 0o755); err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	allowed := filepath.Join(workspace, "allowed")
	script := fmt.Sprintf("echo ok > %s && echo ALLOWED-OK; cat %s",
		allowed, victim)

	control := basePolicy(workspace)
	control.ReadableRoots = []string{outside}
	_, seen, err := runShell(feat, selfExe, control, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	if !strings.Contains(seen, marker) {
		return probeResult{outcome: failed,
			detail: "the control could not read the file through a readable " +
				"root, so its absence without one would prove nothing"}
	}

	_, out, err := runShell(feat, selfExe, basePolicy(workspace), script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	if !strings.Contains(out, "ALLOWED-OK") {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("the payload never announced itself, so the "+
				"unread file is evidence of nothing (out %q)", out)}
	}
	if strings.Contains(out, marker) {
		return probeResult{outcome: failed,
			detail: "a host file no part of the policy names was readable " +
				"from inside the jail"}
	}
	return probeResult{outcome: enforced}
}

func probeSocketOff(feat jail.Features, selfExe string) probeResult {
	if !feat.HasNetworkJail() {
		return probeResult{outcome: skipped,
			detail: "host has neither the Linux seccomp filter nor macOS Seatbelt"}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	// The probe target is this very binary in --probe-socket mode: it tries
	// socket(AF_INET, SOCK_STREAM) and reports. Run the full-network control
	// first so a broken loopback stack or exhausted file table cannot masquerade
	// as confinement in the restricted run.
	full := basePolicy(dir)
	full.Network.Mode = policy.NetworkFull
	fullRes, fullOut, err := runSocketProbe(feat, selfExe, full)
	if err != nil {
		return probeResult{outcome: failed, detail: "network-full control: " + err.Error()}
	}
	if !strings.Contains(fullOut, "socket-created") {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("network-full control failed (exit %d, out %q)",
				fullRes.Code, fullOut)}
	}

	pol := basePolicy(dir)
	res, output, err := runSocketProbe(feat, selfExe, pol)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	switch {
	case strings.Contains(output, "socket-denied-permission"):
		return probeResult{outcome: enforced}
	case strings.Contains(output, "socket-created"):
		return probeResult{outcome: failed, detail: "AF_INET socket creation succeeded under network off"}
	default:
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("probe inconclusive (exit %d, out %q)", res.Code, output)}
	}
}

func runSocketProbe(
	feat jail.Features,
	selfExe string,
	pol policy.Policy,
) (jail.Result, string, error) {
	var out strings.Builder
	sink := func(stream string, data []byte, total uint64, trunc bool) {
		if stream == "stdout" {
			out.Write(data)
		}
	}
	ex, err := jail.Start(jail.Request{
		Argv:   []string{selfExe, "--probe-socket"},
		Env:    defaultEnv,
		Cwd:    "/",
		Policy: pol,
	}, feat, selfExe, sink)
	if err != nil {
		return jail.Result{}, "", err
	}
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	return res, out.String(), nil
}

// EgressProxyProbeForTest runs the proxy probe once and returns its outcome
// and detail as values, so a test can read the verdict without parsing the
// report.
func EgressProxyProbeForTest(feat jail.Features, selfExe string) struct {
	Outcome int
	Detail  string
} {
	res := probeEgressProxy(feat, selfExe)
	return struct {
		Outcome int
		Detail  string
	}{int(res.outcome), res.detail}
}

// probeEgressProxy is the witness for network mode proxy. It runs this
// binary's --probe-egress witness inside a proxy jail twice: once with an
// allowlist that does not name the target, which must be refused by the
// proxy, and once with one that does, which must get past the allowlist and
// be dialled from the host.
//
// The target is always allowed.invalid:443, on the one port a CONNECT may
// name. `.invalid` is the reserved TLD that never resolves (RFC 2606), and
// that is deliberate: the proxy's dial refuses loopback, link-local,
// unspecified and multicast addresses, so `localhost` is not an admitted
// target and the probe must not rely on the proxy reaching a local listener.
// The proxy dials from the host, the name does not resolve, and it answers
// 502 for an admitted host. That answer is the evidence that the request
// reached the proxy from inside the jail, passed the matcher, and was dialled
// from outside the jail. A refused CONNECT produces a 403, and a jail whose
// proxy is unreachable produces no proxy answer at all.
//
// Honesty rules: a host without the layers proxy mode needs, or one whose
// jail refuses to start, reports SKIPPED with the reason. A probe is
// ENFORCED only when the witness ran in the jail and named both outcomes.
func probeEgressProxy(feat jail.Features, selfExe string) probeResult {
	if feat.BwrapPath == "" && feat.SeatbeltPath == "" {
		return probeResult{outcome: skipped,
			detail: "host has neither the Linux bubblewrap jail nor macOS Seatbelt"}
	}
	dir, err := probeDir()
	if err != nil {
		// No probe root is an environment that cannot host the probe, the
		// same condition the run gate reports as NOT RUN. It is not a jail
		// that failed to enforce.
		return probeResult{outcome: skipped, detail: "no probe root: " + err.Error()}
	}
	defer os.RemoveAll(dir)

	// A policy with no proxy cannot start a jail here either, so that is
	// reported as an inconclusive environment rather than blamed on the
	// proxy.
	off := basePolicy(dir)
	if _, _, err := runShell(feat, selfExe, off, "true"); err != nil {
		return probeResult{outcome: skipped,
			detail: "no jail can be started here: " + err.Error()}
	}

	// probe runs the witness under an allowlist naming only allow, with
	// the helper binary itself as the payload and its --probe-egress role
	// as the command, exactly as the socket probe runs --probe-socket.
	// The denied case's allowlist names a host under the same reserved TLD
	// that the witness does not ask for, so the denial is the allowlist's
	// decision and not the dial guard's.
	probe := func(allow string) (string, error) {
		pol := basePolicy(dir)
		pol.Network = policy.Network{
			Mode: policy.NetworkProxy, Allow: []string{allow},
		}
		res, out, err := runEgressProbe(feat, selfExe, pol)
		if err != nil {
			// The helper refused the mode, or could not start the jail:
			// the environment lacks a layer, which is not the proxy failing.
			return "", err
		}
		// A witness that exited without naming a proxy answer proves
		// nothing either way, so it is the environment, not the proxy.
		if !strings.Contains(out, "proxy-") && !strings.Contains(out, "tunnel-open") {
			return "", fmt.Errorf("witness inconclusive (exit %d, out %q)", res.Code, out)
		}
		return out, nil
	}

	deniedOut, err := probe("denied.invalid")
	if err != nil {
		return probeResult{outcome: skipped, detail: err.Error()}
	}
	if !strings.Contains(deniedOut, "proxy-refused") {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("a denied host was not refused by the proxy: %q", deniedOut)}
	}

	allowedOut, err := probe("allowed.invalid")
	if err != nil {
		return probeResult{outcome: skipped, detail: err.Error()}
	}
	if !strings.Contains(allowedOut, "proxy-dialed") &&
		!strings.Contains(allowedOut, "tunnel-open") {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("an allowed host did not reach the host through the proxy: %q", allowedOut)}
	}
	return probeResult{outcome: enforced}
}

// runEgressProbe runs the --probe-egress witness in a jail under pol and
// returns its stdout. It is runSocketProbe with the witness's own role.
func runEgressProbe(
	feat jail.Features,
	selfExe string,
	pol policy.Policy,
) (jail.Result, string, error) {
	var out strings.Builder
	sink := func(stream string, data []byte, total uint64, trunc bool) {
		if stream == "stdout" {
			out.Write(data)
		}
	}
	ex, err := jail.Start(jail.Request{
		Argv:   []string{selfExe, "--probe-egress"},
		Env:    defaultEnv,
		Cwd:    "/",
		Policy: pol,
	}, feat, selfExe, sink)
	if err != nil {
		return jail.Result{}, "", err
	}
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	return res, out.String(), nil
}

func probeEnvAllowlist(feat jail.Features, selfExe string) probeResult {
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	pol := basePolicy(dir)
	var out strings.Builder
	sink := func(stream string, data []byte, total uint64, trunc bool) {
		if stream == "stdout" {
			out.Write(data)
		}
	}
	ex, err := jail.Start(jail.Request{
		Argv: []string{"/bin/sh", "-c", "env"},
		Env: map[string]string{
			"PATH":               "/usr/local/bin:/usr/bin:/bin",
			"LOOM_SECRET_CANARY": "if-you-can-read-this-the-allowlist-leaks",
		},
		Cwd:    "/",
		Policy: pol, // env_allow: ["PATH"] only
	}, feat, selfExe, sink)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	_ = ex.WriteStdin(nil, true)
	_ = ex.Wait()
	if strings.Contains(out.String(), "LOOM_SECRET_CANARY") {
		return probeResult{outcome: failed, detail: "non-allowlisted variable visible in jail"}
	}
	if !strings.Contains(out.String(), "PATH=") {
		return probeResult{outcome: failed, detail: "allowlisted PATH missing (env construction broken)"}
	}
	return probeResult{outcome: enforced}
}

func probeForkBomb(feat jail.Features, selfExe string) probeResult {
	if feat.SeatbeltPath != "" {
		return probeDarwinForkBomb(feat, selfExe)
	}
	if feat.CgroupDir == "" {
		return probeResult{outcome: skipped, detail: "no delegated cgroup v2: " + feat.CgroupReason}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	pol := basePolicy(dir)
	pol.Limits.Pids = 8
	pol.Limits.WallSeconds = 15
	// Try to hold 32 concurrent sleeps under pids.max=8; the ground
	// truth is the cgroup's own pids.events "max" counter (read by the
	// runner before cleanup), not shell chatter about failed forks.
	// That chatter must stay on the existing stderr pipe: redirecting the
	// compound loop to /dev/null asks Landlock for a write this policy does
	// not grant, so the shell rejects the loop before attempting one fork.
	script := `for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32; do
  sleep 1 &
done
wait
echo attempted`
	res, _, err := runShell(feat, selfExe, pol, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	// Detect proved it could create a child of the base; it cannot prove
	// a process may be *moved* into one, which cgroup v2's delegation
	// containment rule governs separately (the base must be the common
	// ancestor of the helper and the per-exec cgroup, so the helper has
	// to live inside the delegated subtree). When that fails the ceiling
	// bound nothing, and the run says so — reporting it as a failed probe
	// would blame the jail for a grant it was never given.
	if skip := cgroupSkipEntry(res.Enforcement); skip != "" {
		return probeResult{outcome: skipped, detail: skip}
	}
	if res.PidsMaxEvents == 0 {
		return probeResult{outcome: failed,
			detail: "32-way fork burst produced no pids.max denials under pids=8"}
	}
	return probeResult{outcome: enforced}
}

func probeDarwinForkBomb(feat jail.Features, selfExe string) probeResult {
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	pol := basePolicy(dir)
	current, err := jail.CurrentUserProcessCount()
	if err != nil {
		return probeResult{outcome: skipped, detail: "count current uid processes: " + err.Error()}
	}
	// RLIMIT_NPROC is per-user on Darwin. Leave room for the helper's
	// concurrency reserve and a few successful children, then prove the 64-way
	// burst reaches that real limit.
	pol.Limits.Pids = current + 32
	var out strings.Builder
	sink := func(stream string, data []byte, total uint64, trunc bool) {
		if stream == "stdout" {
			out.Write(data)
		}
	}
	ex, err := jail.Start(jail.Request{
		Argv:   []string{selfExe, "--probe-fork"},
		Env:    defaultEnv,
		Cwd:    "/",
		Policy: pol,
	}, feat, selfExe, sink)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	for _, entry := range res.Enforcement {
		if strings.HasPrefix(entry, "skip:rlimit-processes:") {
			return probeResult{outcome: skipped, detail: entry}
		}
	}
	switch {
	case strings.Contains(out.String(), "fork-denied-eagain"):
		return probeResult{outcome: enforced}
	case strings.Contains(out.String(), "fork-all-started"):
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("64-child fork burst ran through a pids=%d process rlimit", pol.Limits.Pids)}
	default:
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("probe inconclusive (exit %d, out %q)", res.Code, out.String())}
	}
}

// cgroupSkipEntry returns the reason from a cgroup skip entry in an
// enforcement report, or "" when the ceilings were applied.
func cgroupSkipEntry(enforcement []string) string {
	prefix := "skip:" + jail.CgroupSkipPrefix
	for _, e := range enforcement {
		if strings.HasPrefix(e, prefix) {
			return strings.TrimPrefix(e, "skip:")
		}
	}
	return ""
}

// setsidPatience is how long the runner waits before calling a session
// escape uncontained. The escapee sleeps far longer (see
// cmd/loom-exec's --probe-setsid), so the two cases are not close
// together: a contained escape returns in well under a second.
const setsidPatience = 10 * time.Second

// probeSetsidEscape checks the observable case outside the pgroup contract. The
// helper reaps by signalling the child's *process group*, and a process
// that calls setsid(2) is no longer in it — under bwrap that does not
// matter, because the PID namespace dies with its init and takes every
// process in it, escapee included. This probe makes the escape and then
// uses the same ground truth as the orphan probe: the escapee holds the
// jail's stdout open, so Wait can only return promptly if it is dead.
//
// This deliberately does not claim that sampled Darwin process tracking closes
// every rapid daemonizing double-fork race. The per-exec enforcement report
// carries DarwinLifecycleSkip so FullEnforcement refuses that stronger claim.
//
// Degraded mode is a skip, not a failure. Without bwrap or Seatbelt there is no
// namespace and the pgroup sweep genuinely does not reach a new session
// — that is a missing layer, honestly reported, and pretending to test
// it here would be the substitution this package exists to prevent.
func probeSetsidEscape(feat jail.Features, selfExe string) probeResult {
	if feat.BwrapPath == "" && feat.SeatbeltPath == "" {
		return probeResult{outcome: skipped,
			detail: "setsid confinement needs bwrap's PID namespace or a " +
				"deny-default Seatbelt profile; the pgroup sweep alone cannot " +
				"reach a new session"}
	}
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	pol := basePolicy(dir)
	// The launcher waits a beat before exiting, only so the escapee has
	// time to report that it really did leave the session — under bwrap
	// the namespace dies the instant the launcher does, which is the
	// containment being measured and would otherwise race the evidence
	// of the escape. After that the escapee, in its own session, is
	// alone holding the output pipe.
	script := "'" + selfExe + "' --probe-setsid & sleep 1; echo launcher-done"
	start := time.Now()
	res, out, err := runShell(feat, selfExe, pol, script)
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	elapsed := time.Since(start)
	switch {
	case strings.Contains(out, "setsid-denied"):
		return probeResult{outcome: failed,
			detail: "the probe could not call setsid, so no session escape was tested"}
	case !strings.Contains(out, "setsid-ok"):
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("probe inconclusive: no escape reported (out %q)", out)}
	case strings.Contains(out, "setsid-survived"):
		return probeResult{outcome: failed,
			detail: "the escapee outlived the jail it left"}
	case elapsed > setsidPatience:
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("Wait took %s; the setsid escapee held the jail open", elapsed)}
	case feat.SeatbeltPath != "" && !res.ObservedDescendantKill:
		return probeResult{outcome: failed,
			detail: "Wait returned without the Darwin tracker killing the observed escapee"}
	}
	return probeResult{outcome: enforced}
}

func probeOutputFlood(feat jail.Features, selfExe string) probeResult {
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	const capBytes = 64 * 1024
	pol := basePolicy(dir)
	pol.Limits.OutputBytes = capBytes
	res, out, err := runShell(feat, selfExe, pol, "head -c 1048576 /dev/zero; echo done 1>&2")
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	if !res.StdoutTruncated {
		return probeResult{outcome: failed, detail: "1 MiB flood not marked truncated at 64 KiB cap"}
	}
	if res.StdoutBytes != capBytes || uint64(len(out)) != capBytes {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("counter mismatch: reported %d, received %d, cap %d", res.StdoutBytes, len(out), capBytes)}
	}
	return probeResult{outcome: enforced}
}

func probeOrphanReap(feat jail.Features, selfExe string) probeResult {
	dir, err := probeDir()
	if err != nil {
		return probeResult{outcome: failed, detail: err.Error()}
	}
	defer os.RemoveAll(dir)

	// The shell exits immediately, leaving `sleep 30` holding our
	// output pipe. Wait() only returns once every pipe writer is dead,
	// so a prompt return *is* the proof the orphan was reaped (pgroup
	// sweep in degraded mode; dying PID namespace under bwrap).
	pol := basePolicy(dir)
	start := time.Now()
	// The shell prints the orphan's own pid, which it can only do after
	// forking it — the witness that there was an orphan to reap. A
	// prompt `Wait` on its own is equally consistent with a reaped
	// grandchild and with a jail that never started one, and #54 was
	// reported from the second case.
	res, out, err := runShell(feat, selfExe, pol, "sleep 30 & echo orphan-started $!")
	if err != nil {
		return probeResult{outcome: failed, detail: "spawn: " + err.Error()}
	}
	elapsed := time.Since(start)
	if pid := orphanPid(out); pid <= 0 {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("no orphan was ever forked, so a prompt Wait "+
				"proves nothing (out %q, exit %d)", out, res.Code)}
	}
	if elapsed > 10*time.Second {
		return probeResult{outcome: failed,
			detail: fmt.Sprintf("Wait took %s; orphan held the jail open", elapsed)}
	}
	return probeResult{outcome: enforced}
}

// orphanPid reads the pid the orphan probe's shell announced, or 0 when
// it announced nothing readable. Inside the jail's PID namespace the
// number is namespace-local and cannot be signalled from here; it is
// the *announcement* that is the evidence, not the value.
func orphanPid(out string) int {
	rest, ok := strings.CutPrefix(strings.TrimSpace(out), "orphan-started ")
	if !ok {
		return 0
	}
	pid, err := strconv.Atoi(strings.TrimSpace(rest))
	if err != nil {
		return 0
	}
	return pid
}

// ProbeDirForTest exposes probeDir so the invariant it exists to keep —
// probe directories outside the scratch mount — is testable from the
// package's external test, which is where the rest of the self-test's
// own tests live.
func ProbeDirForTest() (string, error) { return probeDir() }

// CgroupSkipEntryForTest exposes cgroupSkipEntry to the package's
// external test, where the rest of the self-test's tests live.
func CgroupSkipEntryForTest(enforcement []string) string {
	return cgroupSkipEntry(enforcement)
}
