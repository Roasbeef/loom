//go:build darwin

// The macOS half of the egress proxy sidecar (protocol-change/137).
//
// macOS has no network namespace, so a jailed process shares the host's
// loopback and nothing but the Seatbelt profile stands between it and a
// listener there. The profile is therefore what carries the proxy into the
// jail: the helper listens on 127.0.0.1 at a port it chooses per execution,
// the generated profile allows an outbound connection to that one port, and
// every other address stays denied by the deny-default at the top of the
// base profile. Direct sockets stay refused, which is why `seatbelt-net` is
// still reported for proxy mode.
//
// The port is not model input and is not interpolated into SBPL from anything
// a model wrote: the helper formats a number the kernel assigned. SBPL has no
// escaping, so a path would travel as a parameter, but a decimal port is a
// decimal port.

package jail

import (
	"fmt"
	"net"
)

// startEgressListener starts the proxy on a fresh loopback TCP listener and
// returns the sidecar. The port is the one the kernel picked, and it is
// released when the sidecar closes, which the helper does as the execution
// settles.
func startEgressListener(rules EgressRules, token string) (*EgressSidecar, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, fmt.Errorf("jail: network mode proxy: listen on the "+
			"loopback: %w", err)
	}
	_, port, err := net.SplitHostPort(ln.Addr().String())
	if err != nil {
		_ = ln.Close()
		return nil, fmt.Errorf("jail: network mode proxy: read the listener's "+
			"port: %w", err)
	}
	s := &EgressSidecar{
		proxy: NewEgressProxyWithToken(rules, egressDecisionLog, token),
		port:  port,
	}
	s.close = func() {
		_ = ln.Close()
		// The listener closing ends Serve; the tunnels already accepted
		// would outlive it, so the proxy is closed too.
		_ = s.proxy.Close()
	}
	go func() {
		_ = s.proxy.Serve(ln)
	}()
	return s, nil
}

// seatbeltProxyNetworkProfile is the network section of the profile for
// proxy mode. It admits an outbound connection to the helper's proxy port
// on the loopback and nothing else: no bind, no inbound, no other
// destination. The mach-lookup set is the one full network access carries,
// because the system frameworks a client needs to resolve a name and open a
// TLS session ask for those services even when every packet goes to the
// proxy.
//
// The bind rule is deliberately absent. A proxy-mode jail is a client only:
// connect(2) on macOS does not need a bind allowance, the kernel picks the
// local port, and a rule allowing a bind on the loopback would let a jailed
// process hold a port other local processes could reach. An earlier revision
// granted `(allow network-bind (local ip "localhost:*"))`; it was removed
// and nothing else was widened. That removal is unverified until `make
// selftest` runs on an unjailed macOS host, because the profile has so far
// only ever been rendered here, never applied.
//
// The address is spelled `localhost`, not `127.0.0.1`. Measured on macOS 15:
// SBPL rejects `(remote ip "127.0.0.1:P")` with `host must be * or localhost
// in network address`, and accepts the literal `localhost:P`.
//
// port is a plain integer the kernel assigned, never model input, so
// formatting it into the rule is safe.
func seatbeltProxyNetworkProfile(port string) string {
	return "\n; Network mode proxy: the helper's own CONNECT proxy on the" +
		" loopback is the only destination.\n" +
		"(allow network-outbound (remote ip \"localhost:" + port + "\"))\n" +
		"(allow mach-lookup\n" +
		"  (global-name \"com.apple.SecurityServer\")\n" +
		"  (global-name \"com.apple.SystemConfiguration.DNSConfiguration\")\n" +
		"  (global-name \"com.apple.SystemConfiguration.configd\")\n" +
		"  (global-name \"com.apple.networkd\")\n" +
		"  (global-name \"com.apple.ocspd\")\n" +
		"  (global-name \"com.apple.trustd.agent\"))"
}

// SocketMount is none: macOS reaches the proxy on the loopback and
// mounts nothing to do it.
func (s *EgressSidecar) SocketMount() MountOp { return MountOp{} }

// RelayArgs is empty: stage 2 on macOS starts no relay, because there is no
// network namespace for one to cross.
func (s *EgressSidecar) RelayArgs() []string { return nil }

// listenerAddr is how the sidecar's own listener is reached: the loopback
// TCP listener, the same address the jailed payload is given.
func (s *EgressSidecar) listenerAddr() (network, address string) {
	return "tcp", s.Addr()
}

// startRelay is never called on macOS: the supervising helper hands
// stage 2 no relay config there. The error is a refusal rather than a silent
// no-op, so a caller that reached it would stop the execution instead of
// reporting a proxy the jail cannot reach.
func startRelay(selfExe, listenAddr, socketPath string) error {
	return fmt.Errorf("stage2: egress relay cannot run on this platform")
}
