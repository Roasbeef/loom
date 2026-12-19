package jail

import (
	"net"
	"net/url"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// The proxy profile admits an outbound connection to the helper's proxy
// port on the loopback and nothing else: the full-network grants are absent,
// and no outbound rule names a port or a host the helper did not choose.
func TestSeatbeltProxyProfileAdmitsOnlyTheProxyPort(t *testing.T) {
	// The profile is macOS text: rendered off macOS it is the stub that
	// grants nothing, so what it carries can only be asserted here.
	if runtime.GOOS != "darwin" {
		t.Skip("the proxy Seatbelt profile is macOS text")
	}
	pol := policy.Policy{
		WritableRoots: []string{"/work"},
		Network:       policy.Network{Mode: policy.NetworkProxy, Allow: []string{"example.com"}},
		Scratch:       "tmpfs",
	}
	plan := seatbeltPlanWithProxy(pol, "", "", "43123")
	profile := plan.Profile

	for _, full := range []string{
		seatbeltFullNetworkProfile,
		"(allow network-inbound)",
		"(allow network-bind)\n",
		// An IP bind on the loopback is a bind by another spelling; see
		// TestSeatbeltProxyProfileGrantsNoBind.
		"network-bind (local ip",
	} {
		if strings.Contains(profile, full) {
			t.Fatalf("proxy profile carries a full-network grant: %q\n%s", full, profile)
		}
	}
	want := `(allow network-outbound (remote ip "localhost:43123"))`
	if !strings.Contains(profile, want) {
		t.Fatalf("proxy profile lacks the one outbound rule %q:\n%s", want, profile)
	}
	outbound := 0
	for _, line := range strings.Split(profile, "\n") {
		if strings.Contains(line, "network-outbound") && strings.Contains(line, "remote ip") {
			outbound++
		}
		if strings.Contains(line, "127.0.0.1") {
			t.Fatalf("proxy profile names 127.0.0.1, which SBPL rejects: %q", line)
		}
	}
	if outbound != 1 {
		t.Fatalf("proxy profile has %d IP outbound rules, want exactly 1:\n%s", outbound, profile)
	}
	// The unix-socket allows of the base profile stay: filesystem-confined
	// local sockets are not egress.
	if !strings.Contains(profile, "(allow system-socket (socket-domain AF_UNIX))") {
		t.Fatalf("proxy profile dropped the base profile's unix sockets:\n%s", profile)
	}
	for _, service := range []string{
		"com.apple.SecurityServer", "com.apple.SystemConfiguration.configd",
		"com.apple.ocspd", "com.apple.trustd.agent",
	} {
		if !strings.Contains(profile, service) {
			t.Errorf("proxy profile lacks the mach-lookup %s", service)
		}
	}
}

// A proxy policy with no port renders a profile that reaches no proxy at
// all: narrower than asked, never a fallback to wider network.
func TestSeatbeltProxyProfileWithoutAPortGrantsNoIPSocket(t *testing.T) {
	// The profile is macOS text: rendered off macOS it is the stub that
	// grants nothing, so what it carries can only be asserted here.
	if runtime.GOOS != "darwin" {
		t.Skip("the proxy Seatbelt profile is macOS text")
	}
	pol := policy.Policy{
		WritableRoots: []string{"/work"},
		Network:       policy.Network{Mode: policy.NetworkProxy, Allow: []string{"example.com"}},
		Scratch:       "tmpfs",
	}
	profile := SeatbeltPlanFor(pol, "", "").Profile
	if strings.Contains(profile, "remote ip") {
		t.Fatalf("a proxy profile with no port still grants an IP destination:\n%s", profile)
	}
}

// Proxy mode blocks direct network, so the Seatbelt plan still reports the
// network layer as applied; the proxy port does not change that.
func TestSeatbeltEnforcementStillReportsTheNetworkLayerForProxy(t *testing.T) {
	// The profile is macOS text: rendered off macOS it is the stub that
	// grants nothing, so what it carries can only be asserted here.
	if runtime.GOOS != "darwin" {
		t.Skip("the proxy Seatbelt profile is macOS text")
	}
	pol := policy.Policy{
		WritableRoots: []string{"/work"},
		Network:       policy.Network{Mode: policy.NetworkProxy, Allow: []string{"example.com"}},
		Scratch:       "tmpfs",
	}
	entries := strings.Join(seatbeltPlanWithProxy(pol, "", "", "43123").
		Enforcement(pol.Network.Mode), "|")
	if !strings.Contains(entries, "seatbelt-net") {
		t.Fatalf("proxy mode enforcement lacks seatbelt-net: %s", entries)
	}
}

// The proxy entry is claimed only when stage 2 reported it, on the same
// terms as bwrap and the mount audit: a stage 2 that died says nothing
// about the proxy, and its silence is a skip rather than an applied layer.
func TestEnforcementClaimsTheProxyOnlyWhenStage2Reported(t *testing.T) {
	feat := Features{Platform: PlatformFor("linux"), BwrapPath: "/usr/bin/bwrap"}
	dead := enforcementEntries(feat, cgroupOutcome{}, MountReport{}, nil, stage2Report{})
	joined := strings.Join(dead, "|")
	if strings.Contains(joined, EgressAppliedPrefix) {
		t.Fatalf("a dead stage 2 produced a proxy entry: %v", dead)
	}
	if !strings.Contains(joined, "skip:"+Stage2SkipPrefix) {
		t.Fatalf("a dead stage 2 produced no stage-2 skip: %v", dead)
	}

	live := stage2Report{received: true, rep: Report{
		Applied: []string{"seccomp-net", egressAppliedEntry("40000", EgressModeUnixRelay)},
	}}
	got := strings.Join(enforcementEntries(feat, cgroupOutcome{}, MountReport{}, nil, live), "|")
	if !strings.Contains(got, "network-proxy:port=40000,mode=unix-relay") {
		t.Fatalf("a reporting stage 2's proxy entry is missing: %s", got)
	}
	for _, e := range strings.Split(got, "|") {
		if strings.HasPrefix(e, "skip:network-proxy") {
			t.Fatalf("proxy mode is still reported as skipped: %s", got)
		}
	}
}

// The applied entry's exact text, on each platform.
func TestEgressAppliedEntryText(t *testing.T) {
	if got := egressAppliedEntry("40000", EgressModeUnixRelay); got !=
		"network-proxy:port=40000,mode=unix-relay" {
		t.Fatalf("linux entry = %q", got)
	}
	if got := egressAppliedEntry("43123", EgressModeLoopbackListener); got !=
		"network-proxy:port=43123,mode=loopback-listener" {
		t.Fatalf("darwin entry = %q", got)
	}
	if got := portOf("127.0.0.1:40000"); got != "40000" {
		t.Fatalf("portOf = %q", got)
	}
	if got := portOf("nonsense"); got != "nonsense" {
		t.Fatalf("portOf of a malformed address = %q, want the address itself", got)
	}
}

// Every refusal names proxy mode and the missing layer, and never lets the
// mode run on a weaker jail. A host with both layers refuses nothing.
func TestEgressRefusalNamesTheMissingLayer(t *testing.T) {
	cases := []struct {
		name string
		feat Features
		want string
	}{
		{"linux without bwrap", Features{Platform: PlatformFor("linux"), Seccomp: true},
			"network mode proxy needs bwrap's fresh network namespace"},
		{"linux with bwrap but no seccomp", Features{
			Platform: PlatformFor("linux"), BwrapPath: "/usr/bin/bwrap"},
			"network mode proxy needs seccomp filtering"},
		{"darwin without seatbelt", Features{Platform: PlatformFor("darwin")},
			"network mode proxy needs macOS Seatbelt"},
		{"unsupported platform", Features{Platform: PlatformFor("windows")},
			"network mode proxy needs the Linux bubblewrap jail or macOS Seatbelt"},
		{"linux with bwrap and seccomp whose bwrap failed the loopback probe", Features{
			Platform: PlatformFor("linux"), BwrapPath: "/usr/bin/bwrap", Seccomp: true,
			LoopbackReason: "bwrap: --unshare-user refused"},
			"network mode proxy requires bwrap with its own user namespace"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := egressRefusal(tc.feat); !strings.Contains(got, tc.want) {
				t.Fatalf("refusal = %q, want it to say %q", got, tc.want)
			}
		})
	}
	ready := []Features{
		{Platform: PlatformFor("linux"), BwrapPath: "/usr/bin/bwrap", Seccomp: true,
			LoopbackReady: true},
		{Platform: PlatformFor("darwin"), SeatbeltPath: SeatbeltExecutable},
	}
	for _, feat := range ready {
		if got := egressRefusal(feat); got != "" {
			t.Fatalf("a host with every layer is refused: %q", got)
		}
	}
}

// The proxy variables point the payload at this execution's proxy, and
// NO_PROXY is empty so no host is routed around the allowlist. With a token
// the URL is `http://loom:<token>@host`: the token is the password and the
// username is the fixed EgressProxyUsername, the form every HTTP client turns
// into `Proxy-Authorization: Basic`.
func TestEgressSidecarEnvNamesTheProxy(t *testing.T) {
	s := &EgressSidecar{port: "40000"}
	want := []string{
		"HTTP_PROXY=http://127.0.0.1:40000",
		"HTTPS_PROXY=http://127.0.0.1:40000",
		"NO_PROXY=",
		"http_proxy=http://127.0.0.1:40000",
		"https_proxy=http://127.0.0.1:40000",
		"no_proxy=",
	}
	got := s.Env()
	if len(got) != len(want) {
		t.Fatalf("env = %q, want %d entries", got, len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("env[%d] = %q, want %q (all %q)", i, got[i], want[i], got)
		}
	}

	// A sidecar with a token puts it in the URL; the empty-token form above
	// stays as it was so a test that drives the tunnel guts is not forced to
	// invent one.
	tokened := &EgressSidecar{port: "40000", token: "abc123"}
	tokenedURL := "http://loom:abc123@127.0.0.1:40000"
	if got := tokened.Env()[0]; got != "HTTP_PROXY="+tokenedURL {
		t.Fatalf("tokened HTTP_PROXY = %q, tokenedURL the username loom and the token as the password", got)
	}
	if got := tokened.Env()[3]; got != "http_proxy="+tokenedURL {
		t.Fatalf("tokened http_proxy = %q", got)
	}
	if got := tokened.Env()[1]; got != "HTTPS_PROXY="+tokenedURL {
		t.Fatalf("tokened HTTPS_PROXY = %q", got)
	}

	// The URL parses as a client reads it: the username is loom and the
	// password is the token, which is the pair the proxy authenticates.
	u, err := url.Parse(strings.TrimPrefix(tokened.Env()[1], "HTTPS_PROXY="))
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	pass, _ := u.User.Password()
	if u.User.Username() != EgressProxyUsername || pass != "abc123" {
		t.Fatalf("URL reads as user %q pass %q, tokenedURL loom and the token", u.User.Username(), pass)
	}
}

// An operator-named proxy address is refused: the helper owns the address,
// and does not dial a proxy nobody vouched for.
func TestEgressSidecarRefusesAnOperatorNamedProxy(t *testing.T) {
	_, err := newEgressSidecar(policy.Policy{Network: policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"example.com"}, Proxy: "127.0.0.1:3128",
	}})
	if err == nil || !strings.Contains(err.Error(), "127.0.0.1:3128") ||
		!strings.Contains(err.Error(), "helper owns the proxy address") {
		t.Fatalf("refusal = %v, want it to name the address and the rule", err)
	}

	// An invalid list is refused before a listener is started, naming it.
	_, err = newEgressSidecar(policy.Policy{Network: policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"*.com"},
	}})
	if err == nil || !strings.Contains(err.Error(), `"*.com"`) {
		t.Fatalf("invalid allowlist refusal = %v", err)
	}
}

// Close is safe on a sidecar with no listener and safe to call twice, so
// the early-return paths in Start can rely on one deferred call.
func TestEgressSidecarCloseIsIdempotent(t *testing.T) {
	var s *EgressSidecar
	s.Close()
	empty := &EgressSidecar{}
	empty.Close()
	empty.Close()
}

// The sidecar's listener answers while it is open and does not after
// Close. Start relies on this for every refusal between starting the
// listener and handing it to the Exec: one deferred Close must actually
// release the port, so no refused execution leaves a listener behind.
func TestEgressSidecarCloseReleasesTheListener(t *testing.T) {
	rules, err := CompileEgress(policy.Network{Mode: policy.NetworkProxy, Allow: []string{"localhost"}})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	s, err := startEgressListener(rules, "tokentest")
	if err != nil {
		t.Skipf("no loopback listener in this environment: %v", err)
	}
	// The listener is reached the way the platform's relay or profile
	// reaches it; see listenerAddr.
	network, address := s.listenerAddr()
	dial := func() error {
		c, err := net.DialTimeout(network, address, 2*time.Second)
		if err == nil {
			// The proxy reads a request head and gets EOF, then closes.
			c.Close()
		}
		return err
	}
	if err := dial(); err != nil {
		s.Close()
		t.Fatalf("the sidecar's listener does not answer at %s: %v", address, err)
	}
	s.Close()
	if err := dial(); err == nil {
		t.Fatalf("the sidecar's listener still answers at %s after Close", address)
	}
}

// The proxy profile carries no bind rule. A proxy-mode jail is a client
// only: connect(2) on macOS needs no bind allowance, and a rule allowing a
// bind on the loopback would let a jailed process hold a port other local
// processes could reach. The one outbound rule to the proxy port stays, which
// is the whole route the profile grants.
func TestSeatbeltProxyProfileGrantsNoBind(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the proxy Seatbelt profile is macOS text")
	}
	profile := seatbeltProxyNetworkProfile("43123")
	if strings.Contains(profile, "network-bind (local ip") {
		t.Fatalf("the proxy profile grants an IP bind:\n%s", profile)
	}
	if strings.Contains(profile, "(allow network-bind)") ||
		strings.Contains(profile, "(allow network-inbound") {
		t.Fatalf("the proxy profile grants a bind or inbound:\n%s", profile)
	}
	if want := `(allow network-outbound (remote ip "localhost:43123"))`; !strings.Contains(profile, want) {
		t.Fatalf("the proxy profile lacks its one outbound rule %q:\n%s", want, profile)
	}
}

// The proxy flags reach stage 2's command line. A sidecar's port is emitted as
// the one flag stage 2 reads it back from, and nothing is emitted without a
// sidecar: an execution that is not in proxy mode must not carry a proxy
// port, and one that is must not lose it to a stale snapshot (the bug this
// pins: the darwin argv was once built before the flag was set).
func TestEgressAppliedArgsCarryThePortToStage2(t *testing.T) {
	s := &EgressSidecar{port: "43123"}
	if got := egressAppliedArgs(s); len(got) != 2 || got[0] != EgressAppliedFlag || got[1] != "43123" {
		t.Fatalf("egressAppliedArgs = %q, want %s 43123", got, EgressAppliedFlag)
	}
	if got := egressAppliedArgs(nil); got != nil {
		t.Fatalf("egressAppliedArgs(nil) = %q, want nothing", got)
	}
}
