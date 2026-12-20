//// One host entry of a proxy allow or deny list, normalized as the
//// helper reads it or refused by name.
////
//// Two tables name hosts: the `[tools]` allow and deny lists, which become a
//// proxy policy, and an `approval_ceiling`'s network list, which bounds the
//// grants an operator may approve. The helper refuses an entry it cannot read
//// on every execution, so an entry accepted on this side and refused there
//// would make a configuration that boots and then never runs. One function
//// reads an entry for both tables, mirroring `ParseHostGlobs` in
//// `packages/sandbox/internal/jail/egress.go`, so the vocabularies cannot
//// drift apart.

import gleam/list
import gleam/string

/// Normalizes one host entry, or refuses it with a message naming the value.
///
/// The entry is lowercased and loses its trailing dots, so `API.Example.COM.`
/// and `api.example.com` are one host. It is then the lone `*`, a leading `*.`
/// over a name that has a dot in it, or a bare name. Anything with another
/// `*`, a port, a path, a user, whitespace or a control character is
/// refused, and so is a wildcard over a whole top-level domain (`*.com`),
/// because both would silently match nothing the operator meant.
///
/// ## Examples
///
/// ```gleam
/// assert host_glob.normalize("*.github.com") == Ok("*.github.com")
/// assert host_glob.normalize("API.Example.COM.") == Ok("api.example.com")
/// assert host_glob.normalize("github.com:443")
///   == Error("entry \"github.com:443\" is not a bare host name, a *.domain.tld glob, or *")
/// ```
pub fn normalize(glob: String) -> Result(String, String) {
  // Every trailing dot goes, as in DNS, so normalizing is idempotent and a
  // name made only of dots becomes empty, which is refused below.
  let name = string.lowercase(without_trailing_dots(glob))
  let starred = string.starts_with(name, "*.")

  // Only a leading `*.` opens the entry; a star elsewhere is refused below.
  let bare = case starred {
    True -> string.drop_start(name, 2)
    False -> name
  }

  // The lone star is every host and needs no domain under it.
  let refused = case name {
    "*" -> False
    _ ->
      bare == ""
      || string.contains(bare, "*")
      || forbidden_host_characters(bare)
      || { starred && !string.contains(bare, ".") }
  }

  // A refused entry is named in the error so the operator can find it.
  case refused {
    True ->
      Error(
        "entry \""
        <> glob
        <> "\" is not a bare host name, a *.domain.tld glob, or *",
      )
    False -> Ok(name)
  }
}

/// The name without its trailing dots, so `example.com.` and
/// `example.com..` are the host `example.com`, as DNS reads them. Interior
/// dots are kept, as the helper keeps them: such a name matches no real
/// host and refuses nothing on either side.
fn without_trailing_dots(name: String) -> String {
  case string.ends_with(name, ".") {
    True -> without_trailing_dots(string.drop_end(name, 1))
    False -> name
  }
}

/// Whether a name carries a wildcard in the wrong place, a port, a path,
/// a user, or any whitespace or control character, none of which belongs
/// in a host name.
///
/// Code points, not graphemes, because CRLF is one grapheme cluster and a
/// scan by cluster would miss the carriage return.
fn forbidden_host_characters(name: String) -> Bool {
  name
  |> string.to_utf_codepoints
  |> list.any(fn(point) {
    let value = string.utf_codepoint_to_int(point)
    value < 33 || string.contains("*/:@", string.from_utf_codepoints([point]))
  })
}
