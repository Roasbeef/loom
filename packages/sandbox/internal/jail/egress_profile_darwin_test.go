//go:build darwin

// The proxy Seatbelt profile and its text assertions. They can only be
// checked on macOS: on any other platform the profile is the stub that
// grants nothing, so asserting what it carries would fail a runner with
// no Seatbelt backend. The build tag, rather than a per-test skip, keeps
// the Linux jail job's skip census clean: that census treats any skip in
// a Go jail test as a suite that did not run.
package jail

import (
	"strings"
	"testing"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// The proxy profile admits an outbound connection to the helper's proxy
// port on the loopback and nothing else: the full-network grants are absent,
// and no outbound rule names a port or a host the helper did not choose.
func TestSeatbeltProxyProfileAdmitsOnlyTheProxyPort(t *testing.T) {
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

// The proxy profile carries no bind rule. A proxy-mode jail is a client
// only: connect(2) on macOS needs no bind allowance, and a rule allowing a
// bind on the loopback would let a jailed process hold a port other local
// processes could reach. The one outbound rule to the proxy port stays, which
// is the whole route the profile grants.
func TestSeatbeltProxyProfileGrantsNoBind(t *testing.T) {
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
