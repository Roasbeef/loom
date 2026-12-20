package jail

import (
	"strings"
	"testing"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// The matcher must agree with packages/vmm/ghproxy's hostSet: exact
// names, a wildcard that covers subdomains and never the bare domain,
// the lone `*` for any host, and the case and trailing-dot folding DNS
// applies.
func TestHostGlobMatches(t *testing.T) {
	exact := HostGlob{Exact: "example.com"}
	wild := HostGlob{Suffix: ".example.com"}
	any := HostGlob{Any: true}
	cases := []struct {
		name string
		g    HostGlob
		host string
		want bool
	}{
		{"exact matches", exact, "example.com", true},
		{"exact is case-insensitive", exact, "Example.COM", true},
		{"exact drops one trailing dot", exact, "example.com.", true},
		{"exact does not match a subdomain", exact, "api.example.com", false},
		{"exact does not match a suffix host", exact, "notexample.com", false},
		{"wildcard matches a subdomain", wild, "api.example.com", true},
		{"wildcard matches a deep subdomain", wild, "a.b.example.com", true},
		{"wildcard does not match the bare domain", wild, "example.com", false},
		{"wildcard does not match a suffix host", wild, "api.notexample.com", false},
		{"wildcard does not match the bare domain with a dot", wild, "example.com.", false},
		{"star matches anything", any, "example.com", true},
		{"star matches a bare word", any, "localhost", true},
		{"star matches empty", any, "", true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := tc.g.Matches(tc.host); got != tc.want {
				t.Fatalf("Matches(%q) = %v, want %v", tc.host, got, tc.want)
			}
		})
	}
}

// Deny wins over allow, and an empty allowlist admits nothing. The
// second rule is what keeps a malformed or absent list from meaning "any
// host".
func TestEgressRulesAdmits(t *testing.T) {
	rules, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"*.example.com", "ok.test"},
		Deny: []string{"bad.example.com"},
	})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	cases := []struct {
		host string
		want bool
	}{
		{"api.example.com", true},
		{"ok.test", true},
		{"bad.example.com", false},
		{"BAD.Example.COM.", false},
		{"example.com", false},
		{"other.test", false},
	}
	for _, tc := range cases {
		if got := rules.Admits(tc.host); got != tc.want {
			t.Errorf("Admits(%q) = %v, want %v", tc.host, got, tc.want)
		}
	}

	empty, err := CompileEgress(policy.Network{Mode: policy.NetworkProxy})
	if err != nil {
		t.Fatalf("CompileEgress empty: %v", err)
	}
	for _, host := range []string{"example.com", "localhost", ""} {
		if empty.Admits(host) {
			t.Errorf("an empty allowlist admitted %q", host)
		}
	}
}

// Normalising is idempotent and total: every trailing dot goes, so a name
// with several normalises to the same host as one, and a name of dots only
// becomes the empty host every caller refuses.
func TestNormalizeHostIsIdempotent(t *testing.T) {
	for _, host := range []string{"example.com.", "example.com..", "example.com..."} {
		if got := NormalizeHost(host); got != "example.com" {
			t.Errorf("NormalizeHost(%q) = %q, want example.com", host, got)
		}
	}
	for _, host := range []string{"", ".", "..", "..."} {
		if got := NormalizeHost(host); got != "" {
			t.Errorf("NormalizeHost(%q) = %q, want the empty host", host, got)
		}
	}
	if got := NormalizeHost(NormalizeHost("EXAMPLE.com..")); got != "example.com" {
		t.Errorf("normalising twice changed the host: %q", got)
	}
}

// Every invalid entry is refused and named, never dropped: a dropped
// entry is an allowlist nobody can read.
func TestParseHostGlobsRejectsInvalidEntries(t *testing.T) {
	// "*" is the one valid wildcard and is not in this list.
	invalid := []string{
		"", ".", "*.tld", "*.com", "*.*", "*com", "a*",
		"*.example.com/path", "example.com:443", "user@example.com",
		"exa mple.com", "exa\tmple.com", "example.com/x", "*a.example.com",
	}
	for _, g := range invalid {
		if _, err := ParseHostGlobs([]string{g}); err == nil {
			t.Errorf("accepted invalid glob %q", g)
		} else if !strings.Contains(err.Error(), "host glob") {
			t.Errorf("error for %q does not name it: %v", g, err)
		}
	}
	if _, err := ParseHostGlobs([]string{"*"}); err != nil {
		t.Fatalf("the lone star is valid: %v", err)
	}
	if _, err := ParseHostGlobs([]string{"good.example.com", "*.bad", "other.test"}); err == nil {
		t.Fatal("a list with one bad entry was accepted")
	}
}

// CompileEgress names which list carried the bad entry, so a reader can
// fix the right one.
func TestCompileEgressNamesTheList(t *testing.T) {
	_, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"a.example"}, Deny: []string{"*.tld"},
	})
	if err == nil || !strings.Contains(err.Error(), "network.deny") ||
		!strings.Contains(err.Error(), `"*.tld"`) {
		t.Fatalf("deny error = %v, want it to name the list and the entry", err)
	}
	_, err = CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"a:b"}, Deny: nil,
	})
	if err == nil || !strings.Contains(err.Error(), "network.allow") ||
		!strings.Contains(err.Error(), `"a:b"`) {
		t.Fatalf("allow error = %v, want it to name the list and the entry", err)
	}
}
