// loom-exec is Loom's kernel-enforcement helper (WP-H).
//
// Roles, selected by the first argument:
//
//	(none)          server mode: read the base SandboxPolicyV1 from fd 3,
//	                then speak the Part 1.4 framing protocol on stdio.
//	--allow-unenforced
//	                server mode on a platform Loom has no jail for. Without
//	                it, such a build refuses to serve rather than run
//	                model-influenced code with nothing enforcing the policy.
//	--exec          stage 2 (restrict-and-exec): read the policy from
//	                fd 3, apply Landlock/seccomp/rlimits to self, report
//	                on fd 4, execve the target. Spawned by server mode,
//	                inside bwrap when available.
//	--self-test     run the sandbox regression probes against the live
//	                kernel; prints ENFORCED/SKIPPED per probe and an
//	                honest summary. Nonzero exit only when an enforceable
//	                probe fails.
//	--probe-socket  (internal) attempt socket(AF_INET, SOCK_STREAM) and
//	                report; the self-test's network-off witness.
//	--probe-loopback (internal) the Linux witness for network mode
//	                loopback: raw socket calls reporting their errno.
//	--probe-egress  (internal) the witness for network mode proxy: issue
//	                one CONNECT for allowed.invalid:443 through the proxy and
//	                report the proxy's answer.
//	--probe-connect ADDR
//	                (internal) dial the TCP address ADDR with a short
//	                timeout and report whether it connected; the witness that a
//	                jail cannot reach a host listener.
//	--egress-relay --listen ADDR --connect SOCKET
//	                (internal) the jail-side relay of network mode proxy
//	                on Linux, started by --exec inside the jail.
//	--probe-setsid  (internal) leave the process group with setsid(2) and
//	                then hold stdout open; the self-test's witness that a
//	                session escape does not outlive the jail.
//	--publish-git-identity POLICY_BASE64 WORKSPACE ENTRIES_JSON
//	                publish fixed Git identity data through an original
//	                policy root; runs no submitted command or shell.
package main

import (
	"bufio"
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/cgroup"
	"github.com/roasbeef/loom/sandbox/internal/framing"
	"github.com/roasbeef/loom/sandbox/internal/jail"
	"github.com/roasbeef/loom/sandbox/internal/selftest"
	"github.com/roasbeef/loom/sandbox/internal/server"

	"golang.org/x/sys/unix"
)

func main() {
	args := os.Args[1:]
	switch {
	case len(args) == 0:
		runServer(serverConfig{})
	case args[0] == jail.AllowUnenforcedFlag || args[0] == cgroupBaseFlag:
		cfg, err := parseServerArgs(args)
		if err != nil {
			fmt.Fprintf(os.Stderr, "loom-exec: %v\n%s", err, usage)
			os.Exit(2)
		}
		runServer(cfg)
	case args[0] == "--exec":
		runStage2(args[1:])
	case args[0] == "--publish-git-identity":
		if err := jail.RunGitIdentityPublication(args[1:]); err != nil {
			// The harness captures stdout and lets stderr pass through to
			// the daemon log, so the fixed reason goes to both: the log for
			// the operator, stdout for the session-start error. Errors from
			// this mode never carry policy, path, or identity values. The
			// caller receives a single fixed `loom-exec:` reason line on
			// stdout and treats it as a bounded, sanitised reason, never
			// as a value.
			fmt.Fprintf(os.Stdout, "loom-exec: %v\n", err)
			fmt.Fprintf(os.Stderr, "loom-exec: %v\n", err)
			os.Exit(1)
		}
	case args[0] == "--self-test":
		selfExe, err := os.Executable()
		if err != nil {
			fmt.Fprintf(os.Stderr, "loom-exec: cannot resolve own executable: %v\n", err)
			os.Exit(1)
		}
		if !selftest.Run(os.Stdout, selfExe) {
			os.Exit(1)
		}
	case args[0] == "--probe-socket":
		probeSocket()
	case args[0] == "--probe-loopback":
		probeLoopback(args[1:])
	case args[0] == jail.EgressRelayFlag:
		runEgressRelay(args[1:])
	case args[0] == "--probe-egress":
		probeEgress(args[1:])
	case args[0] == "--probe-connect":
		probeConnect(args[1:])
	case args[0] == "--probe-setsid":
		probeSetsid()
	case args[0] == "--probe-fork":
		probeFork()
	case args[0] == "--help" || args[0] == "-h":
		fmt.Fprint(os.Stderr, usage)
		os.Exit(0)
	default:
		fmt.Fprintf(os.Stderr, "loom-exec: unknown argument %q\n%s", args[0], usage)
		os.Exit(2)
	}
}

const usage = `usage: loom-exec [--self-test] [--allow-unenforced] [--cgroup-base DIR]
Server mode (no arguments) expects a SandboxPolicyV1 on fd 3 and the
framing protocol on stdin/stdout. --exec, --probe-socket,
--probe-setsid, --probe-fork, --probe-loopback, --probe-egress,
--probe-connect and --egress-relay are internal. --allow-unenforced serves anyway on a
platform with no jail (Windows and unknown targets); without it such a build refuses
to serve at all. --cgroup-base names a delegated, process-empty cgroup v2
directory to create per-exec cgroups under (` + cgroup.BaseEnvVar + ` does
the same); without one, memory and process ceilings are reported skipped
rather than silently dropped.
--publish-git-identity POLICY_BASE64 WORKSPACE ENTRIES_JSON is the internal,
fixed Git identity publisher; it executes no supplied program or shell.
`

// cgroupBaseFlag names the delegated cgroup v2 base on the command
// line. The broker passes it through SpawnConfig's extra helper
// arguments; a systemd unit is likelier to set the environment variable
// instead, and either reaches the same place.
const cgroupBaseFlag = "--cgroup-base"

// serverConfig is everything server mode takes from its arguments.
type serverConfig struct {
	allowUnenforced bool
	// cgroupBase is empty when unset, which leaves the environment (and
	// then the own-cgroup fallback) to answer.
	cgroupBase string
}

// parseServerArgs reads the server-mode flags. Unknown arguments are an
// error rather than a shrug: a misspelled --cgroup-base that were
// ignored would leave the helper silently without the ceilings the
// operator meant to grant it.
func parseServerArgs(args []string) (serverConfig, error) {
	var cfg serverConfig
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case jail.AllowUnenforcedFlag:
			cfg.allowUnenforced = true
		case cgroupBaseFlag:
			if i+1 >= len(args) {
				return cfg, fmt.Errorf("%s requires a directory", cgroupBaseFlag)
			}
			cfg.cgroupBase = args[i+1]
			i++
		default:
			return cfg, fmt.Errorf("unknown server argument %q", args[i])
		}
	}
	return cfg, nil
}

// runServer starts the frame loop, unless this build has no jail for its
// platform and the caller did not explicitly ask for one without.
//
// The refusal is deliberate and is not the same decision as running
// degraded. A Linux host missing bwrap or Landlock still enforces
// something and could enforce the rest; a build with no jail enforces
// nothing, and `network: off` in a policy would be a sentence with no
// verb. The broker refuses degraded results only when the caller demanded
// full enforcement, so a BestEffort caller — code mode is one — would
// otherwise run model-written programs unconfined and call it a success.
func runServer(cfg serverConfig) {
	if refusal := jail.Platform().Refusal(cfg.allowUnenforced); refusal != "" {
		fmt.Fprintf(os.Stderr, "loom-exec: %s\n", refusal)
		os.Exit(1)
	}
	basePol, err := server.ReadBasePolicy()
	if err != nil {
		// The spec's first duty: a strict parse of fd 3. Failure is a
		// hard error exit before any frame is exchanged.
		fmt.Fprintf(os.Stderr, "loom-exec: %v\n", err)
		os.Exit(1)
	}
	selfExe, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "loom-exec: cannot resolve own executable: %v\n", err)
		os.Exit(1)
	}
	cgroupBase := cfg.cgroupBase
	if cgroupBase == "" {
		cgroupBase = cgroup.BaseFromEnv()
	}
	feat := jail.DetectFeaturesWith(cgroupBase)
	sweepStaleCgroups(feat)
	conn := framing.NewConn(os.Stdin, os.Stdout)
	if err := server.New(conn, feat, selfExe, basePol).Run(); err != nil {
		fmt.Fprintf(os.Stderr, "loom-exec: %v\n", err)
		os.Exit(1)
	}
}

// sweepStaleCgroups removes the per-execution cgroups that killed helpers left
// in the delegated base (issue #702), before this helper serves anything.
//
// It runs only here, in server mode, and only when detection accepted a base:
// the self-test and the probes also detect features, and none of them owns the
// base. The sweep is best effort, because a directory it cannot remove costs
// kernel memory and never correctness, so a failure is reported on stderr and
// the helper serves regardless. Nothing is printed when there was nothing to
// remove, which is every start but the one after a kill.
func sweepStaleCgroups(feat jail.Features) {
	if feat.CgroupDir == "" {
		return
	}
	removed, err := cgroup.Sweep(feat.CgroupDir)
	if removed > 0 {
		fmt.Fprintf(os.Stderr, "loom-exec: removed %d stale execution cgroup(s) from %s\n", removed, feat.CgroupDir)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "loom-exec: stale cgroup sweep of %s: %v\n", feat.CgroupDir, err)
	}
}

func runStage2(rest []string) {
	cfg, err := parseStage2Args(rest)
	if err != nil {
		stage2Fail(err.Error())
	}
	if err := jail.RunStage2(cfg); err != nil {
		stage2Fail(err.Error())
	}
}

// parseStage2Args reads the stage-2 command line the supervising helper
// built: its own flags, then `--`, then the payload's argv, which is taken
// verbatim so nothing in it is ever read as a flag. An unknown flag before
// `--` is an error, because a helper that sent one would expect it honoured.
func parseStage2Args(rest []string) (jail.Stage2Config, error) {
	var cfg jail.Stage2Config
	var err error
	i := 0
	for i < len(rest) {
		flag := rest[i]
		value := func(what string) (string, error) {
			if i+1 >= len(rest) {
				return "", fmt.Errorf("%s requires a value", what)
			}
			i++
			return rest[i], nil
		}
		switch flag {
		case "--cwd":
			if cfg.Cwd, err = value(flag); err != nil {
				return cfg, err
			}
		case jail.ScratchMountedFlag:
			cfg.ScratchMounted = true
		case jail.EgressRelayFlag:
			// The relay's two flags follow, in the order the helper writes
			// them; one missing is a usage error rather than a relay started
			// with half a destination.
			if i+4 >= len(rest) || rest[i+1] != jail.EgressRelayListen ||
				rest[i+3] != jail.EgressRelayConnect {
				return cfg, fmt.Errorf("%s requires %s ADDR %s SOCKET",
					jail.EgressRelayFlag, jail.EgressRelayListen, jail.EgressRelayConnect)
			}
			cfg.EgressRelay = &jail.EgressRelayConfig{
				Listen: rest[i+2], Connect: rest[i+4],
			}
			i += 4
		case jail.EgressAppliedFlag:
			if cfg.EgressPort, err = value(flag); err != nil {
				return cfg, err
			}
		case "--":
			cfg.Argv = rest[i+1:]
			return cfg, nil
		default:
			return cfg, fmt.Errorf("unknown stage-2 argument %q", flag)
		}
		i++
	}
	return cfg, nil
}

// runEgressRelay is the relay role of network mode proxy on Linux. It is
// started by stage 2 inside the jail with its standard streams on the null
// device, so its exit code is its only report: 126 says it could not listen
// or could not accept, which stage 2 turns into a refusal of the execution.
func runEgressRelay(args []string) {
	if err := jail.RunEgressRelayFlags(args); err != nil {
		os.Exit(126)
	}
}

// probeConnect is the witness that a jail cannot reach a listener on the
// host. It dials addr with a short timeout and prints one token: `connected`
// when the dial succeeded, `connect-failed: <reason>` when it did not. The
// self-test reads the first as the failure and the second as the proof. The
// address is the caller's, a host listener the test started; nothing here
// parses it.
func probeConnect(args []string) {
	if len(args) != 1 {
		fmt.Println("usage: --probe-connect ADDR")
		os.Exit(2)
	}
	conn, err := net.DialTimeout("tcp", args[0], 5*time.Second)
	if err != nil {
		fmt.Printf("connect-failed: %v\n", err)
		os.Exit(1)
	}
	_ = conn.Close()
	fmt.Println("connected")
}

// probeEgress is the self-test's witness for network mode proxy. It opens
// a TCP connection to the proxy the environment names, sends one CONNECT for
// allowed.invalid on the proxy's fixed port, and prints what the proxy
// answered. It reads no tunnelled byte and sends nothing after the request
// head.
//
// The target is always a name under `.invalid`, the reserved TLD that never
// resolves (RFC 2606), on the one port a CONNECT may name. The proxy dials
// from the host, and its dial refuses loopback, link-local, unspecified and
// multicast addresses, so the self-test cannot use `localhost` as an
// admitted target the way a unit test does: that is refused at the dial and
// would look like a failure. A name under `.invalid` is admitted by the
// allowlist when it names it and fails at resolution, and the proxy answers
// 502; refused by the allowlist it answers 403. Both answers come from the
// proxy, so both prove the request reached it from inside the jail.
//
// The answers it tells apart are the evidence:
//
//	tunnel-open    the proxy admitted the host and a tunnel opened.
//	proxy-refused  the proxy refused the CONNECT (403: not on the allowlist,
//	               or on the deny list).
//	proxy-dialed   the proxy admitted the host and dialled it from the
//	               host, and it could not be resolved or reached (502). This
//	               is the proof of the allowlist decision and the host-side
//	               dial.
//	proxy-other    any other status line.
//	proxy-unreachable  no proxy could be reached from inside the jail.
func probeEgress(args []string) {
	if len(args) != 0 {
		fmt.Println("usage: --probe-egress")
		os.Exit(2)
	}
	proxy := os.Getenv("HTTPS_PROXY")
	if proxy == "" {
		proxy = os.Getenv("https_proxy")
	}
	// The proxy URL is the helper's, carrying the per-execution token as
	// the password after a fixed username. url.Parse reads both out of it,
	// and they are sent back as the `Proxy-Authorization: Basic` header an
	// HTTP client sends for that URL: base64 of `user:pass`, whatever the
	// URL spelled. This mirrors a real client rather than re-writing the
	// credential, so the probe exercises the path a payload's HTTP client
	// takes.
	parsed, err := url.Parse(proxy)
	if err != nil || parsed.Host == "" {
		fmt.Println("proxy-unreachable: no proxy address in the environment")
		os.Exit(1)
	}
	_, port, err := net.SplitHostPort(parsed.Host)
	if err != nil {
		fmt.Println("proxy-unreachable: no proxy address in the environment")
		os.Exit(1)
	}
	conn, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", port), 5*time.Second)
	if err != nil {
		fmt.Printf("proxy-unreachable: %v\n", err)
		os.Exit(1)
	}
	defer conn.Close()
	auth := ""
	if parsed.User != nil {
		user := parsed.User.Username()
		pass, _ := parsed.User.Password()
		// A client with a URL that carries no password sends `user:`, which
		// the proxy accepts only when the username is the token; this probe
		// sends what such a client would send.
		auth = "Proxy-Authorization: Basic " +
			base64.StdEncoding.EncodeToString([]byte(user+":"+pass)) + "\r\n"
	}
	// The target cannot resolve: the proxy must admit it by name and fail
	// at the dial, which is the 502 that proves both.
	const target = "allowed.invalid:443"
	fmt.Fprint(conn, "CONNECT "+target+" HTTP/1.1\r\nHost: "+target+"\r\n"+auth+"\r\n")
	// The proxy may spend its whole dial timeout on the name, as it does where
	// no DNS answers, and only then refuse. The probe has to outlast that, or
	// the two run out together and a refusal reads as a dead proxy.
	conn.SetReadDeadline(time.Now().Add(jail.EgressDialTimeout + 5*time.Second))
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		fmt.Printf("proxy-unreachable: %v\n", err)
		os.Exit(1)
	}
	switch {
	case strings.Contains(line, " 200 "):
		fmt.Println("tunnel-open")
	case strings.Contains(line, " 403 "):
		fmt.Println("proxy-refused")
	case strings.Contains(line, " 502 "):
		fmt.Println("proxy-dialed")
	default:
		fmt.Printf("proxy-other: %s\n", strings.TrimSpace(line))
		os.Exit(2)
	}
}

// stage2Fail reports on stderr (which reaches the broker as exec_out on
// the "stderr" stream) and exits 126, the conventional
// "found but cannot execute" code.
func stage2Fail(msg string) {
	fmt.Fprintf(os.Stderr, "loom-exec[stage2]: %s\n", msg)
	os.Exit(126)
}

// probeSetsid is the escape half of the pgroup contract. The helper
// kills the child's *process group*, so a process that starts its own
// session with setsid(2) is out of reach of that signal; only bwrap's
// PID namespace, which dies with its init, still covers it. This mode
// performs exactly that escape and then holds stdout open for longer
// than the self-test is willing to wait, so "the jail returned promptly"
// is proof the escapee was reaped rather than merely unobserved.
func probeSetsid() {
	if _, err := unix.Setsid(); err != nil {
		// Already a process group leader: the escape did not happen, so
		// nothing about containment was tested. Say which it was.
		fmt.Println("setsid-denied")
		os.Exit(1)
	}
	fmt.Println("setsid-ok")
	time.Sleep(probeSetsidHold)
	fmt.Println("setsid-survived")
}

// probeSetsidHold is how long the escapee lingers. It only has to
// outlast the self-test's patience; see internal/selftest.
const probeSetsidHold = 30 * time.Second

// probeSocket attempts to create and bind an AF_INET stream socket, printing
// exactly one token on stdout. Linux seccomp denies creation; macOS Seatbelt
// denies use. In either backend, "socket-created" means the process obtained a
// usable direct IP socket under a policy that forbids one.
func probeSocket() {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_STREAM, 0)
	if err == nil {
		err = unix.Bind(fd, &unix.SockaddrInet4{
			Addr: [4]byte{127, 0, 0, 1},
		})
		_ = unix.Close(fd)
	}
	if err == nil {
		fmt.Println("socket-created")
		os.Exit(0)
	}
	if errors.Is(err, unix.EPERM) || errors.Is(err, unix.EACCES) {
		fmt.Println("socket-denied-permission")
		os.Exit(1)
	}
	fmt.Printf("socket-error:%v\n", err)
	os.Exit(2)
}

// probeFork holds more children than the self-test's process rlimit permits.
// The first refused spawn is the macOS witness that RLIMIT_NPROC took effect.
func probeFork() {
	children := make([]*exec.Cmd, 0, 64)
	var forkErr error
	for i := 0; i < cap(children); i++ {
		cmd := exec.Command("/bin/sleep", "2")
		if err := cmd.Start(); err != nil {
			forkErr = err
			break
		}
		children = append(children, cmd)
	}
	for _, child := range children {
		_ = child.Process.Kill()
		_ = child.Wait()
	}
	if errors.Is(forkErr, unix.EAGAIN) && len(children) > 0 {
		fmt.Println("fork-denied-eagain")
		os.Exit(1)
	}
	if forkErr != nil {
		fmt.Printf("fork-error:%v\n", forkErr)
		os.Exit(2)
	}
	fmt.Println("fork-all-started")
}
