// The jail-side half of the egress relay (protocol-change/137).
//
// On Linux the proxy listens outside the jail on an AF_UNIX socket the jail
// can see as a file, and the payload needs a TCP proxy on its own loopback
// because that is the address an HTTP client can be given. The relay is the
// process inside the jail that joins the two: it listens on the jail's
// 127.0.0.1, and for every connection it dials the AF_UNIX socket and copies
// bytes both ways.
//
// It is the same helper binary in another role, started by stage 2 as its
// child after the seccomp filter is installed, so the filter it runs under
// admits exactly the two socket families it uses. It holds no policy and
// makes no decision: every CONNECT is judged by the proxy outside the jail,
// which is the point of putting the decision where the payload cannot reach it.

package jail

import (
	"fmt"
	"net"
	"time"
)

// EgressRelayFlag is the stage-2 argument the supervising helper adds in
// proxy mode, carrying the two values the relay needs: the TCP address the
// relay listens on inside the jail and the AF_UNIX socket it carries each
// connection to. It travels on stage 2's command line, which the helper
// builds and the broker never influences:
//
//	--egress-relay --listen 127.0.0.1:<P> --connect /loom-egress-proxy/proxy.sock
//
// The same spellings name the relay's own command line, which stage 2
// builds for its child (see RunEgressRelay).
const (
	EgressRelayFlag    = "--egress-relay"
	EgressRelayListen  = "--listen"
	EgressRelayConnect = "--connect"
)

// RunEgressRelay runs the relay role and never returns on success. listen is
// the TCP address to listen on inside the jail and connect the AF_UNIX
// socket to carry each connection to. A listener that cannot be started
// exits 126 before anything else happens, which stage 2 reads as a refusal.
func RunEgressRelay(listen, connect string) error {
	ln, err := net.Listen("tcp", listen)
	if err != nil {
		return fmt.Errorf("egress relay: listen on %s: %w", listen, err)
	}
	for {
		conn, err := ln.Accept()
		if err != nil {
			return fmt.Errorf("egress relay: accept: %w", err)
		}
		go relayConn(conn, connect)
	}
}

// relayConn carries one inbound TCP connection to the proxy's socket and
// copies bytes in both directions until either side closes.
func relayConn(inbound net.Conn, connect string) {
	defer inbound.Close()
	dialer := net.Dialer{Timeout: egressRelayDialTimeout}
	upstream, err := dialer.Dial("unix", connect)
	if err != nil {
		return
	}
	defer upstream.Close()
	tunnel(inbound, upstream)
}

// egressRelayDialTimeout bounds the relay's dial to the proxy's socket. The
// socket is a local file and answers at once; a dial that does not is a
// proxy that has gone away.
const egressRelayDialTimeout = 5 * time.Second

// egressRelayArgs reads the relay role's command line, which stage 2 built
// from values the supervising helper chose: a TCP listen address and an
// AF_UNIX socket path. Unknown or repeated flags are an error, because a
// relay started with a value nobody chose would carry traffic somewhere
// nobody decided.
func egressRelayArgs(args []string) (listen, connect string, err error) {
	seen := map[string]bool{}
	for i := 0; i < len(args); i += 2 {
		if i+1 >= len(args) {
			return "", "", fmt.Errorf("egress relay: flag %q has no value", args[i])
		}
		if seen[args[i]] {
			return "", "", fmt.Errorf("egress relay: flag %q given twice", args[i])
		}
		seen[args[i]] = true
		switch args[i] {
		case EgressRelayListen:
			listen = args[i+1]
		case EgressRelayConnect:
			connect = args[i+1]
		default:
			return "", "", fmt.Errorf("egress relay: unknown flag %q", args[i])
		}
	}
	if listen == "" || connect == "" {
		return "", "", fmt.Errorf("egress relay: both %s and %s are required",
			EgressRelayListen, EgressRelayConnect)
	}
	return listen, connect, nil
}

// RunEgressRelayFlags parses and runs the relay role from its command line.
// It returns only when the relay stops; a malformed command line or a
// listener that cannot start is the error.
func RunEgressRelayFlags(args []string) error {
	listen, connect, err := egressRelayArgs(args)
	if err != nil {
		return err
	}
	return RunEgressRelay(listen, connect)
}
