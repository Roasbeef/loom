// The per-execution sidecar for network mode "proxy" (protocol-change/137).
//
// One sidecar serves one execution: a proxy compiled from the policy's
// host lists and a listener only that execution can reach. It is created
// before the jail is built and closed when the execution settles, so a
// listener never outlives the execution it was made for.
//
// The two platforms reach it differently, and each file says why. Linux
// has a network namespace, so the listener lives outside it and stage 2
// carries it in (egress_sidecar_linux.go). macOS has no namespace, so the
// listener is on the host's loopback at a port chosen per execution and the
// Seatbelt profile is what keeps a jailed process from every other port
// (egress_sidecar_darwin.go).

package jail

import (
	"fmt"
	"os"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// EgressProxyEnv names the environment variables the helper adds to every
// proxy-mode execution. They are added unconditionally of `env_allow`,
// because the policy's proxy mode is meaningless unless the payload's HTTP
// clients can find the proxy; the broker still decides every other name.
// The lowercase spellings are what curl and some toolchains read.
var EgressProxyEnv = []string{
	"HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
	"http_proxy", "https_proxy", "no_proxy",
}

// EgressSidecar is one execution's proxy and the address the jail reaches
// it at.
type EgressSidecar struct {
	// proxy decides and serves each CONNECT.
	proxy *EgressProxy
	// port is the decimal port the jailed payload connects to. On both
	// platforms that is a loopback port: the helper's own listener on
	// macOS, the relay's listener inside the jail on Linux.
	port string
	// token is this execution's proxy credential. The listener is on a
	// loopback address any local process can reach, so the token is what
	// makes the payload the only client: it travels in the injected
	// HTTP_PROXY URL, which only the payload's environment holds.
	token string
	// EgressProxyUsername is the username the injected proxy URL carries before
	// the token. It names nothing and authenticates nothing: the password is
	// the token. It exists because `user:pass@host` is the one proxy-URL form
	// every HTTP client reads the same way, and the passwordless form is not
	// (curl sends it as the username, some clients drop it).
	EgressProxyUsername string
	// dir is the private directory the helper created for this sidecar,
	// when it created one; removed when the sidecar closes.
	dir string

	// close stops the listener and releases everything the execution
	// reserved. Nil on a sidecar that never started one.
	close func()
}

// EgressProxyUsername is the username of the proxy URL the helper injects, in
// front of the per-execution token. See EgressSidecar.Env.
const EgressProxyUsername = "loom"

// EgressMountPath is where, on Linux, the sidecar's socket directory is
// bound inside the jail. It is outside every system directory and every
// policy path the base view names, so binding it shadows nothing.
const EgressMountPath = "/loom-egress-proxy"

// EgressAppliedPrefix opens the proxy layer's applied entry, so a reader
// can recognise the layer without matching a port that varies per execution.
const EgressAppliedPrefix = "network-proxy:"

// EgressModeUnixRelay and EgressModeLoopbackListener name how each platform
// carries the proxy into the jail.
const (
	EgressModeUnixRelay        = "unix-relay"
	EgressModeLoopbackListener = "loopback-listener"
)

// newEgressSidecar compiles the policy's host lists, mints this execution's
// credential, and starts the platform's listener. An invalid host glob, a
// `proxy` address the helper does not serve, or a listener the platform
// cannot start refuse the execution here, naming the cause; none is narrowed.
func newEgressSidecar(pol policy.Policy) (*EgressSidecar, error) {
	if pol.Network.Proxy != "" {
		return nil, fmt.Errorf("jail: network mode proxy: the helper owns the "+
			"proxy address and chose one for this execution; the policy names "+
			"%q, which is not an address it serves; send an empty proxy",
			pol.Network.Proxy)
	}
	rules, err := CompileEgress(pol.Network)
	if err != nil {
		return nil, err
	}
	token, err := newEgressToken()
	if err != nil {
		return nil, err
	}
	s, err := startEgressListener(rules, token)
	if err != nil {
		return nil, err
	}
	s.token = token
	return s, nil
}

// Env returns the proxy variables for the jailed environment, pointing at
// this execution's proxy. NO_PROXY is empty on purpose: a host the payload
// is told to reach directly would have no route, and an empty list means
// every request goes through the proxy.
//
// The URL is `http://loom:<token>@127.0.0.1:<port>`. The token is the
// password and the username is the constant EgressProxyUsername, because
// `user:pass@host` is the form every HTTP client (curl, Go's
// http.Transport, Python's requests, git) reads the same way and turns into
// `Proxy-Authorization: Basic base64("user:pass")` on each CONNECT. A
// passwordless `http://<token>@host` is not: clients disagree about whether
// the token is the username or is dropped, so the helper never emits it. An
// empty token yields the bare URL, which the proxy only accepts from its own
// unauthenticated test form.
func (s *EgressSidecar) Env() []string {
	url := "http://" + EgressProxyUsername + ":" + s.token + "@127.0.0.1:" + s.port
	if s.token == "" {
		url = "http://127.0.0.1:" + s.port
	}
	return []string{
		"HTTP_PROXY=" + url,
		"HTTPS_PROXY=" + url,
		"NO_PROXY=",
		"http_proxy=" + url,
		"https_proxy=" + url,
		"no_proxy=",
	}
}

// Addr is the host:port the jailed payload connects to.
func (s *EgressSidecar) Addr() string { return "127.0.0.1:" + s.port }

// Close stops the listener and every tunnel the proxy is still serving, so
// nothing opened for this execution outlives it. Safe to call more than once
// and on a sidecar that started none.
func (s *EgressSidecar) Close() {
	if s == nil || s.close == nil {
		return
	}
	s.close()
	s.close = nil
}

// egressDecisionLog writes one decision line to the helper's stderr. It
// carries the destination and the verdict only; see EgressDecision. The
// line is written with one Write so two decisions never interleave.
func egressDecisionLog(line string) {
	_, _ = os.Stderr.WriteString(line + "\n")
}

// egressAppliedEntry is the applied entry stage 2 reports for proxy mode
// once the proxy is reachable from inside the jail. mode says how:
// EgressModeUnixRelay on Linux, EgressModeLoopbackListener on macOS.
func egressAppliedEntry(port, mode string) string {
	return EgressAppliedPrefix + "port=" + port + ",mode=" + mode
}

// egressRefusal says why proxy mode cannot run on this host, or returns an
// empty string when it can. It mirrors the loopback refusals: the mode is
// refused by name on any path that would run it with a direct socket the
// host network could reach, and it is never narrowed to a weaker jail.
func egressRefusal(feat Features) string {
	switch {
	case feat.Platform.GOOS == "linux" && feat.BwrapPath == "":
		return "jail: network mode proxy needs bwrap's fresh network " +
			"namespace to keep the jail's loopback off the host's, and it " +
			"is not available here; refusing to run it in degraded mode"
	case feat.Platform.GOOS == "linux" && !feat.Seccomp:
		return "jail: network mode proxy needs seccomp filtering to admit " +
			"only the loopback sockets the proxy relay uses, and it is not " +
			"available here; refusing to run it without the socket filter"
	case feat.Platform.GOOS == "linux" && feat.BwrapPath != "" &&
		!feat.LoopbackReady:
		return "jail: network mode proxy requires bwrap with its own user " +
			"namespace, no nested user namespaces and no capabilities, and " +
			"that is not available here (" + feat.LoopbackReason + "); refusing " +
			"to run it with less"
	case feat.Platform.GOOS == "darwin" && feat.SeatbeltPath != SeatbeltExecutable:
		return "jail: network mode proxy needs macOS Seatbelt to confine " +
			"the jail to the helper's proxy port, and it is unavailable at " +
			SeatbeltExecutable + "; refusing to run it without that profile"
	case feat.Platform.GOOS == "linux", feat.Platform.GOOS == "darwin":
		return ""
	default:
		return "jail: network mode proxy needs the Linux bubblewrap jail " +
			"or macOS Seatbelt; refusing to run it on this platform"
	}
}

// EgressAppliedFlag is the stage-2 argument carrying the port of the
// helper's proxy listener, on a platform where stage 2 has no relay to start
// and restates the helper's applied entry from inside the jail instead.
const EgressAppliedFlag = "--egress-port"

// egressAppliedArgs are the stage-2 flags for a platform where stage 2 starts
// no relay and restates the helper's listener from inside the profile: the
// proxy's port, or nothing without a sidecar. They are set before stage 2's
// argv is built; an argv built from an earlier snapshot carries no port, and
// that stage 2 reports no proxy layer (see Start).
func egressAppliedArgs(s *EgressSidecar) []string {
	if s == nil {
		return nil
	}
	return []string{EgressAppliedFlag, s.port}
}

// egressProxyPort is the port of the sidecar's listener. It is empty without
// a sidecar.
func egressProxyPort(s *EgressSidecar) string {
	if s == nil {
		return ""
	}
	return s.port
}
