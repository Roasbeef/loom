//go:build linux

package jail_test

import (
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/jail"
	"github.com/roasbeef/loom/sandbox/internal/policy"
	"github.com/roasbeef/loom/sandbox/internal/testbin"
)

// collector is a threadsafe OutputSink.
type collector struct {
	mu     sync.Mutex
	stdout strings.Builder
	stderr strings.Builder
	trunc  map[string]bool
}

func newCollector() *collector { return &collector{trunc: map[string]bool{}} }

func (c *collector) sink(stream string, data []byte, total uint64, truncated bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if stream == "stdout" {
		c.stdout.Write(data)
	} else {
		c.stderr.Write(data)
	}
	if truncated {
		c.trunc[stream] = true
	}
}

func (c *collector) out() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.stdout.String()
}

func testPolicy(t *testing.T) policy.Policy {
	dir := t.TempDir()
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

var testEnv = map[string]string{"PATH": "/usr/local/bin:/usr/bin:/bin"}

// waitFor polls cond until it holds or the deadline passes.
func waitFor(t *testing.T, d time.Duration, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("condition not reached before deadline")
}

func start(t *testing.T, pol policy.Policy, argv []string, sink jail.OutputSink) *jail.Exec {
	t.Helper()
	ex, err := jail.Start(jail.Request{
		Argv: argv, Env: testEnv, Cwd: "/", Policy: pol,
	}, jail.DetectFeatures(), testbin.Helper(t), sink)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	return ex
}

func TestExecEcho(t *testing.T) {
	c := newCollector()
	ex := start(t, testPolicy(t), []string{"/bin/sh", "-c", "echo hello"}, c.sink)
	if err := ex.WriteStdin(nil, true); err != nil {
		t.Fatalf("WriteStdin: %v", err)
	}
	res := ex.Wait()
	if res.Code != 0 || res.Signal != 0 {
		t.Fatalf("exit = %d/%d, want 0/0 (enforcement %v)", res.Code, res.Signal, res.Enforcement)
	}
	if c.out() != "hello\n" {
		t.Fatalf("stdout = %q, want %q", c.out(), "hello\n")
	}
	// Stage 2 always applies no_new_privs; its presence in the report
	// proves the report pipe works end to end.
	found := false
	for _, e := range res.Enforcement {
		if e == "no-new-privs" {
			found = true
		}
	}
	if !found {
		t.Fatalf("enforcement report missing no-new-privs: %v", res.Enforcement)
	}
}

func TestExecStdinRoundtrip(t *testing.T) {
	c := newCollector()
	ex := start(t, testPolicy(t), []string{"/bin/cat"}, c.sink)
	if err := ex.WriteStdin([]byte("in through the pipe\n"), false); err != nil {
		t.Fatalf("WriteStdin: %v", err)
	}
	if err := ex.WriteStdin(nil, true); err != nil {
		t.Fatalf("WriteStdin eof: %v", err)
	}
	res := ex.Wait()
	if res.Code != 0 {
		t.Fatalf("exit %d", res.Code)
	}
	if c.out() != "in through the pipe\n" {
		t.Fatalf("stdout = %q", c.out())
	}
	if err := ex.WriteStdin([]byte("late"), false); err == nil {
		t.Fatal("write after eof accepted")
	}
}

func TestExecExitCode(t *testing.T) {
	c := newCollector()
	ex := start(t, testPolicy(t), []string{"/bin/sh", "-c", "exit 42"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	if res := ex.Wait(); res.Code != 42 {
		t.Fatalf("exit = %d, want 42", res.Code)
	}
}

func TestEnvAllowlistEnforced(t *testing.T) {
	c := newCollector()
	pol := testPolicy(t)
	ex, err := jail.Start(jail.Request{
		Argv: []string{"/bin/sh", "-c", "env"},
		Env: map[string]string{
			"PATH":   "/usr/local/bin:/usr/bin:/bin",
			"SECRET": "leaky",
		},
		Cwd: "/", Policy: pol,
	}, jail.DetectFeatures(), testbin.Helper(t), c.sink)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	_ = ex.WriteStdin(nil, true)
	_ = ex.Wait()
	if strings.Contains(c.out(), "SECRET") {
		t.Fatalf("non-allowlisted env leaked into jail:\n%s", c.out())
	}
	if !strings.Contains(c.out(), "PATH=") {
		t.Fatalf("allowlisted PATH missing:\n%s", c.out())
	}
}

// #60 case 1: a protected path that does not exist, under a directory
// the policy leaves read-only, must refuse in Loom's own words before
// bwrap ever runs — not launch a jail that dies with a bare `Can't mkdir
// parents for PATH: Read-only file system` and exit 1, indistinguishable
// from the payload's own command failing.
//
// Which paths have that shape changed with protocol-change/020. The
// motivating case used to be `~/.ssh` under a whole-host read-only base
// view; under the minimal root, `/home` is not bound at all, so a
// missing path there lands in the writable root tmpfs and bwrap creates
// the mount point without complaint (measured with bubblewrap 0.6.1).
// What is still unmaskable is a missing path under one of the read-only
// system binds, so the test names one of those. `TestUnmountableProtec-
// tedAllowsTheRootTmpfs` pins the other half of the same change.
func TestStartRefusesAnUnmaskableProtectedPath(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" {
		t.Skip("this refusal only applies when bwrap builds the mount plan")
	}
	pol := testPolicy(t)
	// Under `/usr`, which SystemRoots binds read-only and no policy here
	// grants write under, and named so that no host carries it.
	missing := "/usr/share/loom-absent-protected-probe/missing"
	pol.Protected = []string{missing}
	_, err := jail.Start(jail.Request{
		Argv: []string{"/bin/sh", "-c", "echo unreachable"},
		Env:  testEnv, Cwd: "/", Policy: pol,
	}, feat, testbin.Helper(t), func(string, []byte, uint64, bool) {})
	if err == nil {
		t.Fatal("Start succeeded for a protected path bwrap cannot mask")
	}
	if !strings.Contains(err.Error(), missing) {
		t.Fatalf("refusal does not name the path: %v", err)
	}
}

// The behaviour the refusal above must not over-reach into: a missing
// protected path in a region the minimal base view leaves as the empty
// root tmpfs is one bwrap masks without complaint, so the helper has to
// start the jail rather than refuse it. `~/.ssh` on a policy granting no
// write under $HOME is exactly this shape and is the ordinary case, so a
// pre-check that flagged it would refuse most real policies.
func TestStartAcceptsAProtectedPathTheRootTmpfsCanMask(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" {
		t.Skip("this shape only arises when bwrap builds the mount plan")
	}
	pol := testPolicy(t)
	// Under the real $HOME, which no system root binds and no policy here
	// grants, and named so that no host carries it.
	home, err := os.UserHomeDir()
	if err != nil {
		t.Skipf("no home directory to place the protected path under: %v", err)
	}
	pol.Protected = []string{filepath.Join(home, "loom-absent-protected-probe")}
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "echo masked"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	if res := ex.Wait(); res.Code != 0 {
		t.Fatalf("jail exited %d, want 0: %s", res.Code, c.out())
	}
	if !strings.Contains(c.out(), "masked") {
		t.Fatalf("payload did not run: %q", c.out())
	}
}

// #63, the other half of the same anonymity: a `writable_roots` entry
// that does not exist on this host has nothing for `--bind` to bind
// from, and bwrap dies with `Can't bind mount SRC: No such file or
// directory` and exit 1 — a failure the caller cannot tell from the
// payload's own command failing. The refusal must arrive from Loom,
// before an argv exists, naming both the path and the list.
func TestStartRefusesAMissingWritableRoot(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" {
		t.Skip("this refusal only applies when bwrap builds the mount plan")
	}
	pol := testPolicy(t)
	// A path under the (real) writable root, guaranteed absent because
	// t.TempDir hands out a fresh empty directory.
	absent := pol.WritableRoots[0] + "/not-created"
	pol.WritableRoots = append(pol.WritableRoots, absent)
	_, err := jail.Start(jail.Request{
		Argv: []string{"/bin/sh", "-c", "echo unreachable"},
		Env:  testEnv, Cwd: "/", Policy: pol,
	}, feat, testbin.Helper(t), func(string, []byte, uint64, bool) {})
	if err == nil {
		t.Fatal("Start succeeded for a writable root bwrap cannot bind")
	}
	if !strings.Contains(err.Error(), absent) {
		t.Fatalf("refusal does not name the path: %v", err)
	}
	if !strings.Contains(err.Error(), "writable_roots") {
		t.Fatalf("refusal does not name the list the path came from: %v", err)
	}
}

func TestOutputTruncation(t *testing.T) {
	pol := testPolicy(t)
	pol.Limits.OutputBytes = 4096
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "head -c 100000 /dev/zero; echo tail 1>&2"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	if !res.StdoutTruncated {
		t.Fatal("stdout not marked truncated")
	}
	if res.StdoutBytes != 4096 {
		t.Fatalf("StdoutBytes = %d, want 4096", res.StdoutBytes)
	}
	if uint64(len(c.out())) != 4096 {
		t.Fatalf("delivered %d bytes, want 4096", len(c.out()))
	}
	if res.StderrTruncated {
		t.Fatal("stderr wrongly truncated (caps are per-stream)")
	}
	if res.Code != 0 {
		t.Fatalf("flooding child failed with %d; truncation must not break the child", res.Code)
	}
}

// A TERM-compliant payload must die *of the TERM*: exit status 128+15,
// not 128+9. That is a real tightening over the "not a clean exit" this
// used to ask for, which a SIGKILL satisfies just as well.
//
// It is deliberately not the test that proves the ladder reaches the
// payload, and it cannot be. Under bwrap the direct child is the
// supervisor, which reports a signalled payload by exiting 128+signal
// itself, so the status the broker sees is the same whether the payload
// took the TERM or the namespace collapsed around it. Telling those two
// apart needs a payload that can say what happened to it, which is
// TestCancelHonoursThePayloadsTermHandler below.
func TestCancelTermCompliant(t *testing.T) {
	c := newCollector()
	ex := start(t, testPolicy(t), []string{"/bin/sleep", "30"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	startT := time.Now()
	go func() {
		time.Sleep(200 * time.Millisecond)
		ex.Cancel()
	}()
	res := ex.Wait()
	if elapsed := time.Since(startT); elapsed > 10*time.Second {
		t.Fatalf("cancel took %s", elapsed)
	}
	if want := 128 + int(syscall.SIGTERM); res.Code != want {
		t.Fatalf("cancelled sleep exited %d, want %d (128+SIGTERM): %+v",
			res.Code, want, res)
	}
}

// The claim the cancel ladder actually makes: a payload gets its TERM,
// on its own terms, and what it decides to do about it survives. This is
// the assertion the jail could not satisfy before cancel.go — the
// handler ran, printed, and chose to exit 7, and the namespace teardown
// then destroyed that status and reported "killed by signal" instead.
//
// It is also the test that would notice the opposite mistake: if TERM
// stopped reaching the payload at all, the handler would never run, the
// grace would expire, and SIGKILL would report a signal rather than 7.
//
// The payload waits in short sleeps rather than one long one because a
// shell runs a trap only between commands: a TERM that arrives while it
// waits on a foreground child stays pending until that child exits. The
// TERM rung signals the processes its scan found, so a child the shell
// forks after the scan, or one caught between fork and exec while it is
// still a copy of the shell with the trap's handler installed, never
// dies of it. With `sleep 30` that child held the trap for thirty
// seconds and the KILL rung ended the payload at the grace, which a
// loaded runner hit often. With sleeps of 0.1s the shell reaches a
// command boundary within 0.1s wherever the TERM landed, and its handler
// still decides the status.
func TestCancelHonoursThePayloadsTermHandler(t *testing.T) {
	c := newCollector()
	ex := start(t, testPolicy(t),
		[]string{"/bin/sh", "-c", `trap 'exit 7' TERM; echo ready; while :; do sleep 0.1; done`},
		c.sink)
	_ = ex.WriteStdin(nil, true)
	waitFor(t, 10*time.Second, func() bool { return strings.Contains(c.out(), "ready") })
	startT := time.Now()
	ex.Cancel()
	res := ex.Wait()
	elapsed := time.Since(startT)
	if elapsed > jail.KillGrace {
		t.Fatalf("payload took %s to honour TERM, past the %s grace: %+v",
			elapsed, jail.KillGrace, res)
	}
	if res.Signal != 0 {
		t.Fatalf("payload reported killed by signal %d; its TERM handler chose to exit 7: %+v",
			res.Signal, res)
	}
	if res.Code != 7 {
		t.Fatalf("payload exit code = %d, want 7 (the status its own TERM handler chose): %+v",
			res.Code, res)
	}
}

// The other rung: a payload that ignores TERM must outlive the grace and
// be ended by the KILL, in a jail as much as out of one.
//
// The failure this test exists to catch is not "TERM killed it" — a
// SIG_IGN payload cannot be killed by TERM. It is the jail being
// demolished around a payload that was never asked to stop: under bwrap
// the group leader is the supervisor, and killing it SIGKILLs the PID
// namespace init and everything in the namespace with it. That is what
// used to happen here, in 766µs, and the escalation the test names was
// never exercised at all. See cancel.go.
func TestCancelEscalatesToKill(t *testing.T) {
	c := newCollector()
	// The child ignores TERM; only the 2s KILL escalation ends it. It
	// prints "ready" once the trap is installed — cancelling earlier
	// would TERM a shell that has not shielded itself yet.
	ex := start(t, testPolicy(t),
		[]string{"/bin/sh", "-c", `trap '' TERM; echo ready; i=0; while [ $i -lt 300 ]; do sleep 0.1 || true; i=$((i+1)); done`},
		c.sink)
	_ = ex.WriteStdin(nil, true)
	waitFor(t, 10*time.Second, func() bool { return strings.Contains(c.out(), "ready") })
	startT := time.Now()
	ex.Cancel()
	ex.Cancel() // idempotent by contract
	res := ex.Wait()
	elapsed := time.Since(startT)
	if elapsed < jail.KillGrace {
		t.Fatalf("TERM-ignoring child died in %s, before the %s grace; "+
			"nothing asked it to stop, so something tore the jail down around it: %+v",
			elapsed, jail.KillGrace, res)
	}
	if elapsed > 15*time.Second {
		t.Fatalf("escalation took %s", elapsed)
	}
	if want := 128 + int(syscall.SIGKILL); res.Code != want {
		t.Fatalf("TERM-ignoring child exited %d, want %d (128+SIGKILL): %+v",
			res.Code, want, res)
	}
}

func TestWallClockTimeout(t *testing.T) {
	pol := testPolicy(t)
	pol.Limits.WallSeconds = 1
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sleep", "30"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	startT := time.Now()
	res := ex.Wait()
	if !res.TimedOut {
		t.Fatal("TimedOut not set")
	}
	if elapsed := time.Since(startT); elapsed > 10*time.Second {
		t.Fatalf("wall timeout took %s", elapsed)
	}
}

func TestOrphanedGrandchildReaped(t *testing.T) {
	c := newCollector()
	startT := time.Now()
	ex := start(t, testPolicy(t), []string{"/bin/sh", "-c", "sleep 30 & echo spawned"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	// Wait returns only after every holder of the output pipe is dead;
	// returning promptly proves the orphan was reaped by the pgroup
	// sweep (or the dying PID namespace under bwrap).
	if elapsed := time.Since(startT); elapsed > 10*time.Second {
		t.Fatalf("orphan held the jail open for %s", elapsed)
	}
	if res.Code != 0 {
		t.Fatalf("exit %d", res.Code)
	}
}

// A policy that names "/" as a readable root — which is exactly what a
// jailed build asking for the toolchain sends, and what the code-mode
// session base sends — must still get the fresh /proc and the minimal
// /dev the new namespaces need. The base view is `--ro-bind / /`, so the
// host's procfs and device tree are in the jail until the two mask
// mounts cover them; a bind of "/" emitted after those masks puts them
// straight back.
//
// Two distinct things go wrong when it does, and this test asserts both
// because they fail independently.
//
// /proc is a confinement gap: every host process, its command line and
// its environment, readable from inside a jail that reports itself fully
// enforced, with /proc/self resolving to the host pid.
//
// /dev is a functional break, and it is the one that made
// `make e2e-codemode` look like a timeout. bwrap binds with MS_NODEV
// unless asked for --dev-bind, so the re-exposed host device tree is a
// nodev view in which no node can be opened at all. The BEAM that
// `gleam build` spawns retries openat("/dev/null", O_WRONLY) against the
// resulting EACCES forever; the build never returns. See issue #37.
func TestFreshProcAndDevSurviveAReadableRootOfSlash(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" {
		t.Skip("a private /proc and /dev are bwrap's to mount; no bwrap here")
	}
	pol := testPolicy(t)
	pol.ReadableRoots = []string{"/"}
	c := newCollector()
	// Every field is computed before anything is written, and the write
	// goes to stdout, because in the broken jail /dev/null cannot be
	// opened and a probe that redirected to it would die before
	// reporting.
	ex := start(t, pol, []string{"/bin/sh", "-c",
		`p=$(ls -d /proc/[0-9]* | wc -l); i=$(tr "\0" " " < /proc/1/cmdline | cut -c1-24); ` +
			`if echo x > /dev/null; then d=ok; else d=EACCES; fi; ` +
			`if (exec 8<> /proc/self/oom_score_adj) 2>/dev/null; then w=WRITABLE; else w=denied; fi; ` +
			`if (exec 9<> /proc/sys/kernel/randomize_va_space) 2>/dev/null; then k=WRITABLE; else k=denied; fi; ` +
			`echo "pids=$p devnull=$d procwrite=$w hostknob=$k init=$i"`},
		c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	if res.Code != 0 {
		t.Fatalf("probe failed: %+v", res)
	}
	out := strings.TrimSpace(c.out())

	// The helper's own pid is a process the jail must not be able to see.
	// Counting is the readable assertion; this is the sharp one.
	hostPids := len(hostProcDirs(t))
	var jailPids int
	for _, field := range strings.Fields(out) {
		if n, ok := strings.CutPrefix(field, "pids="); ok {
			jailPids, _ = strconv.Atoi(n)
		}
	}
	if jailPids == 0 {
		t.Fatalf("probe produced no pid count: %q", out)
	}
	// bwrap's own jail holds the supervisor's init, stage 2 and the
	// probe's own pipeline: a handful. The host has every process on the
	// machine. A jail seeing anything close to the host's count is
	// looking at the host's procfs.
	if jailPids > 16 || jailPids >= hostPids {
		t.Fatalf("jail sees %d pids in /proc (host has %d): the fresh procfs was "+
			"undone by a later bind of \"/\". Output: %q", jailPids, hostPids, out)
	}
	// And pid 1 in there is the jail's own init, not the host's.
	hostInit, err := os.ReadFile("/proc/1/cmdline")
	if err == nil && len(hostInit) > 4 {
		head := strings.TrimSpace(strings.ReplaceAll(string(hostInit[:min(24, len(hostInit))]), "\x00", " "))
		if head != "" && strings.Contains(out, head) {
			t.Fatalf("jail's /proc/1 is the *host* init (%q): %q", head, out)
		}
	}
	// The sharp one for #37: a device node the jail owns must be
	// openable. When the host /dev is back, it is not — and nothing in
	// the jail that wants a null sink will ever make progress again.
	if !strings.Contains(out, "devnull=ok") {
		t.Fatalf("jail cannot open /dev/null: the minimal /dev was undone by a "+
			"later bind of \"/\" and re-exposed the host device tree nodev. Output: %q", out)
	}
	// Opening proc files O_RDWR without writing any bytes is a non-mutating
	// witness for whether the Landlock grant widened /proc. oom_score_adj is
	// otherwise writable and catches the grant even when bwrap independently
	// remounts /proc/sys read-only; the sysctl checks the host-global case.
	if feat.LandlockABI > 0 && (!strings.Contains(out, "procwrite=denied") ||
		!strings.Contains(out, "hostknob=denied")) {
		t.Fatalf("Landlock allows write access through the jail's private "+
			"/proc: %q", out)
	}
}

func hostProcDirs(t *testing.T) []string {
	t.Helper()
	entries, err := os.ReadDir("/proc")
	if err != nil {
		t.Fatalf("read /proc: %v", err)
	}
	var pids []string
	for _, e := range entries {
		if _, err := strconv.Atoi(e.Name()); err == nil {
			pids = append(pids, e.Name())
		}
	}
	return pids
}

// Feature-gated integration probes: enforced when the kernel offers the
// layer, skipped (with the reason) when the environment denies it.

func TestWriteOutsideRootsDenied(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" && feat.LandlockABI == 0 {
		t.Skipf("needs bwrap or Landlock; neither available (%s)", feat.LandlockReason)
	}
	victim := t.TempDir() + "/victim"
	pol := testPolicy(t) // writable root is a *different* temp dir
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "echo escaped > " + victim + " && echo WROTE"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	_ = ex.Wait()
	if strings.Contains(c.out(), "WROTE") {
		t.Fatal("write outside writable roots succeeded")
	}
	if _, err := os.Stat(victim); err == nil {
		t.Fatal("victim exists on host")
	}
}

func TestProtectedPathMasked(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" {
		t.Skip("protected-path masking needs bwrap (Landlock has no deny rules)")
	}
	dir := t.TempDir()
	secret := dir + "/secret"
	if err := os.WriteFile(secret, []byte("original"), 0o600); err != nil {
		t.Fatal(err)
	}
	pol := testPolicy(t)
	pol.WritableRoots = []string{dir}
	pol.Protected = []string{secret}
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "echo clobbered > " + secret}, c.sink)
	_ = ex.WriteStdin(nil, true)
	_ = ex.Wait()
	got, err := os.ReadFile(secret)
	if err != nil || string(got) != "original" {
		t.Fatalf("protected file modified: %q, %v", got, err)
	}
}

func TestNetworkOffSocketDenied(t *testing.T) {
	feat := jail.DetectFeatures()
	if !feat.Seccomp {
		t.Skip("kernel lacks seccomp filter support")
	}
	c := newCollector()
	ex := start(t, testPolicy(t), []string{testbin.Helper(t), "--probe-socket"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	if !strings.Contains(c.out(), "socket-denied") {
		t.Fatalf("expected socket-denied, got %q (exit %d)", c.out(), res.Code)
	}
}

// proxyPolicy is testPolicy with the proxy network mode, an allowlist and
// the helper-chosen proxy address.
func proxyPolicy(t *testing.T, allow ...string) policy.Policy {
	pol := testPolicy(t)
	pol.Network = policy.Network{Mode: policy.NetworkProxy, Allow: allow}
	return pol
}

// needEgressJail skips where proxy mode cannot run: it needs bwrap's fresh
// network namespace and the seccomp loopback program, and Start refuses it
// otherwise.
func needEgressJail(t *testing.T) {
	t.Helper()
	feat := jail.DetectFeatures()
	if feat.BwrapPath == "" || !feat.Seccomp {
		t.Skip("proxy mode needs bwrap's network namespace and the seccomp filter")
	}
}

// A payload cannot reach a host listener under proxy mode, because the
// proxy is the only way out and a direct connection would bypass the
// allowlist. The loopback seccomp program admits AF_INET stream sockets for
// the relay's sake, so merely creating one proves nothing; the claim is that
// a connection cannot leave the jail's own network namespace. The test holds
// a listener on the host's loopback and has the jailed payload dial it: the
// dial must fail, and the payload must still be unable to bind a port of its
// own that a host process could reach.
func TestNetworkProxySocketDenied(t *testing.T) {
	needEgressJail(t)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener on the host: %v", err)
	}
	defer listener.Close()
	go func() {
		for {
			if c, err := listener.Accept(); err != nil {
				return
			} else {
				c.Close()
			}
		}
	}()

	pol := proxyPolicy(t, "registry.npmjs.org")
	c := newCollector()
	ex := start(t, pol, []string{testbin.Helper(t), "--probe-connect", listener.Addr().String()}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	out := c.out()
	if strings.Contains(out, "connected") {
		t.Fatalf("the jailed payload reached a host listener under proxy mode: %q", out)
	}
	if !strings.Contains(out, "connect-failed") {
		t.Fatalf("probe inconclusive under proxy mode (exit %d, out %q)", res.Code, out)
	}

	// The sockets the proxy does not need stay refused by the filter. A
	// bind inside the jail is not host-reachable (the namespace is fresh,
	// which the dial above proved), so the second claim is the one the
	// filter can actually make: every socket family but the relay's two is
	// EPERM, and a destination off the jail's own loopback is unreachable.
	c = newCollector()
	ex = start(t, pol, []string{testbin.Helper(t), "--probe-loopback", "battery"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res = ex.Wait()
	got := parseProbe(c.out())
	if len(got) == 0 {
		t.Fatalf("the loopback probe produced nothing under proxy mode (exit %d, out %q)",
			res.Code, c.out())
	}
	for _, key := range []string{"socket-inet6-stream", "socket-inet-dgram",
		"socket-packet", "socket-netlink-audit"} {
		if got[key] != "EPERM" {
			t.Errorf("under proxy mode %s = %q, want EPERM", key, got[key])
		}
	}
	if got["connect-private"] != "ENETUNREACH" {
		t.Errorf("under proxy mode connect-private = %q, want ENETUNREACH", got["connect-private"])
	}
}

// A proxy-mode execution reports the proxy layer as applied, with the port
// and the relay mode, and no longer as skipped: the helper enforces the
// allowlist, so there is nothing unenforced to report.
func TestNetworkProxyReportsApplied(t *testing.T) {
	needEgressJail(t)
	pol := proxyPolicy(t, "registry.npmjs.org")
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "true"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	joined := strings.Join(res.Enforcement, "|")
	if !strings.Contains(joined, jail.EgressAppliedPrefix) ||
		!strings.Contains(joined, ",mode="+jail.EgressModeUnixRelay) {
		t.Fatalf("enforcement %v lacks the applied proxy entry", res.Enforcement)
	}
	if strings.Contains(joined, "skip:network-proxy") {
		t.Fatalf("proxy mode is still reported as skipped: %v", res.Enforcement)
	}
	for _, want := range []string{"bwrap", "seccomp-net"} {
		if !strings.Contains(joined, want) {
			t.Errorf("enforcement %v lacks %s", res.Enforcement, want)
		}
	}
}

// Inside a proxy jail the payload reaches the helper's proxy on its own
// loopback, through the socket the relay carries out of the namespace. A
// host the allowlist does not name is refused by the proxy, and one it does
// name is dialled from the host: with nothing listening on the host's 443
// the proxy answers 502, which is the proof of the matcher's decision and
// the host-side dial, since a CONNECT that never reached the proxy could
// produce no proxy answer at all.
func TestNetworkProxyDecidesByTheAllowlist(t *testing.T) {
	needEgressJail(t)
	c := newCollector()
	ex := start(t, proxyPolicy(t, "allowed.example"),
		[]string{testbin.Helper(t), "--probe-egress"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	if out := c.out(); !strings.Contains(out, "proxy-refused") {
		t.Fatalf("a host outside the allowlist was not refused by the proxy: %q (exit %d)",
			out, res.Code)
	}

	// The allowed case names the host the witness asks for: the probe sends
	// CONNECT allowed.invalid:443, so an allowlist naming anything else is a
	// denial rather than an allowance. `.invalid` never resolves, so the
	// proxy's 502 is the evidence of the matcher's decision and the dial.
	c = newCollector()
	ex = start(t, proxyPolicy(t, "allowed.invalid"),
		[]string{testbin.Helper(t), "--probe-egress"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res = ex.Wait()
	out := c.out()
	if !strings.Contains(out, "proxy-dialed") && !strings.Contains(out, "tunnel-open") {
		t.Fatalf("an allowed host was neither dialled from the host nor tunnelled: %q (exit %d)",
			out, res.Code)
	}
}

func TestForkBombCapped(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.CgroupDir == "" {
		t.Skipf("no delegated cgroup v2 (%s)", feat.CgroupReason)
	}
	pol := testPolicy(t)
	pol.Limits.Pids = 8
	c := newCollector()
	// Keep stderr on the existing pipe. A redirection on the compound loop
	// would make Landlock reject the loop before it attempts any forks.
	script := "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do sleep 1 & done; wait; echo attempted"
	ex := start(t, pol, []string{"/bin/sh", "-c", script}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	if res.PidsMaxEvents == 0 {
		t.Fatal("no pids.max denials recorded for a 16-way fork burst under pids=8")
	}
}

// A settled execution leaves no cgroup behind. Under bwrap the helper's
// direct child is reaped while the process that built the jail's
// namespaces is still in the cgroup, killed and tearing them down, and an
// rmdir in that window fails with EBUSY. Every exec cgroup leaked that way
// until Cleanup waited for the kernel to report the cgroup empty.
func TestSettledExecutionRemovesItsCgroup(t *testing.T) {
	feat := jail.DetectFeatures()
	if feat.CgroupDir == "" {
		t.Skipf("no delegated cgroup v2 (%s)", feat.CgroupReason)
	}
	pol := testPolicy(t)
	pol.Limits.Pids = 32
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "true"}, c.sink)

	// The request carries ID 0, and the direct child leads its own group.
	dir := filepath.Join(feat.CgroupDir, "exec-0-"+strconv.Itoa(ex.Pgid()))
	if _, err := os.Stat(dir); err != nil {
		t.Fatalf("exec cgroup %s was not created: %v", dir, err)
	}
	_ = ex.WriteStdin(nil, true)
	_ = ex.Wait()
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("exec cgroup %s survived settlement (stat: %v)", dir, err)
	}
}

// A policy asking for ceilings only cgroups can hold must come back
// saying whether it got them. Either outcome is honest; silence is not,
// and silence is what a full-enforcement demand reads as success.
//
// The assertion holds on both kinds of machine, which is the point: a
// developer container with no v2 delegation reports the skip, a host
// with a delegated base reports the layer, and neither reports nothing.
func TestCgroupCeilingsAreEitherAppliedOrReportedSkipped(t *testing.T) {
	pol := testPolicy(t)
	pol.Limits.Pids = 32
	pol.Limits.MemBytes = 256 << 20
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "true"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()

	applied, skipped := false, false
	for _, e := range res.Enforcement {
		switch {
		case e == jail.CgroupSkipPrefix:
			applied = true
		case strings.HasPrefix(e, "skip:"+jail.CgroupSkipPrefix):
			skipped = true
		}
	}
	if applied == skipped {
		t.Fatalf("mem/pids ceilings were demanded; enforcement %v says neither "+
			"that a cgroup held them nor that none did", res.Enforcement)
	}
	if skipped && jail.DetectFeatures().CgroupDir != "" {
		t.Fatalf("a delegated cgroup base exists but the ceilings were skipped: %v",
			res.Enforcement)
	}
}

// The converse: an execution that asked for no cgroup-held ceiling has
// no cgroup gap to report, and inventing one would devalue every real
// skip entry the broker refuses on.
func TestNoCgroupSkipWhenNoCeilingWasDemanded(t *testing.T) {
	pol := testPolicy(t) // Limits.Pids and MemBytes both zero
	c := newCollector()
	ex := start(t, pol, []string{"/bin/sh", "-c", "true"}, c.sink)
	_ = ex.WriteStdin(nil, true)
	res := ex.Wait()
	for _, e := range res.Enforcement {
		if strings.HasPrefix(e, "skip:"+jail.CgroupSkipPrefix) {
			t.Fatalf("nothing cgroup-held was demanded: %v", res.Enforcement)
		}
	}
}
