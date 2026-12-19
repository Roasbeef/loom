import broker/policy
import core/msgpack
import gleam/int
import gleam/list
import simplifile

fn base() -> policy.SandboxPolicy {
  policy.workspace_default("/work")
}

fn proxy_policy() -> policy.SandboxPolicy {
  policy.SandboxPolicy(
    writable_roots: ["/work", "/work/.cache"],
    readable_roots: ["/work", "/usr/lib"],
    protected: ["/work/.git", "/work/.env"],
    network: policy.NetworkProxy(
      allow: ["registry.npmjs.org", "*.github.com"],
      deny: [],
      proxy: "127.0.0.1:3128",
    ),
    limits: policy.Limits(
      cpu_s: 60,
      wall_s: 120,
      mem_bytes: 536_870_912,
      pids: 128,
      fsize_bytes: 1_048_576,
      output_bytes: 65_536,
    ),
    env_allow: ["PATH", "HOME"],
    scratch: policy.ScratchPath(path: "/work/.scratch"),
    mounts: [],
  )
}

fn mounted_policy() -> policy.SandboxPolicy {
  policy.SandboxPolicy(..base(), mounts: [
    policy.Mount(
      path: "/run/loom/cap.sock",
      access: policy.MountReadOnly,
      requirement: policy.MountRequired,
    ),
    policy.Mount(
      path: "/work/.blobs",
      access: policy.MountReadWrite,
      requirement: policy.MountOptional,
    ),
  ])
}

fn mount_entry(
  path: String,
  access: String,
  required: Bool,
) -> msgpack.MsgPackValue {
  msgpack.MapValue([
    #(msgpack.StringValue("access"), msgpack.StringValue(access)),
    #(msgpack.StringValue("path"), msgpack.StringValue(path)),
    #(msgpack.StringValue("required"), msgpack.BoolValue(required)),
  ])
}

// --- wire codec ---------------------------------------------------------

pub fn roundtrip_default_test() {
  let assert Ok(bytes) = policy.encode(base())
  assert policy.decode(bytes) == Ok(base())
}

pub fn roundtrip_proxy_test() {
  let assert Ok(bytes) = policy.encode(proxy_policy())
  assert policy.decode(bytes) == Ok(proxy_policy())
}

pub fn roundtrip_loopback_test() {
  let loopback = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  let assert Ok(bytes) = policy.encode(loopback)
  assert policy.decode(bytes) == Ok(loopback)
}

pub fn roundtrip_empty_lists_test() {
  let empty =
    policy.SandboxPolicy(
      writable_roots: [],
      readable_roots: [],
      protected: [],
      network: policy.NetworkFull,
      limits: policy.Limits(
        cpu_s: 0,
        wall_s: 0,
        mem_bytes: 0,
        pids: 0,
        fsize_bytes: 0,
        output_bytes: 0,
      ),
      env_allow: [],
      scratch: policy.ScratchTmpfs,
      mounts: [],
    )
  let assert Ok(bytes) = policy.encode(empty)
  assert policy.decode(bytes) == Ok(empty)
}

pub fn roundtrip_mounts_test() {
  let assert Ok(bytes) = policy.encode(mounted_policy())
  assert policy.decode(bytes) == Ok(mounted_policy())
}

// The cross-language golden fixture (ADR-003 convention): first run
// writes the canonical bytes; later runs must reproduce them exactly.
// The Go helper's suite auto-decodes every `sandbox_policy*` file in
// the fixture directory with its strict decoder.
pub fn golden_sandbox_policy_fixture_test() {
  let path = "../../protocol/msgpack-fixtures/sandbox_policy_1.bin"
  let assert Ok(bytes) = policy.encode(proxy_policy())
  case simplifile.read_bits(path) {
    Ok(stored) -> {
      assert stored == bytes
      assert policy.decode(stored) == Ok(proxy_policy())
    }
    Error(simplifile.Enoent) -> {
      let assert Ok(Nil) = simplifile.write_bits(path, bytes)
      Nil
    }
    Error(_) -> panic as "fixture directory unreadable"
  }
}

// A policy with a deny list round-trips, and the deny key is written
// only when it says something: the same policy with no denies encodes
// exactly as it did before the key existed, which is the golden fixture.
pub fn roundtrip_proxy_with_deny_test() {
  let denied =
    policy.SandboxPolicy(
      ..proxy_policy(),
      network: policy.NetworkProxy(
        allow: ["registry.npmjs.org", "*.github.com"],
        deny: ["evil.github.com"],
        proxy: "",
      ),
    )
  let assert Ok(bytes) = policy.encode(denied)
  assert policy.decode(bytes) == Ok(denied)
}

pub fn encoding_omits_an_empty_deny_list_test() {
  let assert Ok(plain) = policy.encode(proxy_policy())
  let assert Ok(stored) =
    simplifile.read_bits("../../protocol/msgpack-fixtures/sandbox_policy_1.bin")
  assert plain == stored
  let spelled =
    policy.SandboxPolicy(
      ..proxy_policy(),
      network: policy.NetworkProxy(
        allow: ["registry.npmjs.org", "*.github.com"],
        deny: [],
        proxy: "127.0.0.1:3128",
      ),
    )
  let assert Ok(same) = policy.encode(spelled)
  assert same == stored
}

// A proxy map that carries the optional deny key decodes with it, and
// the same map without the key is the policy with no denies.
pub fn decoding_proxy_with_deny_test() {
  let network = fn(
    deny_entries: List(#(msgpack.MsgPackValue, msgpack.MsgPackValue)),
  ) {
    msgpack.MapValue(
      list.flatten([
        [
          #(
            msgpack.StringValue("allow"),
            msgpack.ArrayValue([msgpack.StringValue("a.example")]),
          ),
          #(msgpack.StringValue("mode"), msgpack.StringValue("proxy")),
          #(msgpack.StringValue("proxy"), msgpack.StringValue("p")),
        ],
        deny_entries,
      ]),
    )
  }
  let assert Ok(decoded) =
    policy.decode(with_entry(
      "network",
      network([
        #(
          msgpack.StringValue("deny"),
          msgpack.ArrayValue([msgpack.StringValue("x.example")]),
        ),
      ]),
    ))
  assert decoded.network
    == policy.NetworkProxy(["a.example"], ["x.example"], "p")
  let assert Ok(undecoded) = policy.decode(with_entry("network", network([])))
  assert undecoded.network == policy.NetworkProxy(["a.example"], [], "p")
}

// A deny list that is not an array of strings is refused, and an unknown
// key beside it still is: the key is optional, the shape is not loose.
// The Go encoder writes an empty deny list as msgpack nil, which reads
// as no deny list, the same as an absent key.
pub fn decoding_a_nil_deny_list_test() {
  let assert Ok(decoded) =
    policy.decode(with_entry(
      "network",
      msgpack.MapValue([
        #(
          msgpack.StringValue("allow"),
          msgpack.ArrayValue([msgpack.StringValue("a.example")]),
        ),
        #(msgpack.StringValue("deny"), msgpack.NilValue),
        #(msgpack.StringValue("mode"), msgpack.StringValue("proxy")),
        #(msgpack.StringValue("proxy"), msgpack.StringValue("p")),
      ]),
    ))
  assert decoded.network == policy.NetworkProxy(["a.example"], [], "p")
}

// The proxy map's keys stand in alphabetical order, deny between allow and
// mode, wherever the decoder reads them.
pub fn proxy_keys_are_alphabetical_test() {
  let assert Ok(bytes) =
    policy.encode(
      policy.SandboxPolicy(
        ..proxy_policy(),
        network: policy.NetworkProxy(
          allow: ["registry.npmjs.org"],
          deny: ["evil.npmjs.org"],
          proxy: "p",
        ),
      ),
    )
  let assert Ok(msgpack.MapValue(root)) = msgpack.decode(bytes)
  let assert Ok(msgpack.MapValue(network)) =
    list.key_find(root, msgpack.StringValue("network"))
  let keys =
    list.filter_map(network, fn(entry) {
      case entry.0 {
        msgpack.StringValue(key) -> Ok(key)
        _ -> Error(Nil)
      }
    })
  assert keys == ["allow", "deny", "mode", "proxy"]
}

pub fn a_malformed_deny_list_is_refused_test() {
  let assert Error(_) =
    policy.decode(with_entry(
      "network",
      msgpack.MapValue([
        #(msgpack.StringValue("allow"), msgpack.ArrayValue([])),
        #(msgpack.StringValue("deny"), msgpack.StringValue("x.example")),
        #(msgpack.StringValue("mode"), msgpack.StringValue("proxy")),
        #(msgpack.StringValue("proxy"), msgpack.StringValue("p")),
      ]),
    ))
  let assert Error(_) =
    policy.decode(with_entry(
      "network",
      msgpack.MapValue([
        #(msgpack.StringValue("allow"), msgpack.ArrayValue([])),
        #(msgpack.StringValue("mode"), msgpack.StringValue("proxy")),
        #(msgpack.StringValue("proxy"), msgpack.StringValue("p")),
        #(msgpack.StringValue("denied"), msgpack.ArrayValue([])),
      ]),
    ))
}

pub fn golden_sandbox_policy_off_fixture_test() {
  let path = "../../protocol/msgpack-fixtures/sandbox_policy_2_network_off.bin"
  let assert Ok(bytes) = policy.encode(base())
  case simplifile.read_bits(path) {
    Ok(stored) -> {
      assert stored == bytes
      assert policy.decode(stored) == Ok(base())
    }
    Error(simplifile.Enoent) -> {
      let assert Ok(Nil) = simplifile.write_bits(path, bytes)
      Nil
    }
    Error(_) -> panic as "fixture directory unreadable"
  }
}

pub fn golden_sandbox_policy_loopback_fixture_test() {
  let path =
    "../../protocol/msgpack-fixtures/sandbox_policy_4_network_loopback.bin"
  let loopback = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  let assert Ok(bytes) = policy.encode(loopback)
  case simplifile.read_bits(path) {
    Ok(stored) -> {
      assert stored == bytes
      assert policy.decode(stored) == Ok(loopback)
    }
    Error(simplifile.Enoent) -> {
      let assert Ok(Nil) = simplifile.write_bits(path, bytes)
      Nil
    }
    Error(_) -> panic as "fixture directory unreadable"
  }
}

pub fn golden_sandbox_policy_mounts_fixture_test() {
  let path = "../../protocol/msgpack-fixtures/sandbox_policy_3_mounts.bin"
  let assert Ok(bytes) = policy.encode(mounted_policy())
  case simplifile.read_bits(path) {
    Ok(stored) -> {
      assert stored == bytes
      assert policy.decode(stored) == Ok(mounted_policy())
    }
    Error(simplifile.Enoent) -> {
      let assert Ok(Nil) = simplifile.write_bits(path, bytes)
      Nil
    }
    Error(_) -> panic as "fixture directory unreadable"
  }
}

// --- adversarial decoding (total, never crashes) ------------------------

fn encode_value(value: msgpack.MsgPackValue) -> BitArray {
  let assert Ok(bytes) = msgpack.encode(value)
  bytes
}

fn valid_entries() -> List(#(msgpack.MsgPackValue, msgpack.MsgPackValue)) {
  let assert Ok(bytes) = policy.encode(base())
  let assert Ok(msgpack.MapValue(entries)) = msgpack.decode(bytes)
  entries
}

fn without_key(key: String) -> BitArray {
  valid_entries()
  |> list.filter(fn(entry) { entry.0 != msgpack.StringValue(key) })
  |> msgpack.MapValue
  |> encode_value
}

fn with_entry(key: String, value: msgpack.MsgPackValue) -> BitArray {
  let replaced =
    valid_entries()
    |> list.map(fn(entry) {
      case entry.0 == msgpack.StringValue(key) {
        True -> #(entry.0, value)
        False -> entry
      }
    })
  let present =
    list.any(valid_entries(), fn(entry) { entry.0 == msgpack.StringValue(key) })
  case present {
    True -> encode_value(msgpack.MapValue(replaced))
    False ->
      encode_value(
        msgpack.MapValue(
          list.append(replaced, [#(msgpack.StringValue(key), value)]),
        ),
      )
  }
}

pub fn decode_rejects_adversarial_test() {
  let corpus = [
    #("random junk", <<0xde, 0xad, 0xbe, 0xef>>),
    #("truncated", <<0x81>>),
    #("not a map", encode_value(msgpack.IntValue(1))),
    #("missing v", without_key("v")),
    #("missing network", without_key("network")),
    #("missing limits", without_key("limits")),
    #("missing scratch", without_key("scratch")),
    #("v1, the version before mounts", with_entry("v", msgpack.IntValue(1))),
    #("wrong version", with_entry("v", msgpack.IntValue(3))),
    #("v as string", with_entry("v", msgpack.StringValue("2"))),
    #("missing mounts", without_key("mounts")),
    #(
      "mount with a relative path",
      with_entry("mounts", msgpack.ArrayValue([mount_entry("s", "ro", True)])),
    ),
    #(
      "mount with an empty path",
      with_entry("mounts", msgpack.ArrayValue([mount_entry("", "ro", True)])),
    ),
    #(
      "mount with an unknown access",
      with_entry("mounts", msgpack.ArrayValue([mount_entry("/s", "wr", True)])),
    ),
    #(
      "mount with an unknown key",
      with_entry(
        "mounts",
        msgpack.ArrayValue([
          msgpack.MapValue([
            #(msgpack.StringValue("access"), msgpack.StringValue("ro")),
            #(msgpack.StringValue("kind"), msgpack.StringValue("socket")),
            #(msgpack.StringValue("path"), msgpack.StringValue("/s")),
            #(msgpack.StringValue("required"), msgpack.BoolValue(True)),
          ]),
        ]),
      ),
    ),
    #(
      "mount missing required",
      with_entry(
        "mounts",
        msgpack.ArrayValue([
          msgpack.MapValue([
            #(msgpack.StringValue("access"), msgpack.StringValue("ro")),
            #(msgpack.StringValue("path"), msgpack.StringValue("/s")),
          ]),
        ]),
      ),
    ),
    #(
      "mount required as a string",
      with_entry(
        "mounts",
        msgpack.ArrayValue([
          msgpack.MapValue([
            #(msgpack.StringValue("access"), msgpack.StringValue("ro")),
            #(msgpack.StringValue("path"), msgpack.StringValue("/s")),
            #(msgpack.StringValue("required"), msgpack.StringValue("yes")),
          ]),
        ]),
      ),
    ),
    #("mounts as a map", with_entry("mounts", msgpack.MapValue([]))),
    #("unknown key", with_entry("sneaky", msgpack.BoolValue(True))),
    #(
      "loopback network with a stray key",
      with_entry(
        "network",
        msgpack.MapValue([
          #(msgpack.StringValue("allow"), msgpack.ArrayValue([])),
          #(msgpack.StringValue("mode"), msgpack.StringValue("loopback")),
        ]),
      ),
    ),
    #(
      "relative writable root",
      with_entry(
        "writable_roots",
        msgpack.ArrayValue([msgpack.StringValue("work")]),
      ),
    ),
    #(
      "non-string root",
      with_entry("writable_roots", msgpack.ArrayValue([msgpack.IntValue(1)])),
    ),
    #(
      "unknown network mode",
      with_entry(
        "network",
        msgpack.MapValue([
          #(msgpack.StringValue("mode"), msgpack.StringValue("wat")),
        ]),
      ),
    ),
    #(
      "off mode with proxy key",
      with_entry(
        "network",
        msgpack.MapValue([
          #(msgpack.StringValue("mode"), msgpack.StringValue("off")),
          #(msgpack.StringValue("proxy"), msgpack.StringValue("x")),
        ]),
      ),
    ),
    #(
      "proxy mode missing allow",
      with_entry(
        "network",
        msgpack.MapValue([
          #(msgpack.StringValue("mode"), msgpack.StringValue("proxy")),
          #(msgpack.StringValue("proxy"), msgpack.StringValue("x")),
        ]),
      ),
    ),
    #(
      "negative limit",
      with_entry(
        "limits",
        msgpack.MapValue([
          #(msgpack.StringValue("cpu_s"), msgpack.IntValue(-1)),
          #(msgpack.StringValue("wall_s"), msgpack.IntValue(0)),
          #(msgpack.StringValue("mem_bytes"), msgpack.IntValue(0)),
          #(msgpack.StringValue("pids"), msgpack.IntValue(0)),
          #(msgpack.StringValue("fsize_bytes"), msgpack.IntValue(0)),
          #(msgpack.StringValue("output_bytes"), msgpack.IntValue(0)),
        ]),
      ),
    ),
    #(
      "limit as float",
      with_entry(
        "limits",
        msgpack.MapValue([
          #(msgpack.StringValue("cpu_s"), msgpack.FloatValue(1.5)),
          #(msgpack.StringValue("wall_s"), msgpack.IntValue(0)),
          #(msgpack.StringValue("mem_bytes"), msgpack.IntValue(0)),
          #(msgpack.StringValue("pids"), msgpack.IntValue(0)),
          #(msgpack.StringValue("fsize_bytes"), msgpack.IntValue(0)),
          #(msgpack.StringValue("output_bytes"), msgpack.IntValue(0)),
        ]),
      ),
    ),
    #("scratch relative", with_entry("scratch", msgpack.StringValue("scratch"))),
    #("scratch empty", with_entry("scratch", msgpack.StringValue(""))),
  ]
  list.each(corpus, fn(item) {
    let #(name, bytes) = item
    case policy.decode(bytes) {
      Error(_report) -> Nil
      Ok(_) -> panic as { "adversarial input accepted: " <> name }
    }
  })
}

pub fn decode_accepts_nil_mounts_test() {
  let bytes = with_entry("mounts", msgpack.NilValue)
  let assert Ok(decoded) = policy.decode(bytes)
  assert decoded.mounts == []
}

pub fn decode_accepts_nil_arrays_test() {
  // The Go encoder writes nil slices as msgpack nil; our decoder maps
  // them to empty lists.
  let bytes = with_entry("env_allow", msgpack.NilValue)
  let assert Ok(decoded) = policy.decode(bytes)
  assert decoded.env_allow == []
}

// --- validate -----------------------------------------------------------

pub fn validate_accepts_default_test() {
  assert policy.validate(base()) == Ok(Nil)
}

pub fn validate_rejects_relative_path_test() {
  let bad = policy.SandboxPolicy(..base(), writable_roots: ["work"])
  assert policy.validate(bad) == Error(policy.RelativePath(path: "work"))
}

pub fn validate_rejects_relative_scratch_test() {
  let bad = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("x"))
  assert policy.validate(bad) == Error(policy.RelativePath(path: "x"))
}

pub fn validate_rejects_negative_limit_test() {
  let limits = policy.Limits(..base().limits, pids: -1)
  let bad = policy.SandboxPolicy(..base(), limits:)
  assert policy.validate(bad)
    == Error(policy.NegativeLimit(field: policy.Pids, value: -1))
}

// #59: a scratch of the literal host root grants Landlock read-write
// over the whole filesystem (Landlock has no deny rules to carve a hole
// back out of "/"), so it is refused here rather than reaching the
// mount layer at all.
pub fn validate_rejects_scratch_of_root_test() {
  let bad = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("/"))
  assert policy.validate(bad) == Error(policy.ScratchIsRoot)
}

// A scratch nested under root, however shallow, is an ordinary absolute
// path and stays accepted — only the literal root is refused.
pub fn validate_accepts_scratch_under_root_test() {
  let ok = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("/x"))
  assert policy.validate(ok) == Ok(Nil)
}

// A mount under a protected entry cannot be carried out at all: on Linux
// the mask installs a read-only tmpfs over the region and the bind onto
// it makes bubblewrap exit 1 saying only "Read-only file system", the
// anonymous failure of issue #60. Refusing the pair here means neither
// emitter has to decide what to do with it.
pub fn validate_rejects_a_mount_under_a_protected_entry_test() {
  let bad =
    policy.SandboxPolicy(..base(), protected: ["/work/.git"], mounts: [
      policy.Mount(
        path: "/work/.git/cap/s",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad)
    == Error(policy.MountOverlapsProtected(
      mount: "/work/.git/cap/s",
      protected: "/work/.git",
    ))
}

// The other direction is where the two platforms disagreed. A mount
// covering a protected file is emitted after the mask on Linux and
// re-exposes it, while Darwin's trailing deny keeps it shut, so the same
// document enforced two different policies. Refusing it is what makes the
// argv order safe to state as a property.
pub fn validate_rejects_a_mount_covering_a_protected_entry_test() {
  let bad =
    policy.SandboxPolicy(
      ..base(),
      protected: ["/home/o/.loom/owner.token"],
      mounts: [
        policy.Mount(
          path: "/home/o/.loom",
          access: policy.MountReadWrite,
          requirement: policy.MountRequired,
        ),
      ],
    )
  assert policy.validate(bad)
    == Error(policy.MountOverlapsProtected(
      mount: "/home/o/.loom",
      protected: "/home/o/.loom/owner.token",
    ))
}

// One region, one entry. `meet_mounts` reads a path's access out of the
// entry it finds for that path, so a repeated path is a policy with two
// answers; refusing it is what makes the single lookup exact.
pub fn validate_rejects_a_duplicate_mount_path_test() {
  let bad =
    policy.SandboxPolicy(..base(), mounts: [
      policy.Mount(
        path: "/srv/a",
        access: policy.MountReadWrite,
        requirement: policy.MountRequired,
      ),
      policy.Mount(
        path: "/srv/a",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad) == Error(policy.DuplicateMount(path: "/srv/a"))
}

// The duplicate wearing a different spelling. Nothing on either side of
// the wire canonicalizes a mount path, so "/srv/a/" and "/srv/a" would
// compose as two entries here and bind one region in the helper.
pub fn validate_rejects_a_trailing_slash_in_a_mount_path_test() {
  let bad =
    policy.SandboxPolicy(..base(), mounts: [
      policy.Mount(
        path: "/srv/a/",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad)
    == Error(policy.MountPathTrailingSlash(path: "/srv/a/"))
}

// A ".." segment is the same hazard against the protected check rather
// than against another mount: the comparison is by component and nothing
// resolves the path first, so the entry would claim one region and bind
// another.
pub fn validate_rejects_a_parent_segment_in_a_mount_path_test() {
  let bad =
    policy.SandboxPolicy(..base(), mounts: [
      policy.Mount(
        path: "/srv/a/../b",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad)
    == Error(policy.MountPathParentSegment(path: "/srv/a/../b"))
}

// A mount beside a protected entry, sharing only a textual prefix, is
// not an overlap. The check asks the same component-wise question
// `policy.covers` asks everywhere else.
pub fn validate_accepts_a_mount_beside_a_protected_entry_test() {
  let ok =
    policy.SandboxPolicy(..base(), protected: ["/work/.git"], mounts: [
      policy.Mount(
        path: "/work/.gitx",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(ok) == Ok(Nil)
}

// protocol-change/057. Every explicit mount is emitted after every grant,
// so a read-only mount of an ancestor of the workspace lands on top of the
// workspace's writable bind: the jail starts, the mount layer reports
// itself applied, and every write fails with EROFS. Darwin keeps the
// root writable from the same document, which is why it is refused
// rather than resolved.
pub fn validate_rejects_a_read_only_mount_above_a_writable_root_test() {
  let bad =
    policy.SandboxPolicy(..base(), writable_roots: ["/home/o/work"], mounts: [
      policy.Mount(
        path: "/home/o",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad)
    == Error(policy.MountShadowsWritableRoot(
      mount: "/home/o",
      writable_root: "/home/o/work",
    ))
}

// The shape that was measured: a toolchain prefix derived as `/` from a
// symlinked binary under `/bin`. `/` covers every writable root there is,
// and binds the host's `/proc` and `/dev` back over the fresh ones too.
pub fn validate_rejects_a_read_only_mount_of_the_root_test() {
  let bad =
    policy.SandboxPolicy(..base(), mounts: [
      policy.Mount(
        path: "/",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad)
    == Error(policy.MountShadowsWritableRoot(mount: "/", writable_root: "/work"))
}

// "At" as well as "above": a read-only mount naming the writable root
// itself replaces its bind exactly as an ancestor's would.
pub fn validate_rejects_a_read_only_mount_at_a_writable_root_test() {
  let bad =
    policy.SandboxPolicy(..base(), mounts: [
      policy.Mount(
        path: "/work",
        access: policy.MountReadOnly,
        requirement: policy.MountOptional,
      ),
    ])
  assert policy.validate(bad)
    == Error(policy.MountShadowsWritableRoot(
      mount: "/work",
      writable_root: "/work",
    ))
}

// The two directions the rule leaves alone. A read-only mount *under* the
// workspace narrows a subtree the policy named on purpose — a build seed
// inside a checkout — and both platforms honour it the same way. A
// read-write mount above the workspace leaves it writable. And a sibling
// sharing only a textual prefix is not an ancestor.
pub fn validate_accepts_the_mounts_that_shadow_no_writable_root_test() {
  let ok =
    policy.SandboxPolicy(
      ..base(),
      writable_roots: ["/work", "/srv/out"],
      mounts: [
        policy.Mount(
          path: "/work/build/codemode-seed",
          access: policy.MountReadOnly,
          requirement: policy.MountRequired,
        ),
        policy.Mount(
          path: "/srv",
          access: policy.MountReadWrite,
          requirement: policy.MountRequired,
        ),
        policy.Mount(
          path: "/wor",
          access: policy.MountReadOnly,
          requirement: policy.MountRequired,
        ),
      ],
    )
  assert policy.validate(ok) == Ok(Nil)
}

// The broker validates the *composed* policy, and composition is where a
// clean base can still meet the shape: a grant adds a writable root under
// a region the base mounts read-only. Refusing it at dispatch is what
// keeps the escalation honest — the approval would otherwise grant a
// write the jail silently cannot make.
pub fn a_granted_writable_root_under_a_read_only_mount_fails_validation_test() {
  let seed =
    policy.Mount(
      path: "/opt/seed",
      access: policy.MountReadOnly,
      requirement: policy.MountRequired,
    )
  let base = policy.SandboxPolicy(..base(), mounts: [seed])
  assert policy.validate(base) == Ok(Nil)
  let #(composed, _) =
    policy.compose(base, base, [policy.GrantWritableRoot(path: "/opt/seed/out")])
  assert policy.validate(composed)
    == Error(policy.MountShadowsWritableRoot(
      mount: "/opt/seed",
      writable_root: "/opt/seed/out",
    ))
}

// --- unenforceable narrowing --------------------------------------------

pub fn narrow_unenforceable_leaves_proxy_alone_test() {
  // The helper enforces proxy mode, so nothing is downgraded and no
  // narrowing is reported: the policy reaches dispatch as requested.
  let wanted =
    policy.NetworkProxy(
      allow: ["registry.npmjs.org"],
      deny: ["evil.npmjs.org"],
      proxy: "127.0.0.1:3128",
    )
  let asking = policy.SandboxPolicy(..base(), network: wanted)
  assert policy.narrow_unenforceable(asking) == #(asking, [])
}

pub fn narrow_unenforceable_leaves_off_alone_test() {
  assert policy.narrow_unenforceable(base()) == #(base(), [])
}

pub fn narrow_unenforceable_leaves_full_alone_test() {
  let full = policy.SandboxPolicy(..base(), network: policy.NetworkFull)
  assert policy.narrow_unenforceable(full) == #(full, [])
}

pub fn narrow_unenforceable_leaves_loopback_alone_test() {
  let loopback = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  assert policy.narrow_unenforceable(loopback) == #(loopback, [])
}

// --- composition tables -------------------------------------------------

pub fn compose_identical_no_narrowing_test() {
  assert policy.compose(base: base(), requirements: base(), grants: [])
    == #(base(), [])
}

pub fn compose_narrower_requirements_win_test() {
  let requirements =
    policy.SandboxPolicy(
      ..base(),
      writable_roots: ["/work/sub"],
      network: policy.NetworkOff,
    )
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements:, grants: [])
  // Prefix-aware coverage: /work covers /work/sub, and the narrower
  // request is exactly what runs.
  assert composed.writable_roots == ["/work/sub"]
  assert narrowings == []
}

pub fn compose_uncovered_root_narrowed_test() {
  let requirements = policy.SandboxPolicy(..base(), writable_roots: ["/etc"])
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements:, grants: [])
  assert composed.writable_roots == []
  assert narrowings == [policy.NarrowedWritableRoot(path: "/etc")]
  // The wanted grants are exactly the diff an approval would apply.
  assert policy.wanted_grants(narrowings)
    == [policy.GrantWritableRoot(path: "/etc")]
}

pub fn compose_grant_restores_root_test() {
  let requirements = policy.SandboxPolicy(..base(), writable_roots: ["/etc"])
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements:, grants: [
      policy.GrantWritableRoot(path: "/etc"),
    ])
  assert list.contains(composed.writable_roots, "/etc")
  assert narrowings == []
}

pub fn compose_network_meet_test() {
  // Off wins over everything.
  let wants_full = policy.SandboxPolicy(..base(), network: policy.NetworkFull)
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements: wants_full, grants: [])
  assert composed.network == policy.NetworkOff
  assert narrowings
    == [
      policy.NarrowedNetwork(
        wanted: policy.NetworkFull,
        granted: policy.NetworkOff,
      ),
    ]
}

pub fn compose_proxy_intersection_test() {
  let proxy_base =
    policy.SandboxPolicy(
      ..base(),
      network: policy.NetworkProxy(
        allow: ["a.example", "b.example"],
        deny: ["x.example"],
        proxy: "p",
      ),
    )
  let requirements =
    policy.SandboxPolicy(
      ..base(),
      network: policy.NetworkProxy(
        allow: ["b.example", "c.example"],
        deny: ["x.example", "y.example"],
        proxy: "rogue",
      ),
    )
  let #(composed, narrowings) =
    policy.compose(base: proxy_base, requirements:, grants: [])
  // Intersection of allowlists, the union of deny lists, and the
  // harness-owned proxy address wins.
  assert composed.network
    == policy.NetworkProxy(
      allow: ["b.example"],
      deny: ["x.example", "y.example"],
      proxy: "p",
    )
  // c.example was wanted and not granted.
  assert narrowings
    == [
      policy.NarrowedNetwork(
        wanted: requirements.network,
        granted: composed.network,
      ),
    ]
}

pub fn compose_grant_widens_network_test() {
  let wants_proxy =
    policy.SandboxPolicy(
      ..base(),
      network: policy.NetworkProxy(allow: ["r.example"], deny: [], proxy: "p"),
    )
  let grant =
    policy.GrantNetwork(policy.NetworkProxy(
      allow: ["r.example"],
      deny: [],
      proxy: "p",
    ))
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements: wants_proxy, grants: [grant])
  assert composed.network
    == policy.NetworkProxy(allow: ["r.example"], deny: [], proxy: "p")
  assert narrowings == []
}

// A grant widens a proxy policy: allow lists are united, a deny glob
// stays held unless the other side allows that exact glob, and an
// unconfigured proxy address takes the grant's.
pub fn compose_grant_widens_a_proxy_policy_test() {
  let current =
    policy.NetworkProxy(
      allow: ["a.example"],
      deny: ["x.example", "y.example"],
      proxy: "",
    )
  let granted =
    policy.NetworkProxy(
      allow: ["a.example", "b.example"],
      deny: ["y.example", "z.example"],
      proxy: "p",
    )
  let asking = policy.SandboxPolicy(..base(), network: current)
  let #(composed, _) =
    policy.compose(base: asking, requirements: asking, grants: [
      policy.GrantNetwork(granted),
    ])
  assert composed.network
    == policy.NetworkProxy(
      allow: ["a.example", "b.example"],
      deny: ["x.example", "y.example", "z.example"],
      proxy: "p",
    )
}

// Approving a grant for one host must not drop the base's deny list. The
// deny lists used to be intersected, so a grant with no denies erased
// every base deny and admitted a host neither side permitted.
pub fn a_grant_keeps_the_base_denies_test() {
  let base_policy =
    policy.SandboxPolicy(
      ..base(),
      network: policy.NetworkProxy(
        allow: ["*"],
        deny: ["payroll.corp.com"],
        proxy: "",
      ),
    )
  let grant =
    policy.GrantNetwork(policy.NetworkProxy(
      allow: ["registry.npmjs.org"],
      deny: [],
      proxy: "",
    ))
  let #(composed, narrowings) =
    policy.compose(base: base_policy, requirements: base_policy, grants: [grant])
  assert composed.network
    == policy.NetworkProxy(
      allow: ["*", "registry.npmjs.org"],
      deny: ["payroll.corp.com"],
      proxy: "",
    )
  assert narrowings == []
}

// The exception: a grant that names the exact denied host in its allow
// list opens that host, and nothing else.
pub fn a_grant_opens_a_host_it_names_exactly_test() {
  let base_policy =
    policy.SandboxPolicy(
      ..base(),
      network: policy.NetworkProxy(
        allow: ["*.corp.com"],
        deny: ["payroll.corp.com"],
        proxy: "",
      ),
    )
  let grant =
    policy.GrantNetwork(policy.NetworkProxy(
      allow: ["payroll.corp.com"],
      deny: [],
      proxy: "",
    ))
  let #(composed, _) =
    policy.compose(base: base_policy, requirements: base_policy, grants: [grant])
  assert composed.network
    == policy.NetworkProxy(
      allow: ["*.corp.com", "payroll.corp.com"],
      deny: [],
      proxy: "",
    )
}

// A meet never hands out what either side refused: a host the tool allows
// but the base does not is outside the meet, and both sides' denies are
// kept, so a host the base denies stays denied whatever the tool asks for.
pub fn meet_network_keeps_every_refusal_test() {
  // The tool asks for the base's lists and one deny of its own, as a
  // caller that repeats the base policy and adds a refusal does.
  let base_network =
    policy.NetworkProxy(
      allow: ["a.example", "b.example"],
      deny: ["x.example"],
      proxy: "p",
    )
  let asking =
    policy.NetworkProxy(
      allow: ["a.example", "b.example"],
      deny: ["x.example", "b.example"],
      proxy: "rogue",
    )
  let policy_with = fn(network) {
    policy.SandboxPolicy(..base(), network: network)
  }
  let #(composed, _) =
    policy.compose(
      base: policy_with(base_network),
      requirements: policy_with(asking),
      grants: [],
    )
  // b.example is allowed by both and denied by the tool; x.example is
  // denied by the base. Both refusals survive the meet.
  assert composed.network
    == policy.NetworkProxy(
      allow: ["a.example", "b.example"],
      deny: ["x.example", "b.example"],
      proxy: "p",
    )
}

pub fn compose_limits_meet_and_join_test() {
  let requirements =
    policy.SandboxPolicy(
      ..base(),
      limits: policy.Limits(
        ..base().limits,
        // Wants more CPU than the base allows...
        cpu_s: 900,
        // ...and unlimited wall time.
        wall_s: 0,
      ),
    )
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements:, grants: [])
  // Most restrictive wins: base's 300s CPU and 600s wall.
  assert composed.limits.cpu_s == 300
  assert composed.limits.wall_s == 600
  assert list.contains(
    narrowings,
    policy.NarrowedLimit(field: policy.CpuSeconds, wanted: 900, granted: 300),
  )
  assert list.contains(
    narrowings,
    policy.NarrowedLimit(field: policy.WallSeconds, wanted: 0, granted: 600),
  )
  // A grant raises exactly the granted field.
  let #(widened, remaining) =
    policy.compose(base: base(), requirements:, grants: [
      policy.GrantLimit(field: policy.CpuSeconds, value: 900),
    ])
  assert widened.limits.cpu_s == 900
  assert remaining
    == [
      policy.NarrowedLimit(field: policy.WallSeconds, wanted: 0, granted: 600),
    ]
}

pub fn compose_protected_union_test() {
  let requirements = policy.SandboxPolicy(..base(), protected: ["/work/.git"])
  let with_protected = policy.SandboxPolicy(..base(), protected: ["/work/.env"])
  let #(composed, narrowings) =
    policy.compose(base: with_protected, requirements:, grants: [])
  // Protections accumulate from both sides and are never a narrowing.
  assert composed.protected == ["/work/.env", "/work/.git"]
  assert narrowings == []
}

pub fn compose_env_intersection_test() {
  let requirements =
    policy.SandboxPolicy(..base(), env_allow: ["PATH", "SECRET"])
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements:, grants: [])
  assert composed.env_allow == ["PATH"]
  assert narrowings == [policy.NarrowedEnv(name: "SECRET")]
  // Granted explicitly, the variable appears.
  let #(widened, remaining) =
    policy.compose(base: base(), requirements:, grants: [
      policy.GrantEnv("SECRET"),
    ])
  assert list.contains(widened.env_allow, "SECRET")
  assert remaining == []
}

pub fn compose_scratch_conflict_collapses_to_tmpfs_test() {
  let requirements =
    policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("/work/.s"))
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements:, grants: [])
  assert composed.scratch == policy.ScratchTmpfs
  assert narrowings
    == [policy.NarrowedScratch(wanted: policy.ScratchPath("/work/.s"))]
  let #(widened, remaining) =
    policy.compose(base: base(), requirements:, grants: [
      policy.GrantScratch(policy.ScratchPath("/work/.s")),
    ])
  assert widened.scratch == policy.ScratchPath("/work/.s")
  assert remaining == []
}

pub fn compose_without_grants_never_widens_test() {
  // Whatever a tool asks for, absent grants the result allows no more
  // than the base: a coarse property over a few hostile requirements.
  let hostile = [
    policy.SandboxPolicy(
      ..base(),
      writable_roots: ["/", "/etc", "/home"],
      network: policy.NetworkFull,
      env_allow: ["AWS_SECRET_ACCESS_KEY"],
    ),
    policy.SandboxPolicy(
      ..base(),
      readable_roots: ["/etc/shadow"],
      limits: policy.Limits(
        cpu_s: 0,
        wall_s: 0,
        mem_bytes: 0,
        pids: 0,
        fsize_bytes: 0,
        output_bytes: 0,
      ),
    ),
  ]
  list.each(hostile, fn(requirements) {
    let #(composed, _) = policy.compose(base: base(), requirements:, grants: [])
    list.each(composed.writable_roots, fn(root) {
      assert root == "/work" || starts_with_work(root)
    })
    assert composed.network == policy.NetworkOff
    assert composed.limits.cpu_s <= 300
    assert composed.limits.wall_s <= 600
    assert !list.contains(composed.env_allow, "AWS_SECRET_ACCESS_KEY")
  })
}

fn starts_with_work(path: String) -> Bool {
  case path {
    "/work/" <> _ -> True
    _ -> False
  }
}

// --- the shared coverage predicate ------------------------------------------
//
// `covers` is one function with three call sites in three packages —
// composition here, the jail's reachability checks in `codemode/launch`,
// and the harness-side protected-path refusal in `tools/fs`. It used to
// be three textual copies, which is three places a fix could land in
// two of. Pinned at its own home so the property is asserted about the
// predicate rather than inferred from whichever caller happens to have a
// test.

pub fn covers_matches_a_path_by_component_never_by_prefix_test() {
  // The whole point of the predicate. `/workspace` merely shares a
  // textual prefix with `/work`; a plain `starts_with` would put it
  // inside a root that does not contain it, and — read through
  // `tools/fs` — would refuse a write to `.gitx/notes` as though it were
  // under `.git`.
  assert policy.covers(root: "/work", path: "/work")
  assert policy.covers(root: "/work", path: "/work/sub")
  assert policy.covers(root: "/work", path: "/work/sub/deeper.txt")
  assert !policy.covers(root: "/work", path: "/workspace")
  assert !policy.covers(root: "/work", path: "/workspace/sub")
  assert !policy.covers(root: "/work", path: "/other")
  assert !policy.covers(root: "/work/.git", path: "/work/.gitx/notes")
}

pub fn covers_treats_the_filesystem_root_as_covering_everything_test() {
  assert policy.covers(root: "/", path: "/")
  assert policy.covers(root: "/", path: "/anything/at/all")
}

pub fn covers_is_not_symmetric_test() {
  // A root covers what is under it and not the other way round: a
  // reversed argument order is a real bug and this is what catches it.
  assert policy.covers(root: "/work", path: "/work/sub")
  assert !policy.covers(root: "/work/sub", path: "/work")
}

pub fn covers_is_byte_exact_test() {
  // Stated rather than assumed: the enforced target is Linux, where the
  // kernel that applies the same boundary is byte-exact too. A case fold
  // here would make this predicate and the jail disagree.
  assert !policy.covers(root: "/work", path: "/WORK/x")
}

pub fn limit_field_name_is_the_wire_spelling_test() {
  assert policy.limit_field_name(policy.CpuSeconds) == "cpu_s"
  assert policy.limit_field_name(policy.WallSeconds) == "wall_s"
  assert policy.limit_field_name(policy.MemBytes) == "mem_bytes"
  assert policy.limit_field_name(policy.Pids) == "pids"
  assert policy.limit_field_name(policy.FsizeBytes) == "fsize_bytes"
  assert policy.limit_field_name(policy.OutputBytes) == "output_bytes"
}

// --- the mount lattice ------------------------------------------------------
//
// Composition over `mounts` is a meet on access and a join on requirement,
// intersected by path. The three algebraic laws below are what make
// "most-restrictive-wins" a claim about the value rather than about the
// order the broker happened to compose in, so they are checked
// exhaustively over a small alphabet rather than on a couple of examples.

// Every mount over two paths, both accesses and both requirements: the
// alphabet the exhaustive laws below range over.
fn mount_alphabet() -> List(policy.Mount) {
  let paths = ["/a", "/b"]
  let accesses = [policy.MountReadOnly, policy.MountReadWrite]
  let requirements = [policy.MountRequired, policy.MountOptional]
  list.flat_map(paths, fn(path) {
    list.flat_map(accesses, fn(access) {
      list.map(requirements, fn(requirement) {
        policy.Mount(path:, access:, requirement:)
      })
    })
  })
}

// Every mount list of length zero or one over that alphabet, plus the two
// two-element lists that name both paths. Longer lists add no case: the
// meet works one path at a time, so two paths already exercise every
// interaction between entries.
//
// A pair naming one path twice is excluded because `validate` refuses it
// (`validate_rejects_a_duplicate_mount_path_test`), so it is not a list
// the composition laws are claimed about. The exclusion is a validity
// condition rather than a gap in the alphabet.
fn mount_lists() -> List(List(policy.Mount)) {
  let singles = list.map(mount_alphabet(), fn(mount) { [mount] })
  let pairs =
    list.flat_map(mount_alphabet(), fn(left) {
      mount_alphabet()
      |> list.filter(fn(right) { right.path != left.path })
      |> list.map(fn(right) { [left, right] })
    })
  list.flatten([[[]], singles, pairs])
}

fn with_mounts(mounts: List(policy.Mount)) -> policy.SandboxPolicy {
  policy.SandboxPolicy(..base(), mounts:)
}

// Composition sorts nothing, so two runs that agree as sets can disagree
// as lists. The laws are about which mounts survive and at what access, so
// they compare by membership.
fn same_mounts(left: List(policy.Mount), right: List(policy.Mount)) -> Bool {
  list.length(left) == list.length(right)
  && list.all(left, fn(mount) { list.contains(right, mount) })
}

fn composed_mounts(
  base_mounts: List(policy.Mount),
  requested: List(policy.Mount),
) -> List(policy.Mount) {
  let #(composed, _) =
    policy.compose(
      base: with_mounts(base_mounts),
      requirements: with_mounts(requested),
      grants: [],
    )
  composed.mounts
}

pub fn mount_composition_is_commutative_test() {
  list.each(mount_lists(), fn(left) {
    list.each(mount_lists(), fn(right) {
      assert same_mounts(
        composed_mounts(left, right),
        composed_mounts(right, left),
      )
    })
  })
}

pub fn mount_composition_is_associative_test() {
  list.each(mount_lists(), fn(a) {
    list.each(mount_lists(), fn(b) {
      list.each(mount_lists(), fn(c) {
        let left = composed_mounts(composed_mounts(a, b), c)
        let right = composed_mounts(a, composed_mounts(b, c))
        assert same_mounts(left, right)
      })
    })
  })
}

pub fn mount_composition_is_idempotent_test() {
  list.each(mount_lists(), fn(mounts) {
    assert same_mounts(composed_mounts(mounts, mounts), mounts)
  })
}

// Absorption in the form that matters here: the workspace default carries
// no mounts, so composing against it can only ever produce none. A tool
// cannot introduce a bind the session base never granted, which is the
// property that lets `protocol-change/004` do without a `GrantMount`.
pub fn workspace_default_absorbs_every_requested_mount_test() {
  assert policy.workspace_default("/work").mounts == []
  list.each(mount_lists(), fn(mounts) {
    assert composed_mounts([], mounts) == []
    assert composed_mounts(mounts, []) == []
  })
}

pub fn a_mount_the_base_lacks_is_a_narrowing_with_no_grant_test() {
  let wanted =
    policy.Mount(
      path: "/run/loom/cap.sock",
      access: policy.MountReadOnly,
      requirement: policy.MountRequired,
    )
  let #(composed, narrowings) =
    policy.compose(
      base: base(),
      requirements: with_mounts([wanted]),
      grants: [],
    )
  assert composed.mounts == []
  assert narrowings == [policy.NarrowedMount(wanted:)]

  // No `GrantMount` exists, so the escalation carries nothing that would
  // widen this. The refusal is in-band and final for the session.
  assert policy.wanted_grants(narrowings) == []
}

pub fn a_read_write_request_is_not_satisfied_by_a_read_only_base_test() {
  let base_mount =
    policy.Mount(
      path: "/work/.blobs",
      access: policy.MountReadOnly,
      requirement: policy.MountOptional,
    )
  let wanted = policy.Mount(..base_mount, access: policy.MountReadWrite)
  let #(composed, narrowings) =
    policy.compose(
      base: with_mounts([base_mount]),
      requirements: with_mounts([wanted]),
      grants: [],
    )
  assert composed.mounts == [base_mount]
  assert narrowings == [policy.NarrowedMount(wanted:)]
}

// A required mount survives composition with an optional one, because
// `MountRequired` asks the helper to fail closed on a missing source and
// that is not a privilege composition may drop.
pub fn a_required_mount_survives_an_optional_one_test() {
  let path = "/run/loom/cap.sock"
  let required =
    policy.Mount(
      path:,
      access: policy.MountReadWrite,
      requirement: policy.MountRequired,
    )
  let optional = policy.Mount(..required, requirement: policy.MountOptional)
  assert composed_mounts([required], [optional])
    == [policy.Mount(..optional, requirement: policy.MountRequired)]
}

pub fn validate_rejects_a_relative_mount_test() {
  let bad =
    with_mounts([
      policy.Mount(
        path: "work/.blobs",
        access: policy.MountReadOnly,
        requirement: policy.MountOptional,
      ),
    ])
  assert policy.validate(bad) == Error(policy.RelativePath("work/.blobs"))
}

pub fn validate_rejects_an_empty_mount_path_test() {
  let bad =
    with_mounts([
      policy.Mount(
        path: "",
        access: policy.MountReadOnly,
        requirement: policy.MountOptional,
      ),
    ])
  assert policy.validate(bad) == Error(policy.RelativePath(""))
}

// --- session leases -----------------------------------------------------

// A lease's own requirements: the same reach as the base, and no time or
// output limit of its own. This is what an extension host or a language
// server asks for, and the zeros in it are the ones that must not narrow.
fn unlimited_requirements() -> policy.SandboxPolicy {
  policy.SandboxPolicy(
    ..base(),
    limits: policy.Limits(..base().limits, cpu_s: 0, wall_s: 0, output_bytes: 0),
  )
}

pub fn session_lease_composes_with_unlimited_requirements_test() {
  let lease = policy.session_lease(base(), policy.OutputIsWire)
  let #(composed, narrowings) =
    policy.compose(
      base: lease,
      requirements: unlimited_requirements(),
      grants: [],
    )

  // Zero met with zero stays zero, and nothing is reported short, so a
  // clearance under `RefuseNarrowed` lets the lease through.
  assert composed.limits.cpu_s == 0
  assert composed.limits.wall_s == 0
  assert composed.limits.output_bytes == 0
  assert narrowings == []
}

pub fn ordinary_base_narrows_unlimited_requirements_test() {
  let #(composed, narrowings) =
    policy.compose(
      base: base(),
      requirements: unlimited_requirements(),
      grants: [],
    )

  // The reason the lease shape exists: zeros asked for in the
  // requirements alone take the base's numbers and are each a narrowing.
  assert composed.limits.cpu_s == 300
  assert composed.limits.wall_s == 600
  assert narrowings
    == [
      policy.NarrowedLimit(field: policy.CpuSeconds, wanted: 0, granted: 300),
      policy.NarrowedLimit(field: policy.WallSeconds, wanted: 0, granted: 600),
      policy.NarrowedLimit(
        field: policy.OutputBytes,
        wanted: 0,
        granted: 4_194_304,
      ),
    ]
}

pub fn session_lease_output_choice_test() {
  let log = policy.session_lease(base(), policy.OutputIsLog)
  let wire = policy.session_lease(base(), policy.OutputIsWire)

  // A log keeps the base's per-stream cap; a wire has none.
  assert log.limits.output_bytes == base().limits.output_bytes
  assert wire.limits.output_bytes == 0

  // Either way the time limits are cleared and nothing else moves.
  assert log.limits.cpu_s == 0
  assert log.limits.wall_s == 0
  assert wire.limits.cpu_s == 0
  assert wire.limits.wall_s == 0
}

pub fn session_lease_leaves_memory_and_processes_alone_test() {
  let lease = policy.session_lease(proxy_policy(), policy.OutputIsWire)

  // Memory, processes and file size still bound a lease exactly as they
  // bound any execution, and the rest of the policy passes through.
  assert lease.limits.mem_bytes == proxy_policy().limits.mem_bytes
  assert lease.limits.pids == proxy_policy().limits.pids
  assert lease.limits.fsize_bytes == proxy_policy().limits.fsize_bytes
  assert policy.SandboxPolicy(..lease, limits: proxy_policy().limits)
    == proxy_policy()
}

// --- the network lattice: Off < Loopback < Proxy < Full --------------------

fn lattice_modes() -> List(policy.NetworkPolicy) {
  [
    policy.NetworkOff,
    policy.NetworkLoopback,
    policy.NetworkProxy(allow: ["r.example"], deny: [], proxy: "p"),
    policy.NetworkFull,
  ]
}

fn rank(network: policy.NetworkPolicy) -> Int {
  case network {
    policy.NetworkOff -> 0
    policy.NetworkLoopback -> 1
    policy.NetworkProxy(..) -> 2
    policy.NetworkFull -> 3
  }
}

// Meet through `compose`: with no grants, the composed network is the meet
// of base and requirements, and a narrowing is reported exactly when the
// requirement ranks above what was granted (`network_exceeds`). Every
// ordered pair of the four modes is checked, so every pair that includes
// loopback is.
pub fn lattice_meet_and_exceeds_for_every_pair_test() {
  list.each(lattice_modes(), fn(a) {
    list.each(lattice_modes(), fn(b) {
      let #(composed, narrowings) =
        policy.compose(
          base: policy.SandboxPolicy(..base(), network: a),
          requirements: policy.SandboxPolicy(..base(), network: b),
          grants: [],
        )
      case a, b {
        // Loopback and proxy are incomparable, so their meet is off.
        policy.NetworkLoopback, policy.NetworkProxy(..)
        | policy.NetworkProxy(..), policy.NetworkLoopback
        -> {
          assert composed.network == policy.NetworkOff
          assert !list.is_empty(narrowings)
        }
        _, _ -> {
          assert rank(composed.network) == int.min(rank(a), rank(b))
          assert list.is_empty(narrowings) == { rank(b) <= rank(a) }
        }
      }
    })
  })
}

// Join through a grant: with base and requirements equal to `a`, granting
// `b` widens the composed network to the join, which is the higher rank.
pub fn lattice_join_for_every_pair_test() {
  list.each(lattice_modes(), fn(a) {
    list.each(lattice_modes(), fn(b) {
      let asking = policy.SandboxPolicy(..base(), network: a)
      let #(composed, _) =
        policy.compose(base: asking, requirements: asking, grants: [
          policy.GrantNetwork(b),
        ])
      assert rank(composed.network) == int.max(rank(a), rank(b))
    })
  })
}

pub fn loopback_is_narrowed_to_off_by_an_off_base_test() {
  let wants = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  let #(composed, narrowings) =
    policy.compose(base: base(), requirements: wants, grants: [])
  assert composed.network == policy.NetworkOff
  assert policy.wanted_grants(narrowings)
    == [policy.GrantNetwork(policy.NetworkLoopback)]
}

// A loopback requirement exceeds a proxy grant: a host allowlist does not
// bound loopback, and the approval ceiling refuses it under one as well.
// The grant widens the composed network to proxy, and the requirement is
// still reported as exceeding what was granted.
pub fn loopback_exceeds_a_proxy_grant_test() {
  let wants = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  let proxy = policy.NetworkProxy(allow: ["r.example"], deny: [], proxy: "p")
  let #(composed, narrowings) =
    policy.compose(base: wants, requirements: wants, grants: [
      policy.GrantNetwork(proxy),
    ])
  assert composed.network == proxy
  assert narrowings
    == [policy.NarrowedNetwork(wanted: policy.NetworkLoopback, granted: proxy)]
}

// Proxy against proxy, through `compose` with no grant: the meet
// keeps the allow entries both sides list and every deny entry either
// side lists, and the requirement is reported as exceeding what it got
// exactly when the grant refuses a host the requirement admits. Lists
// are compared as exact strings, so the comparison is cautious.
pub fn proxy_exceeds_proxy_by_allow_and_deny_test() {
  // Whether the base narrows the requirement's network.
  let exceeds = fn(
    wanted: #(List(String), List(String)),
    granted: #(List(String), List(String)),
  ) {
    let proxy = fn(lists: #(List(String), List(String))) {
      policy.NetworkProxy(lists.0, lists.1, "p")
    }
    let #(_, narrowings) =
      policy.compose(
        base: policy.SandboxPolicy(..base(), network: proxy(granted)),
        requirements: policy.SandboxPolicy(..base(), network: proxy(wanted)),
        grants: [],
      )
    !list.is_empty(narrowings)
  }

  // The same lists reach the same hosts.
  assert !exceeds(
    #(["a.example", "b.example"], []),
    #(["a.example", "b.example"], []),
  )
  assert !exceeds(
    #(["a.example"], ["x.example"]),
    #(["a.example"], ["x.example"]),
  )

  // An allow entry the base does not list is reach the requirement wants
  // and did not get.
  assert exceeds(#(["a.example", "b.example"], []), #(["a.example"], []))
  assert exceeds(#(["*"], []), #(["a.example"], []))

  // A host the base denies out from under a matching allow is refused
  // there, however the requirement spells its own deny.
  assert exceeds(#(["a.example"], []), #(["a.example"], ["a.example"]))
  assert exceeds(#(["*.example"], []), #(["*.example"], ["evil.example"]))

  // A longer wanted deny reaches less and is never an excess.
  assert !exceeds(
    #(["a.example", "b.example"], ["b.example"]),
    #(["a.example", "b.example"], []),
  )
}

pub fn loopback_does_not_exceed_a_loopback_grant_test() {
  let wants = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  let #(_, narrowings) =
    policy.compose(base: wants, requirements: wants, grants: [])
  assert narrowings == []
}

pub fn a_proxy_base_never_yields_loopback_without_a_grant_test() {
  let proxy = policy.NetworkProxy(allow: ["r.example"], deny: [], proxy: "p")
  let proxied = policy.SandboxPolicy(..base(), network: proxy)
  let wants = policy.SandboxPolicy(..base(), network: policy.NetworkLoopback)
  let #(composed, narrowings) =
    policy.compose(base: proxied, requirements: wants, grants: [])
  assert composed.network == policy.NetworkOff
  assert policy.wanted_grants(narrowings)
    == [policy.GrantNetwork(policy.NetworkLoopback)]
}

// protocol-change/124: a ".." root is kept by the meet's text prefix
// test and cleaned by the helper, so it is refused wherever it sits.
pub fn validate_rejects_parent_segment_in_writable_root_test() {
  let bad = policy.SandboxPolicy(..base(), writable_roots: ["/w/.."])
  assert policy.validate(bad)
    == Error(policy.RootPathParentSegment(path: "/w/.."))

  let nested = policy.SandboxPolicy(..base(), writable_roots: ["/w/../x"])
  assert policy.validate(nested)
    == Error(policy.RootPathParentSegment(path: "/w/../x"))
}

pub fn validate_rejects_parent_segment_in_readable_root_test() {
  let bad = policy.SandboxPolicy(..base(), readable_roots: ["/r/../x"])
  assert policy.validate(bad)
    == Error(policy.RootPathParentSegment(path: "/r/../x"))
}

pub fn validate_rejects_parent_segment_in_scratch_test() {
  let bad = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("/x/.."))
  assert policy.validate(bad)
    == Error(policy.RootPathParentSegment(path: "/x/.."))
}

// A slash followed by a combining mark is one grapheme cluster, so a
// text split would miss this segment; the byte walk does not.
pub fn validate_rejects_parent_segment_before_combining_mark_test() {
  let path = "/w/../\u{301}x"
  let bad = policy.SandboxPolicy(..base(), writable_roots: [path])
  assert policy.validate(bad) == Error(policy.RootPathParentSegment(path:))
}

// Only ".." is refused: the other unplain spellings never widen, and a
// daemon with HOME=/ produces "//.loom/vm" honestly.
pub fn validate_accepts_unplain_roots_without_parent_segment_test() {
  let ok =
    policy.SandboxPolicy(..base(), writable_roots: [
      "/w/./x",
      "//w",
      "/w/",
      "/..x",
      "/a..b",
    ])
  assert policy.validate(ok) == Ok(Nil)
}

pub fn validate_rejects_scratch_that_cleans_to_root_test() {
  let double = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("//"))
  assert policy.validate(double) == Error(policy.ScratchIsRoot)

  let dot = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("/."))
  assert policy.validate(dot) == Error(policy.ScratchIsRoot)
}

pub fn validate_accepts_workspace_default_test() {
  assert policy.validate(policy.workspace_default("/work")) == Ok(Nil)
}

pub fn validate_accepts_honest_unplain_scratch_test() {
  let ok = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("//x"))
  assert policy.validate(ok) == Ok(Nil)
}

pub fn validate_rejects_scratch_of_parent_of_root_test() {
  let bad = policy.SandboxPolicy(..base(), scratch: policy.ScratchPath("/.."))
  assert policy.validate(bad)
    == Error(policy.RootPathParentSegment(path: "/.."))
}

// A mount is judged by the same byte walk as a root.
pub fn validate_rejects_mount_parent_segment_before_combining_mark_test() {
  let path = "/a/../\u{301}x"
  let bad =
    policy.SandboxPolicy(..base(), mounts: [
      policy.Mount(
        path:,
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  assert policy.validate(bad) == Error(policy.MountPathParentSegment(path:))
}
