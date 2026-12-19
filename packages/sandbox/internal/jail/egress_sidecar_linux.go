//go:build linux

// The Linux half of the egress proxy sidecar (protocol-change/137).
//
// The jail has its own network namespace whose only interface is `lo`, so
// a listener on the host's loopback is unreachable from inside it, and the
// helper has no way to listen inside a namespace that does not exist yet.
// What crosses the boundary is a filesystem path: the helper listens on an
// AF_UNIX socket in a private directory, that directory is bound
// read-only into the jail as an explicit mount (so it survives the masks
// and the scratch tmpfs, by rule 1a of the mount plan), and a relay inside
// the jail carries TCP on the jail's own loopback to that socket.
//
// The relay is a child of stage 2, forked after the seccomp filter and
// Landlock are applied and before the execve, so it inherits both: the
// loopback seccomp program admits exactly the two socket families it uses,
// AF_UNIX and AF_INET stream. It lives in the jail's PID and network
// namespaces, so it dies with the jail; the helper's process-group sweep
// reaches it as it reaches every other descendant.

package jail

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"time"
)

// egressSocketName is the AF_UNIX socket inside the sidecar's directory.
const egressSocketName = "proxy.sock"

// startEgressListener starts the proxy on an AF_UNIX socket in a fresh
// mode-0700 directory under the helper's temp directory and returns the
// sidecar. The directory and its socket are removed when the sidecar closes.
func startEgressListener(rules EgressRules, token string) (*EgressSidecar, error) {
	dir, err := os.MkdirTemp("", "loom-egress-")
	if err != nil {
		return nil, fmt.Errorf("jail: network mode proxy: create private "+
			"socket directory: %w", err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		_ = os.RemoveAll(dir)
		return nil, fmt.Errorf("jail: network mode proxy: protect private "+
			"socket directory: %w", err)
	}
	socket := dir + "/" + egressSocketName
	ln, err := net.Listen("unix", socket)
	if err != nil {
		_ = os.RemoveAll(dir)
		// An AF_UNIX socket path is limited to about a hundred bytes
		// (104 on macOS, 108 on Linux), and the limit is reached when the
		// helper's temp directory has a long name. The refusal names the
		// length, because "invalid argument" alone does not say what to
		// shorten.
		return nil, fmt.Errorf("jail: network mode proxy: listen on %s "+
			"(%d bytes; an AF_UNIX socket path is limited to about 100): %w; "+
			"set TMPDIR to a shorter directory for the helper",
			socket, len(socket), err)
	}
	// The helper cannot bind a port inside a namespace that does not exist
	// yet, so it reserves one on its own loopback and releases it, and hands
	// the number to the relay. Two executions can still be handed the same
	// number, and a port can be taken between the probe and the relay; the
	// relay then fails to listen, exits before stage 2 reports, and the
	// execution is refused rather than run with a proxy nobody reaches.
	port, err := reserveLoopbackPort()
	if err != nil {
		_ = ln.Close()
		_ = os.RemoveAll(dir)
		return nil, fmt.Errorf("jail: network mode proxy: choose relay port: %w", err)
	}
	s := &EgressSidecar{
		proxy: NewEgressProxyWithToken(rules, egressDecisionLog, token),
		port:  port,
		dir:   dir,
	}
	s.close = func() {
		_ = ln.Close()
		_ = os.RemoveAll(dir)
		// The tunnels already carried through the socket outlive the
		// listener, so the proxy is closed after it.
		_ = s.proxy.Close()
	}
	go func() {
		_ = s.proxy.Serve(ln)
	}()
	return s, nil
}

// reserveLoopbackPort asks the kernel for a loopback port, notes its number,
// and releases it. The number is free a moment later, which is the best any
// process outside the target namespace can do.
func reserveLoopbackPort() (string, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", err
	}
	_, port, err := net.SplitHostPort(ln.Addr().String())
	_ = ln.Close()
	return port, err
}

// SocketMount is the plan entry that carries the sidecar's socket
// directory into the jail, read-only. It is a helper mount rather than a
// policy mount: the broker never sent it, so the mount audit does not
// count it. Nothing here can be skipped: the directory was created a moment
// ago by this helper and is removed only when the sidecar closes.
func (s *EgressSidecar) SocketMount() MountOp {
	return MountOp{
		Class: ClassHelperMount,
		Path:  EgressMountPath,
		Argv:  []string{"--ro-bind", s.dir, EgressMountPath},
	}
}

// jailSocketPath is where the relay inside the jail finds the proxy's
// socket: the bound directory's mount point plus the socket's name.
func (s *EgressSidecar) jailSocketPath() string {
	return EgressMountPath + "/" + egressSocketName
}

// RelayArgs are the flags the supervising helper adds to stage 2's command
// line so stage 2 starts the relay. The values are the helper's own: a port
// it chose and a path it created.
func (s *EgressSidecar) RelayArgs() []string {
	return []string{
		EgressRelayFlag,
		EgressRelayListen, "127.0.0.1:" + s.port,
		EgressRelayConnect, s.jailSocketPath(),
	}
}

// listenerAddr is how the sidecar's own listener is reached: the AF_UNIX
// socket in its private directory, which the jail sees through the socket
// mount. Addr is the address the jailed payload is given instead, the
// relay's.
func (s *EgressSidecar) listenerAddr() (network, address string) {
	return "unix", s.dir + "/" + egressSocketName
}

// startRelay forks the relay as a child of stage 2 and returns once it is
// listening. It is called after the seccomp filter and Landlock are applied,
// so the child inherits both; the filter admits exactly AF_UNIX and AF_INET
// stream, the two the relay uses.
//
// The relay shares nothing with the payload but its lifetime. Its standard
// streams are the null device: it has nothing to say, and a relay that could
// write to the payload's stdout could corrupt the output the helper is
// metering. It reports failure by exiting before it listens, which the dial
// below turns into a refusal.
func startRelay(selfExe, listenAddr, socketPath string) error {
	devNull, err := os.OpenFile(os.DevNull, os.O_RDWR, 0)
	if err != nil {
		return fmt.Errorf("stage2: egress relay: open %s: %w", os.DevNull, err)
	}
	defer devNull.Close()
	cmd := exec.Command(selfExe, EgressRelayFlag,
		EgressRelayListen, listenAddr,
		EgressRelayConnect, socketPath)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = devNull, devNull, devNull
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("stage2: start egress relay: %w", err)
	}
	if err := relayReady(listenAddr); err != nil {
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		return err
	}

	// Release the child so nobody waits on it: it dies with the jail's
	// namespaces, and stage 2 is about to execve the payload.
	_ = cmd.Process.Release()
	return nil
}

// relayReady dials the relay until it accepts or the timeout passes. A
// successful connection is the proof that the tunnel's jail-side end
// exists, and nothing else is: the relay writes nothing on success.
func relayReady(listenAddr string) error {
	deadline := time.Now().Add(egressRelayReadyTimeout)
	var last error
	for time.Now().Before(deadline) {
		c, err := net.DialTimeout("tcp", listenAddr, time.Second)
		if err == nil {
			_ = c.Close()
			return nil
		}
		last = err
		time.Sleep(20 * time.Millisecond)
	}
	return fmt.Errorf("stage2: egress relay did not listen on %s: %v", listenAddr, last)
}

// egressRelayReadyTimeout bounds how long stage 2 waits for the relay to
// listen before it refuses to exec the payload.
const egressRelayReadyTimeout = 5 * time.Second
