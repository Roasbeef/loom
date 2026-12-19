package jail

import (
	"fmt"
	"strings"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// Host-glob matching for the egress proxy (protocol-change/137).
//
// The vocabulary is the one packages/vmm/ghproxy reads, so an operator
// writes the same entry for the microVM tier and for a jail and gets the
// same hosts: an exact hostname, a leading `*.` that matches one or more
// subdomain labels and never the bare domain it hangs from, and the
// single entry `*` for any host.
//
// A host is admitted when the allowlist matches it and the deny list does
// not. Deny wins, which is the only order that is safe to compose: a deny
// entry that an allow entry could override would be an allow entry with a
// longer spelling.

// HostGlob is one validated host glob, in the form the matcher compares.
type HostGlob struct {
	// Any is the `*` entry, which matches every host.
	Any bool
	// Exact is a bare hostname.
	Exact string
	// Suffix is `.domain` for a `*.domain` entry. A host matches when
	// it ends with the suffix and is longer than it, so `github.com`
	// does not match `.github.com`.
	Suffix string
}

// Matches reports whether host is covered by the glob. The host is
// normalised before it is compared, so a caller may pass it as written.
func (g HostGlob) Matches(host string) bool {
	host = NormalizeHost(host)
	switch {
	case g.Any:
		return true
	case g.Exact != "":
		return host == g.Exact
	default:
		return strings.HasSuffix(host, g.Suffix) && len(host) > len(g.Suffix)
	}
}

// NormalizeHost lowercases a hostname and drops its trailing dots, the
// spellings DNS treats as the same name. It is applied to globs and to CONNECT
// targets alike, so `Example.COM.` and `example.com` are one host.
//
// Every trailing dot goes, not one, so normalising is idempotent:
// `example.com..` normalises to the same host as `example.com.`, and a name
// that is only dots becomes empty, which every caller refuses.
func NormalizeHost(host string) string {
	return strings.ToLower(strings.TrimRight(host, "."))
}

// ParseHostGlobs validates and compiles a host-glob list. It is strict on
// purpose: an entry that is not a bare hostname, or that puts the wildcard
// over a whole top-level domain (`*.com`, `*.local`), is an error naming
// the entry. A silently dead entry is how an allowlist gets widened by
// someone who never suspected the entry, so the caller refuses the
// execution rather than dropping it.
//
// The result is empty for an empty list, which matches nothing: an empty
// allowlist admits no host. `deny` may be empty; it then refuses none.
func ParseHostGlobs(globs []string) ([]HostGlob, error) {
	out := make([]HostGlob, 0, len(globs))
	for _, raw := range globs {
		name := NormalizeHost(raw)
		bare := strings.TrimPrefix(name, "*.")

		var err error
		switch {
		case name == "*":
			out = append(out, HostGlob{Any: true})
			continue
		case bare == "":
			err = fmt.Errorf("empty host glob")
		case strings.ContainsAny(bare, "*/:@ \t"):
			err = fmt.Errorf("not a bare hostname")
		case bare != name && !strings.Contains(bare, "."):
			err = fmt.Errorf("covers a whole top-level domain")
		}
		if err != nil {
			return nil, fmt.Errorf("host glob %q: %w", raw, err)
		}

		if bare != name {
			out = append(out, HostGlob{Suffix: name[1:]})
		} else {
			out = append(out, HostGlob{Exact: name})
		}
	}
	return out, nil
}

// HostList is a compiled allow or deny list.
type HostList struct {
	globs []HostGlob
}

// NewHostList compiles globs; see ParseHostGlobs for what is refused.
func NewHostList(globs []string) (HostList, error) {
	parsed, err := ParseHostGlobs(globs)
	if err != nil {
		return HostList{}, err
	}
	return HostList{globs: parsed}, nil
}

// Matches reports whether any glob in the list covers host.
func (l HostList) Matches(host string) bool {
	for _, g := range l.globs {
		if g.Matches(host) {
			return true
		}
	}
	return false
}

// Len is the number of globs in the list, for the proxy's decision log.
func (l HostList) Len() int { return len(l.globs) }

// EgressRules is a proxy-mode network policy compiled for matching.
type EgressRules struct {
	Allow HostList
	Deny  HostList
}

// CompileEgress validates a proxy policy's allow and deny lists. An
// invalid entry in either refuses the execution; the error names the list
// and the entry, and never falls back to the other list.
func CompileEgress(n policy.Network) (EgressRules, error) {
	allow, err := NewHostList(n.Allow)
	if err != nil {
		return EgressRules{}, fmt.Errorf("jail: network.allow: %w", err)
	}
	deny, err := NewHostList(n.Deny)
	if err != nil {
		return EgressRules{}, fmt.Errorf("jail: network.deny: %w", err)
	}
	return EgressRules{Allow: allow, Deny: deny}, nil
}

// Admits reports whether the proxy may tunnel to host: the allowlist
// matches it and the deny list does not. An empty allowlist admits
// nothing.
func (r EgressRules) Admits(host string) bool {
	return r.Allow.Matches(host) && !r.Deny.Matches(host)
}
