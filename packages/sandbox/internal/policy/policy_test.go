package policy

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/vmihailenco/msgpack/v5"
)

// validMap returns a fully-populated SandboxPolicyV1 as a Go map,
// mutated per-test to build the adversarial corpus.
func validMap() map[string]any {
	return map[string]any{
		"v":              2,
		"writable_roots": []any{"/work"},
		"readable_roots": []any{"/usr", "/lib"},
		"protected":      []any{"/work/.git", "/work/.env"},
		"network":        map[string]any{"mode": "off"},
		"limits": map[string]any{
			"cpu_s":        60,
			"wall_s":       300,
			"mem_bytes":    1 << 30,
			"pids":         256,
			"fsize_bytes":  1 << 28,
			"output_bytes": 1 << 20,
		},
		"env_allow": []any{"PATH", "HOME"},
		"scratch":   "tmpfs",
		"mounts": []any{
			map[string]any{"path": "/work/.cap/s", "access": "ro", "required": true},
			map[string]any{"path": "/scratch", "access": "rw", "required": false},
		},
	}
}

func mustPack(t *testing.T, v any) []byte {
	t.Helper()
	b, err := msgpack.Marshal(v)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	return b
}

func TestDecodeValid(t *testing.T) {
	p, err := Decode(mustPack(t, validMap()))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	want := Policy{
		WritableRoots: []string{"/work"},
		ReadableRoots: []string{"/usr", "/lib"},
		Protected:     []string{"/work/.git", "/work/.env"},
		Network:       Network{Mode: NetworkOff},
		Limits: Limits{
			CPUSeconds: 60, WallSeconds: 300, MemBytes: 1 << 30,
			Pids: 256, FsizeBytes: 1 << 28, OutputBytes: 1 << 20,
		},
		EnvAllow: []string{"PATH", "HOME"},
		Scratch:  "tmpfs",
		Mounts: []Mount{
			{Path: "/work/.cap/s", Access: MountReadOnly, Required: true},
			{Path: "/scratch", Access: MountReadWrite, Required: false},
		},
	}
	if !reflect.DeepEqual(p, want) {
		t.Fatalf("decoded policy mismatch:\n got %#v\nwant %#v", p, want)
	}
}

func TestDecodeProxyMode(t *testing.T) {
	m := validMap()
	m["network"] = map[string]any{
		"mode": "proxy", "allow": []any{"*.npmjs.org"}, "proxy": "127.0.0.1:3128",
	}
	p, err := Decode(mustPack(t, m))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if p.Network.Mode != NetworkProxy || p.Network.Proxy != "127.0.0.1:3128" ||
		len(p.Network.Allow) != 1 || p.Network.Allow[0] != "*.npmjs.org" {
		t.Fatalf("proxy network mismatch: %#v", p.Network)
	}
}

// A `deny` list decodes beside `allow`, and an absent one is nil rather
// than an empty list, so a policy without it round-trips to the same
// value it had before the key existed.
func TestDecodeProxyModeDeny(t *testing.T) {
	m := validMap()
	m["network"] = map[string]any{
		"mode": "proxy", "allow": []any{"*.npmjs.org"}, "proxy": "",
		"deny": []any{"evil.npmjs.org"},
	}
	p, err := Decode(mustPack(t, m))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if p.Network.Mode != NetworkProxy || p.Network.Proxy != "" ||
		len(p.Network.Allow) != 1 || len(p.Network.Deny) != 1 ||
		p.Network.Deny[0] != "evil.npmjs.org" {
		t.Fatalf("proxy network mismatch: %#v", p.Network)
	}

	// Absent and nil both mean no deny list.
	for _, absent := range []map[string]any{
		{"mode": "proxy", "allow": []any{"a.example"}, "proxy": ""},
		{"mode": "proxy", "allow": []any{"a.example"}, "proxy": "", "deny": nil},
	} {
		p, err := Decode(mustPack(t, map[string]any{
			"v": 2, "writable_roots": []any{"/work"}, "readable_roots": []any{},
			"protected": []any{}, "network": absent,
			"limits": validMap()["limits"], "env_allow": []any{"PATH"},
			"scratch": "tmpfs", "mounts": []any{},
		}))
		if err != nil {
			t.Fatalf("Decode without deny: %v", err)
		}
		if p.Network.Deny != nil {
			t.Fatalf("deny = %#v, want nil", p.Network.Deny)
		}
	}
}

// The deny list is read strictly. A value of the wrong shape is refused
// naming the key, and a non-proxy mode still refuses the key, because a
// deny list on a mode with no proxy is a restriction nothing enforces.
func TestDecodeProxyModeDenyIsStrict(t *testing.T) {
	network := func(deny any) map[string]any {
		return map[string]any{
			"mode": "proxy", "allow": []any{"a.example"}, "proxy": "", "deny": deny,
		}
	}
	cases := []struct {
		name string
		net  map[string]any
		want string
	}{
		{"deny is a string", network("a.example"), "network.deny"},
		{"deny holds a number", network([]any{1}), "network.deny"},
		{"deny holds a map", network([]any{map[string]any{"a": 1}}), "network.deny"},
		{"deny is a map", network(map[string]any{"a": 1}), "network.deny"},
		{"deny on loopback", map[string]any{"mode": "loopback", "deny": []any{"a"}},
			`unexpected key "deny" for mode "loopback"`},
		{"deny on full", map[string]any{"mode": "full", "deny": []any{"a"}},
			`unexpected key "deny" for mode "full"`},
		{"deny on off", map[string]any{"mode": "off", "deny": []any{"a"}},
			`unexpected key "deny" for mode "off"`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			m := validMap()
			m["network"] = tc.net
			_, err := Decode(mustPack(t, m))
			if err == nil {
				t.Fatal("accepted a malformed or misplaced deny list")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error %q does not name %q", err, tc.want)
			}
		})
	}
}

// A proxy policy with no deny list must encode to the bytes it encoded
// before the key existed, because the Gleam golden fixtures carry those
// bytes and nothing about a policy without a deny list has changed. The
// reference is the pre-137 network value, which carried no deny field at
// all; an empty and a nil deny list must both leave it out.
func TestEncodeProxyWithoutDenyOmitsTheKey(t *testing.T) {
	base := func() Policy {
		return Policy{
			WritableRoots: []string{"/work"}, ReadableRoots: []string{"/usr"},
			Protected: []string{"/work/.git"},
			Network: Network{Mode: NetworkProxy, Allow: []string{"*.npmjs.org"},
				Proxy: "127.0.0.1:3128"},
			Limits: Limits{CPUSeconds: 60, WallSeconds: 300, MemBytes: 1 << 30,
				Pids: 256, FsizeBytes: 1 << 28, OutputBytes: 1 << 20},
			EnvAllow: []string{"PATH", "HOME"}, Scratch: "tmpfs", Mounts: nil,
		}
	}
	reference, err := Encode(base())
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if bytes.Contains(reference, []byte("deny")) {
		t.Fatalf("a policy with no deny list encodes the key: %x", reference)
	}

	empty := base()
	empty.Network.Deny = []string{}
	emptyRaw, err := Encode(empty)
	if err != nil {
		t.Fatalf("Encode empty deny: %v", err)
	}
	if !bytes.Equal(emptyRaw, reference) {
		t.Fatalf("an empty deny list changed the bytes:\n got %x\nwant %x",
			emptyRaw, reference)
	}

	// And the golden fixtures, which predate the key, still decode.
	dir := filepath.Join("..", "..", "..", "..", "protocol", "msgpack-fixtures")
	for _, name := range []string{"sandbox_policy_1.bin", "sandbox_policy_3_mounts.bin"} {
		raw, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Skipf("no fixture %s: %v", name, err)
		}
		p, err := Decode(raw)
		if err != nil {
			t.Fatalf("fixture %s does not decode: %v", name, err)
		}
		if p.Network.Deny != nil {
			t.Fatalf("fixture %s decoded a deny list: %#v", name, p.Network.Deny)
		}
	}

	// With a deny list the round trip keeps it.
	withDeny := base()
	withDeny.Network.Deny = []string{"evil.npmjs.org"}
	raw, err := Encode(withDeny)
	if err != nil {
		t.Fatalf("Encode with deny: %v", err)
	}
	if !bytes.Contains(raw, []byte("deny")) {
		t.Fatalf("a deny list was dropped on encode: %x", raw)
	}
	back, err := Decode(raw)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if !reflect.DeepEqual(back.Network, withDeny.Network) {
		t.Fatalf("roundtrip network = %#v, want %#v", back.Network, withDeny.Network)
	}
}

func TestDecodeLoopbackMode(t *testing.T) {
	m := validMap()
	m["network"] = map[string]any{"mode": "loopback"}
	p, err := Decode(mustPack(t, m))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if !reflect.DeepEqual(p.Network, Network{Mode: NetworkLoopback}) {
		t.Fatalf("loopback network mismatch: %#v", p.Network)
	}
}

func TestEncodeDecodeRoundtrip(t *testing.T) {
	for _, mode := range []string{"off", "loopback", "full"} {
		t.Run(mode, func(t *testing.T) { roundtripMode(t, mode) })
	}
}

func roundtripMode(t *testing.T, mode string) {
	m := validMap()
	m["network"] = map[string]any{"mode": mode}
	p1, err := Decode(mustPack(t, m))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	raw, err := Encode(p1)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	p2, err := Decode(raw)
	if err != nil {
		t.Fatalf("re-Decode: %v", err)
	}
	if !reflect.DeepEqual(p1, p2) {
		t.Fatalf("roundtrip mismatch:\n got %#v\nwant %#v", p2, p1)
	}
}

// TestDecodeAdversarial is the negative corpus: every entry must fail
// with a descriptive error and must never panic.
func TestDecodeAdversarial(t *testing.T) {
	del := func(key string) map[string]any { m := validMap(); delete(m, key); return m }
	set := func(key string, v any) map[string]any { m := validMap(); m[key] = v; return m }

	// The writable-root refusal is checked after the protected one, and
	// a mount of an ancestor of the workspace also covers the fixture's
	// protected entries under it, so these cases drop them to reach the
	// check they are about.
	unprotected := func(mounts []any) map[string]any {
		m := set("mounts", mounts)
		m["protected"] = []any{}
		return m
	}

	cases := []struct {
		name    string
		raw     []byte
		wantSub string
	}{
		{"empty input", nil, "decode"},
		{"truncated map header", mustPack(t, validMap())[:1], "decode"},
		{"truncated mid-value", mustPack(t, validMap())[:20], "decode"},
		{"not a map", mustPack(t, []any{1, 2, 3}), "expected map"},
		{"scalar", mustPack(t, 42), "expected map"},
		{"version 0", mustPack(t, set("v", 0)), "unsupported version"},
		{"version 1", mustPack(t, set("v", 1)), "unsupported version"},
		{"version 3", mustPack(t, set("v", 3)), "unsupported version"},
		{"version string", mustPack(t, set("v", "2")), "v:"},
		{"missing v", mustPack(t, del("v")), "missing required key"},
		{"missing limits", mustPack(t, del("limits")), "missing required key"},
		{"missing scratch", mustPack(t, del("scratch")), "missing required key"},
		{"missing network", mustPack(t, del("network")), "missing required key"},
		{"missing mounts", mustPack(t, del("mounts")), "missing required key"},
		{"unknown top key", mustPack(t, set("extra", true)), "unknown keys"},
		{"writable wrong type", mustPack(t, set("writable_roots", "/work")), "expected array"},
		{"writable elem wrong type", mustPack(t, set("writable_roots", []any{7})), "expected string"},
		{"relative path", mustPack(t, set("writable_roots", []any{"work"})), "not absolute"},
		{"network wrong type", mustPack(t, set("network", "off")), "expected map"},
		{"unknown network mode", mustPack(t, set("network", map[string]any{"mode": "sometimes"})), "unknown network mode"},
		{"loopback with stray keys", mustPack(t, set("network", map[string]any{"mode": "loopback", "allow": []any{}})), "unexpected key"},
		{"off with stray keys", mustPack(t, set("network", map[string]any{"mode": "off", "allow": []any{}})), "unexpected key"},
		{"limits wrong type", mustPack(t, set("limits", []any{})), "expected map"},
		{"limits missing key", mustPack(t, set("limits", map[string]any{"cpu_s": 1})), "missing key"},
		{"limits unknown key", func() []byte {
			m := validMap()
			lm := m["limits"].(map[string]any)
			lm["disk_bytes"] = 1
			return mustPack(t, m)
		}(), "unknown key"},
		{"negative limit", func() []byte {
			m := validMap()
			m["limits"].(map[string]any)["pids"] = -1
			return mustPack(t, m)
		}(), "negative"},
		{"float limit", func() []byte {
			m := validMap()
			m["limits"].(map[string]any)["cpu_s"] = 1.5
			return mustPack(t, m)
		}(), "expected integer"},
		{"scratch empty", mustPack(t, set("scratch", "")), "scratch"},
		{"scratch relative", mustPack(t, set("scratch", "scratch")), "neither"},
		{"mounts wrong type", mustPack(t, set("mounts", "/work")), "mounts: expected array"},
		{"mount not a map", mustPack(t, set("mounts", []any{"/work"})), "expected map"},
		{"mount unknown key", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work", "access": "ro", "required": true, "kind": "dir"},
		})), "unknown keys"},
		{"mount missing path", mustPack(t, set("mounts", []any{
			map[string]any{"access": "ro", "required": true},
		})), "missing required key"},
		{"mount missing access", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work", "required": true},
		})), "missing required key"},
		{"mount missing required", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work", "access": "ro"},
		})), "missing required key"},
		{"mount relative path", mustPack(t, set("mounts", []any{
			map[string]any{"path": "work", "access": "ro", "required": true},
		})), "not absolute"},
		{"mount empty path", mustPack(t, set("mounts", []any{
			map[string]any{"path": "", "access": "ro", "required": true},
		})), "not absolute"},
		{"mount path wrong type", mustPack(t, set("mounts", []any{
			map[string]any{"path": 7, "access": "ro", "required": true},
		})), "expected string"},
		{"mount unknown access", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work", "access": "rx", "required": true},
		})), "neither"},
		{"mount required not bool", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work", "access": "ro", "required": 1},
		})), "expected bool"},
		// The overlap refusals. A mount under a protected entry is bound
		// onto the read-only tmpfs the mask installed and bubblewrap
		// exits 1 saying only "Read-only file system"; a mount over one
		// re-exposes it on Linux while Darwin's trailing deny keeps it
		// shut, so the same document would mean two different things.
		// Refusing both directions here is what keeps the platforms
		// agreeing, and it is the same refusal `broker/policy.validate`
		// makes on the composed policy.
		{"mount under a protected entry", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work/.git/cap/s", "access": "ro",
				"required": true},
		})), "overlaps protected path"},
		{"mount over a protected entry", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work", "access": "rw",
				"required": true},
		})), "overlaps protected path"},
		{"mount at a protected entry", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/work/.env", "access": "ro",
				"required": true},
		})), "overlaps protected path"},

		// protocol-change/057. Every explicit mount is emitted after
		// every grant, so a read-only mount at or above a writable root
		// leaves that root read-only on Linux, while Darwin's allow rules
		// keep it writable. The mount of "/" is the measured shape: a
		// toolchain prefix derived from a symlink under /bin.
		{"read-only mount of the root", mustPack(t, unprotected([]any{
			map[string]any{"path": "/", "access": "ro", "required": true},
		})), `read-only path "/" covers writable root "/work"`},
		{"read-only mount at a writable root", mustPack(t, unprotected([]any{
			map[string]any{"path": "/work", "access": "ro", "required": false},
		})), `read-only path "/work" covers writable root "/work"`},
		{"read-only mount above a writable root", mustPack(t, func() map[string]any {
			m := unprotected([]any{
				map[string]any{"path": "/home/o", "access": "ro",
					"required": true},
			})
			m["writable_roots"] = []any{"/home/o/work"}
			return m
		}()), `read-only path "/home/o" covers writable root "/home/o/work"`},

		// One region, one entry, one spelling. Neither side of the wire
		// canonicalizes a mount path, so a repeated path and the two
		// spellings that hide a repeat are all refused rather than
		// resolved by a tie-break the two emitters would have to agree
		// on.
		{"duplicate mount path", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/srv/a", "access": "rw", "required": true},
			map[string]any{"path": "/srv/a", "access": "ro", "required": true},
		})), "named twice"},
		{"mount path trailing slash", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/srv/a/", "access": "ro", "required": true},
		})), "ends in a slash"},
		{"mount path parent segment", mustPack(t, set("mounts", []any{
			map[string]any{"path": "/srv/a/../b", "access": "ro",
				"required": true},
		})), "segment"},
		{"trailing bytes", append(mustPack(t, validMap()), 0xc0), "trailing"},
		{"random junk", []byte{0xde, 0xad, 0xbe, 0xef, 0x01, 0x02}, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := Decode(tc.raw)
			if err == nil {
				t.Fatalf("Decode accepted adversarial input")
			}
			if tc.wantSub != "" && !strings.Contains(err.Error(), tc.wantSub) {
				t.Fatalf("error %q does not mention %q", err, tc.wantSub)
			}
		})
	}
}

// The directions protocol-change/057 leaves alone, pinned so the refusal
// cannot widen into them. A read-only mount under a writable root narrows
// a subtree on purpose (a build seed inside a checkout) and both
// platforms honour it alike; a read-write mount above one leaves it
// writable; a sibling sharing only a textual prefix is not an ancestor.
// The same three are accepted by `broker/policy.validate`.
func TestDecodeAcceptsMountsThatShadowNoWritableRoot(t *testing.T) {
	m := validMap()
	m["protected"] = []any{}
	m["writable_roots"] = []any{"/work", "/srv/out"}
	m["mounts"] = []any{
		map[string]any{"path": "/work/build/codemode-seed", "access": "ro",
			"required": true},
		map[string]any{"path": "/srv", "access": "rw", "required": true},
		map[string]any{"path": "/wor", "access": "ro", "required": true},
	}
	if _, err := Decode(mustPack(t, m)); err != nil {
		t.Fatalf("Decode refused mounts that shadow no writable root: %v", err)
	}
}

func TestReadFromEmpty(t *testing.T) {
	if _, err := ReadFrom(strings.NewReader("")); err == nil {
		t.Fatal("empty reader accepted")
	}
}

// TestGoldenFixtures decodes the cross-language golden fixtures shared
// with the Gleam side (ADR-003) when they exist. Skipped otherwise; the
// orchestrator wires the fixture corpus in later.
func TestGoldenFixtures(t *testing.T) {
	dir := filepath.Join("..", "..", "..", "..", "protocol", "msgpack-fixtures")
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Skipf("no golden fixtures at %s: %v", dir, err)
	}
	found := 0
	for _, e := range entries {
		if e.IsDir() || !strings.HasPrefix(e.Name(), "sandbox_policy") {
			continue
		}
		found++
		raw, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil {
			t.Fatalf("read %s: %v", e.Name(), err)
		}
		if _, err := Decode(raw); err != nil {
			t.Errorf("fixture %s does not decode: %v", e.Name(), err)
		}
	}
	if found == 0 {
		t.Skip("fixture directory present but no sandbox_policy fixtures yet")
	}
}

// TestEncodeDecodeNoMounts pins the empty-mount-list roundtrip. A nil
// slice is the common case and used to be the one shape the helper could
// emit but not read back.
func TestEncodeDecodeNoMounts(t *testing.T) {
	m := validMap()
	m["mounts"] = []any{}
	p1, err := Decode(mustPack(t, m))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if len(p1.Mounts) != 0 {
		t.Fatalf("expected no mounts, got %#v", p1.Mounts)
	}
	raw, err := Encode(p1)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	p2, err := Decode(raw)
	if err != nil {
		t.Fatalf("re-Decode: %v", err)
	}
	if !reflect.DeepEqual(p1, p2) {
		t.Fatalf("roundtrip mismatch:\n got %#v\nwant %#v", p2, p1)
	}
}

// TestDecodeNilMounts accepts msgpack nil for the list, which is what a
// nil slice encodes to on either side of the wire. The broker's decoder
// makes the same allowance.
func TestDecodeNilMounts(t *testing.T) {
	m := validMap()
	m["mounts"] = nil
	p, err := Decode(mustPack(t, m))
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if len(p.Mounts) != 0 {
		t.Fatalf("expected no mounts, got %#v", p.Mounts)
	}
}
