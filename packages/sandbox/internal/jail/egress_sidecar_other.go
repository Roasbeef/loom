//go:build !linux && !darwin

// The egress sidecar's platform functions where neither supported jail
// exists. Platform detection refuses proxy mode before any listener is
// started, so these exist only to let the package compile; each is an
// explicit refusal or grants nothing, never a silent no-op that would
// report a proxy nothing serves. seatbelt.go also renders on such a
// platform, and its proxy section says there that nothing was granted.

package jail

import "fmt"

// startEgressListener refuses where no supported jail can run the mode.
// It is never reached: Start refuses proxy mode first, naming the platform.
func startEgressListener(rules EgressRules, token string) (*EgressSidecar, error) {
	return nil, fmt.Errorf("jail: network mode proxy needs the Linux bubblewrap " +
		"jail or macOS Seatbelt; refusing to run it on this platform")
}

// SocketMount is none: no jail on this platform can carry a socket into
// itself, and no proxy is ever started to carry.
func (s *EgressSidecar) SocketMount() MountOp { return MountOp{} }

// RelayArgs is empty: there is no jail here to start a relay in.
func (s *EgressSidecar) RelayArgs() []string { return nil }

// listenerAddr names no listener: none is ever started here.
func (s *EgressSidecar) listenerAddr() (network, address string) {
	return "tcp", ""
}

// startRelay is never called on a platform with no network namespace: the supervising helper hands
// stage 2 no relay config there. The error is a refusal rather than a silent
// no-op, so a caller that reached it would stop the execution instead of
// reporting a proxy the jail cannot reach.
func startRelay(selfExe, listenAddr, socketPath string) error {
	return fmt.Errorf("stage2: egress relay cannot run on this platform")
}
