// Package policy decodes and validates SandboxPolicyV1, the frozen
// policy shape from the implementation spec, Part 1.4.
//
// Decoding is deliberately strict and total: the policy crosses a trust
// boundary (the broker is trusted, but the bytes travel a wire and the
// jail we build from them is only as good as our reading of them), so an
// unknown version, a missing field, an unknown field, or a wrong type is
// an error — never a guess, never a partial value, never a panic.
package policy

import (
	"bytes"
	"fmt"
	"io"
	"sort"
	"strings"

	"github.com/vmihailenco/msgpack/v5"
)

// Version is the only policy version this helper understands. A policy
// with any other "v" is rejected outright; shape changes require a new
// version, not silent tolerance (frozen-interface rule, spec §0.3).
//
// Version 2 is protocol-change/004's `mounts` field. Version 1 is not
// accepted alongside it: an absent `mounts` key would have to mean "no
// explicit mounts", which is the same reading as an empty list, and the
// helper would have no way to tell a v1 sender from a v2 sender that
// asked for nothing. The broker refuses every version but its own for
// the same reason, so the two halves move together or not at all.
const Version = 2

// NetworkMode enumerates the network policy modes of SandboxPolicyV1.
type NetworkMode string

const (
	// NetworkOff blocks all network access: bwrap unshares the net
	// namespace and a seccomp filter denies non-AF_UNIX socket creation.
	NetworkOff NetworkMode = "off"
	// NetworkLoopback is the same fresh network namespace as NetworkOff,
	// whose `lo` interface bubblewrap brings up, with a seccomp program
	// that additionally allows IPv4 TCP sockets and the NETLINK_ROUTE
	// socket (protocol-change/115).
	// Processes of one execution can then talk to each other over
	// 127.0.0.1 and nothing else is reachable. It is enforced only on
	// Linux under bubblewrap; every other path refuses it.
	NetworkLoopback NetworkMode = "loopback"
	// NetworkProxy allows egress only through a helper-owned proxy that
	// tunnels to the hosts `allow` names and `deny` does not.
	//
	// The proxy is per execution. On Linux the helper listens on an
	// AF_UNIX socket outside the jail and stage 2 relays it to the jail's
	// own loopback; on macOS the helper listens on 127.0.0.1 at a port it
	// chooses per execution and the Seatbelt profile allows an outbound
	// connection to that port alone. Direct sockets stay denied on both
	// platforms, so the proxy is the only way out (protocol-change/137).
	// An `allow` list that admits nothing, or an invalid host glob,
	// leaves the execution with no egress at all or refuses it; neither
	// widens.
	NetworkProxy NetworkMode = "proxy"
	// NetworkFull applies no network restriction.
	NetworkFull NetworkMode = "full"
)

// Network is the decoded network policy.
type Network struct {
	Mode NetworkMode
	// Allow holds the host globs the proxy may tunnel to; only
	// meaningful in proxy mode.
	Allow []string
	// Deny holds the host globs the proxy refuses even when `allow`
	// admits them; only meaningful in proxy mode, and optional on the
	// wire.
	Deny []string
	// Proxy is the proxy address; only meaningful in proxy mode. An
	// empty string, which is the only value the helper serves, means the
	// helper chooses the address per execution. Any other value is
	// refused at Start rather than proxied to, because the helper does
	// not dial an operator-named proxy.
	Proxy string
}

// MountAccess is how an explicit mount binds its path into the jail.
type MountAccess string

const (
	// MountReadOnly binds the path read-only (`--ro-bind`).
	MountReadOnly MountAccess = "ro"
	// MountReadWrite binds the path read-write (`--bind`).
	MountReadWrite MountAccess = "rw"
)

// Mount is one explicit bind of a host path into the jail, the
// vocabulary protocol-change/004 added at policy version 2.
//
// A mount is emitted after the protected masks and after the scratch
// mount, so a path the policy names here is visible in the jail even
// where a mask or the scratch tmpfs would otherwise shadow it. The cap
// socket and the cap token are the two paths that need that, and under
// the present base view (the whole host bound read-only) they are the
// only reason the field exists.
type Mount struct {
	// Path is the host path, bound at the same location inside the
	// jail. Invariant, checked on decode: absolute.
	Path string
	// Access is "ro" or "rw".
	Access MountAccess
	// Required refuses the execution when the source path does not
	// exist on this host, rather than running a jail the caller
	// believes carries it. An optional mount is skipped instead.
	//
	// This stays a bool because the wire has bools and Go has one; the
	// two-variant type the Gleam side carries is a house rule about
	// record fields there (lint R9), not a property of the format.
	Required bool
}

// Limits are resource ceilings. Zero means "no limit of this kind": the
// broker expresses "unlimited" as 0 rather than omitting the key, because
// every key of the frozen map is required.
type Limits struct {
	CPUSeconds  uint64 // RLIMIT_CPU on the jailed process
	WallSeconds uint64 // enforced by the helper's supervision timer
	MemBytes    uint64 // cgroup v2 memory.max, when a delegated cgroup exists
	Pids        uint64 // cgroup v2 pids.max, when a delegated cgroup exists
	FsizeBytes  uint64 // RLIMIT_FSIZE on the jailed process
	OutputBytes uint64 // per-stream stdout/stderr cap enforced by the helper
}

// Policy is a validated SandboxPolicyV1.
type Policy struct {
	WritableRoots []string
	ReadableRoots []string
	Protected     []string
	Network       Network
	Limits        Limits
	EnvAllow      []string
	// Scratch is either the literal "tmpfs" or an absolute path.
	Scratch string
	// Mounts are the explicit binds, in the order the sender wrote
	// them. Ordering inside the jail is decided by the mount plan, not
	// by this list.
	Mounts []Mount
}

// ScratchIsTmpfs reports whether the scratch area is a fresh tmpfs
// rather than a bind-mounted host path.
func (p *Policy) ScratchIsTmpfs() bool { return p.Scratch == "tmpfs" }

// Decode parses a SandboxPolicyV1 msgpack map. It rejects: a version
// other than Version, missing keys, unknown keys, wrong types, an unknown
// network mode, and trailing bytes after the map. Unknown keys are an
// error rather than ignored because a field we do not understand could be
// a restriction we would silently fail to enforce.
func Decode(raw []byte) (Policy, error) {
	dec := msgpack.NewDecoder(bytes.NewReader(raw))
	p, err := decodeFrom(dec)
	if err != nil {
		return Policy{}, err
	}
	// Trailing garbage after a security-relevant document is corruption.
	if _, err := dec.PeekCode(); err != io.EOF {
		return Policy{}, fmt.Errorf("policy: trailing bytes after policy map")
	}
	return p, nil
}

// DecodeValue parses a SandboxPolicyV1 from an already-decoded msgpack
// value (as produced by decoding a parent map loosely). Used when the
// policy is nested inside an exec_start body.
func DecodeValue(v any) (Policy, error) {
	m, ok := v.(map[string]any)
	if !ok {
		return Policy{}, fmt.Errorf("policy: expected map, got %T", v)
	}
	return fromMap(m)
}

// ReadFrom consumes an entire reader (e.g. fd 3) and decodes the policy.
func ReadFrom(r io.Reader) (Policy, error) {
	raw, err := io.ReadAll(io.LimitReader(r, 1<<20))
	if err != nil {
		return Policy{}, fmt.Errorf("policy: read: %w", err)
	}
	if len(raw) == 0 {
		return Policy{}, fmt.Errorf("policy: empty input")
	}
	return Decode(raw)
}

// Encode serializes the policy back to the frozen wire shape. Used to
// hand the policy to the restrict-and-exec stage over a pipe, and by
// tests for roundtripping.
func Encode(p Policy) ([]byte, error) {
	var buf bytes.Buffer
	enc := msgpack.NewEncoder(&buf)
	m := map[string]any{
		"v":              Version,
		"writable_roots": p.WritableRoots,
		"readable_roots": p.ReadableRoots,
		"protected":      p.Protected,
		"network":        encodeNetwork(p.Network),
		"limits": map[string]any{
			"cpu_s":        p.Limits.CPUSeconds,
			"wall_s":       p.Limits.WallSeconds,
			"mem_bytes":    p.Limits.MemBytes,
			"pids":         p.Limits.Pids,
			"fsize_bytes":  p.Limits.FsizeBytes,
			"output_bytes": p.Limits.OutputBytes,
		},
		"env_allow": p.EnvAllow,
		"scratch":   p.Scratch,
		"mounts":    encodeMounts(p.Mounts),
	}
	enc.SetSortMapKeys(true) // deterministic bytes for golden tests
	if err := enc.Encode(m); err != nil {
		return nil, fmt.Errorf("policy: encode: %w", err)
	}
	return buf.Bytes(), nil
}

// encodeMounts renders the mount list as the wire's array of maps. A nil
// slice becomes an empty array rather than msgpack nil, because the
// helper's own encoder feeds the stage-2 pipe and an empty mount list is
// the common case; leaving it nil would make the helper emit a document
// its own decoder only tolerates by special case.
func encodeMounts(mounts []Mount) []any {
	out := make([]any, 0, len(mounts))
	for _, m := range mounts {
		out = append(out, map[string]any{
			"path":     m.Path,
			"access":   string(m.Access),
			"required": m.Required,
		})
	}
	return out
}

// encodeNetwork renders the network policy. `deny` is emitted only
// when it is non-empty, so a policy without one encodes to exactly the
// bytes it did before protocol-change/137 and the golden fixtures stay
// valid. The key is optional on the wire; emitting an empty list would be
// the same policy to a new decoder and an unknown key to an old one.
func encodeNetwork(n Network) map[string]any {
	switch n.Mode {
	case NetworkProxy:
		m := map[string]any{"mode": "proxy", "allow": n.Allow, "proxy": n.Proxy}
		if len(n.Deny) > 0 {
			m["deny"] = n.Deny
		}
		return m
	default:
		return map[string]any{"mode": string(n.Mode)}
	}
}

func decodeFrom(dec *msgpack.Decoder) (Policy, error) {
	dec.UseLooseInterfaceDecoding(true)
	v, err := dec.DecodeInterfaceLoose()
	if err != nil {
		return Policy{}, fmt.Errorf("policy: decode: %w", err)
	}
	m, ok := v.(map[string]any)
	if !ok {
		return Policy{}, fmt.Errorf("policy: expected map, got %T", v)
	}
	return fromMap(m)
}

func fromMap(m map[string]any) (Policy, error) {
	known := map[string]bool{
		"v": true, "writable_roots": true, "readable_roots": true,
		"protected": true, "network": true, "limits": true,
		"env_allow": true, "scratch": true, "mounts": true,
	}
	var unknown []string
	for k := range m {
		if !known[k] {
			unknown = append(unknown, k)
		}
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return Policy{}, fmt.Errorf("policy: unknown keys %v", unknown)
	}
	for k := range known {
		if _, present := m[k]; !present {
			return Policy{}, fmt.Errorf("policy: missing required key %q", k)
		}
	}

	ver, err := asUint(m["v"])
	if err != nil {
		return Policy{}, fmt.Errorf("policy: v: %w", err)
	}
	if ver != Version {
		return Policy{}, fmt.Errorf("policy: unsupported version %d (want %d)", ver, Version)
	}

	var p Policy
	if p.WritableRoots, err = asStrings(m["writable_roots"]); err != nil {
		return Policy{}, fmt.Errorf("policy: writable_roots: %w", err)
	}
	if p.ReadableRoots, err = asStrings(m["readable_roots"]); err != nil {
		return Policy{}, fmt.Errorf("policy: readable_roots: %w", err)
	}
	if p.Protected, err = asStrings(m["protected"]); err != nil {
		return Policy{}, fmt.Errorf("policy: protected: %w", err)
	}
	if p.Network, err = networkFrom(m["network"]); err != nil {
		return Policy{}, err
	}
	if p.Limits, err = limitsFrom(m["limits"]); err != nil {
		return Policy{}, err
	}
	if p.EnvAllow, err = asStrings(m["env_allow"]); err != nil {
		return Policy{}, fmt.Errorf("policy: env_allow: %w", err)
	}
	scratch, err := asString(m["scratch"])
	if err != nil {
		return Policy{}, fmt.Errorf("policy: scratch: %w", err)
	}
	if scratch == "" {
		return Policy{}, fmt.Errorf("policy: scratch must be \"tmpfs\" or an absolute path")
	}
	if scratch != "tmpfs" && scratch[0] != '/' {
		return Policy{}, fmt.Errorf("policy: scratch %q is neither \"tmpfs\" nor absolute", scratch)
	}
	p.Scratch = scratch
	if p.Mounts, err = mountsFrom(m["mounts"]); err != nil {
		return Policy{}, err
	}

	for _, group := range [][]string{p.WritableRoots, p.ReadableRoots, p.Protected} {
		for _, path := range group {
			if len(path) == 0 || path[0] != '/' {
				return Policy{}, fmt.Errorf("policy: path %q is not absolute", path)
			}
		}
	}
	if err := checkMounts(p); err != nil {
		return Policy{}, err
	}
	return p, nil
}

// checkMounts refuses the mount shapes no jail can carry out, on the
// same terms as the broker's own `policy.validate`: a spelling that names
// one region twice, a mount overlapping a protected entry, and a
// read-only mount at or above a writable root. Both sides make the
// refusal because both sides would otherwise have to cope with the
// result, and the coping is what disagreed: bubblewrap applies argv in
// order and Seatbelt takes the last matching rule, so the same document
// meant different things on the two platforms.
//
// The paths are compared by component and nothing here resolves them
// first, so the spellings a component comparison cannot see through are
// refused too. That keeps this check and the broker's identical without
// either side canonicalizing.
func checkMounts(p Policy) error {
	seen := make(map[string]bool, len(p.Mounts))
	for _, m := range p.Mounts {
		if len(m.Path) > 1 && strings.HasSuffix(m.Path, "/") {
			return fmt.Errorf("policy: mounts: path %q ends in a slash",
				m.Path)
		}
		for _, segment := range strings.Split(m.Path, "/") {
			if segment == ".." {
				return fmt.Errorf(
					"policy: mounts: path %q contains a %q segment",
					m.Path, "..")
			}
		}
		if seen[m.Path] {
			return fmt.Errorf("policy: mounts: path %q is named twice",
				m.Path)
		}
		seen[m.Path] = true

		// A mount under a protected entry is bound onto the read-only
		// tmpfs the mask installed and bubblewrap exits 1 saying only
		// "Read-only file system"; a mount over one re-exposes it here
		// and is overridden by the trailing deny on Darwin. Both
		// directions are the same contradiction, so both are refused.
		for _, prot := range p.Protected {
			if covers(prot, m.Path) || covers(m.Path, prot) {
				return fmt.Errorf(
					"policy: mounts: path %q overlaps protected path %q",
					m.Path, prot)
			}
		}

		// A read-only mount at or above a writable root says "writable"
		// and "read-only" about one directory, and the platforms pick
		// different answers (protocol-change/057). The mount plan emits
		// every explicit mount after every grant, so on Linux the root
		// comes out read-only with nothing in the report to say so, and
		// a mount of "/" also binds the host's /proc, /dev and /tmp back
		// over the fresh ones; Seatbelt unions allow rules, so on Darwin
		// the root stays writable. Only this direction is refused: a
		// read-only mount under a writable root narrows a subtree the
		// sender named on purpose, and both platforms honour it alike.
		if m.Access != MountReadOnly {
			continue
		}
		for _, root := range p.WritableRoots {
			if covers(m.Path, root) {
				return fmt.Errorf(
					"policy: mounts: read-only path %q covers writable root %q",
					m.Path, root)
			}
		}
	}
	return nil
}

// covers reports whether root is path itself or a path-component prefix
// of it, with "/" covering everything. It is the same predicate the
// broker's `policy.covers` applies to the same question, and it is
// byte-exact for the same reason: the kernel that enforces the boundary
// does not case fold either.
func covers(root, path string) bool {
	return root == "/" || root == path || strings.HasPrefix(path, root+"/")
}

// mountsFrom decodes the `mounts` array. It is as strict as every other
// field here and as strict as the broker's own decoder: an unknown key,
// a relative path, an access that is neither "ro" nor "rw", or a
// `required` that is not a bool is an error rather than a guess, because
// a mount the helper misreads is a host path bound into the jail on
// terms nobody chose.
func mountsFrom(v any) ([]Mount, error) {
	// A nil slice on either side of the wire encodes as msgpack nil.
	// The broker's decoder tolerates it for the same reason, so the two
	// agree on what "no explicit mounts" looks like.
	if v == nil {
		return nil, nil
	}
	arr, ok := v.([]any)
	if !ok {
		return nil, fmt.Errorf("policy: mounts: expected array, got %T", v)
	}
	out := make([]Mount, 0, len(arr))
	for i, e := range arr {
		mount, err := mountFrom(e)
		if err != nil {
			return nil, fmt.Errorf("policy: mounts[%d]: %w", i, err)
		}
		out = append(out, mount)
	}
	return out, nil
}

func mountFrom(v any) (Mount, error) {
	m, ok := v.(map[string]any)
	if !ok {
		return Mount{}, fmt.Errorf("expected map, got %T", v)
	}
	known := map[string]bool{"path": true, "access": true, "required": true}
	var unknown []string
	for k := range m {
		if !known[k] {
			unknown = append(unknown, k)
		}
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return Mount{}, fmt.Errorf("unknown keys %v", unknown)
	}
	for k := range known {
		if _, present := m[k]; !present {
			return Mount{}, fmt.Errorf("missing required key %q", k)
		}
	}

	path, err := asString(m["path"])
	if err != nil {
		return Mount{}, fmt.Errorf("path: %w", err)
	}
	if len(path) == 0 || path[0] != '/' {
		return Mount{}, fmt.Errorf("path %q is not absolute", path)
	}
	access, err := asString(m["access"])
	if err != nil {
		return Mount{}, fmt.Errorf("access: %w", err)
	}
	switch MountAccess(access) {
	case MountReadOnly, MountReadWrite:
	default:
		return Mount{}, fmt.Errorf("access %q is neither \"ro\" nor \"rw\"", access)
	}
	required, ok := m["required"].(bool)
	if !ok {
		return Mount{}, fmt.Errorf("required: expected bool, got %T", m["required"])
	}
	return Mount{Path: path, Access: MountAccess(access), Required: required}, nil
}

func networkFrom(v any) (Network, error) {
	m, ok := v.(map[string]any)
	if !ok {
		return Network{}, fmt.Errorf("policy: network: expected map, got %T", v)
	}
	mode, err := asString(m["mode"])
	if err != nil {
		return Network{}, fmt.Errorf("policy: network.mode: %w", err)
	}
	switch NetworkMode(mode) {
	case NetworkOff, NetworkLoopback, NetworkFull:
		for k := range m {
			if k != "mode" {
				return Network{}, fmt.Errorf("policy: network: unexpected key %q for mode %q", k, mode)
			}
		}
		return Network{Mode: NetworkMode(mode)}, nil
	case NetworkProxy:
		for k := range m {
			if k != "mode" && k != "allow" && k != "deny" && k != "proxy" {
				return Network{}, fmt.Errorf("policy: network: unknown key %q", k)
			}
		}
		allow, err := asStrings(m["allow"])
		if err != nil {
			return Network{}, fmt.Errorf("policy: network.allow: %w", err)
		}
		proxy, err := asString(m["proxy"])
		if err != nil {
			return Network{}, fmt.Errorf("policy: network.proxy: %w", err)
		}
		deny, err := denyFrom(m)
		if err != nil {
			return Network{}, err
		}
		return Network{Mode: NetworkProxy, Allow: allow, Deny: deny, Proxy: proxy}, nil
	default:
		return Network{}, fmt.Errorf("policy: unknown network mode %q", mode)
	}
}

// denyFrom reads the optional `deny` key of a proxy-mode network
// policy. Absent and nil both mean no deny list; a present value that is
// not an array of strings is an error, as every other wrong type is,
// because a deny entry the helper misread is a host it would tunnel to.
func denyFrom(m map[string]any) ([]string, error) {
	raw, present := m["deny"]
	if !present || raw == nil {
		return nil, nil
	}
	deny, err := asStrings(raw)
	if err != nil {
		return nil, fmt.Errorf("policy: network.deny: %w", err)
	}
	return deny, nil
}

func limitsFrom(v any) (Limits, error) {
	m, ok := v.(map[string]any)
	if !ok {
		return Limits{}, fmt.Errorf("policy: limits: expected map, got %T", v)
	}
	want := []string{"cpu_s", "wall_s", "mem_bytes", "pids", "fsize_bytes", "output_bytes"}
	for k := range m {
		found := false
		for _, w := range want {
			if k == w {
				found = true
				break
			}
		}
		if !found {
			return Limits{}, fmt.Errorf("policy: limits: unknown key %q", k)
		}
	}
	vals := make(map[string]uint64, len(want))
	for _, k := range want {
		raw, present := m[k]
		if !present {
			return Limits{}, fmt.Errorf("policy: limits: missing key %q", k)
		}
		n, err := asUint(raw)
		if err != nil {
			return Limits{}, fmt.Errorf("policy: limits.%s: %w", k, err)
		}
		vals[k] = n
	}
	return Limits{
		CPUSeconds:  vals["cpu_s"],
		WallSeconds: vals["wall_s"],
		MemBytes:    vals["mem_bytes"],
		Pids:        vals["pids"],
		FsizeBytes:  vals["fsize_bytes"],
		OutputBytes: vals["output_bytes"],
	}, nil
}

// asUint accepts the integer representations msgpack decoding can
// produce and rejects everything else, including negative values and
// floats (a fractional limit is a sender bug, not a value to round).
func asUint(v any) (uint64, error) {
	switch n := v.(type) {
	case int64:
		if n < 0 {
			return 0, fmt.Errorf("negative value %d", n)
		}
		return uint64(n), nil
	case uint64:
		return n, nil
	case int8:
		if n < 0 {
			return 0, fmt.Errorf("negative value %d", n)
		}
		return uint64(n), nil
	case int:
		if n < 0 {
			return 0, fmt.Errorf("negative value %d", n)
		}
		return uint64(n), nil
	default:
		return 0, fmt.Errorf("expected integer, got %T", v)
	}
}

func asString(v any) (string, error) {
	s, ok := v.(string)
	if !ok {
		return "", fmt.Errorf("expected string, got %T", v)
	}
	return s, nil
}

func asStrings(v any) ([]string, error) {
	arr, ok := v.([]any)
	if !ok {
		return nil, fmt.Errorf("expected array, got %T", v)
	}
	out := make([]string, 0, len(arr))
	for i, e := range arr {
		s, ok := e.(string)
		if !ok {
			return nil, fmt.Errorf("element %d: expected string, got %T", i, e)
		}
		out = append(out, s)
	}
	return out, nil
}
