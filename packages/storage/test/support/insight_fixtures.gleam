//// Catalogues, sessions, readers and copies for the insights tests.
////
//// Every test that opens a catalogue file names a scratch directory of its own
//// through `support/fixtures.scratch`, and the catalogues here hold only
//// synthetic sessions and principals.

import core/clock
import core/ids
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import storage/access
import storage/catalogue.{type Catalogue}
import storage/insights
import support/fixtures

/// A registered session id for a seed, and the registration that made it.
pub fn registration(seed: Int) -> catalogue.Registration {
  let generator = ids.generator(clock.fixed(at: 1_700_000_000_000), seed:)
  let #(id, _) = ids.mint_session(generator)
  let id = ids.session_id_to_string(id)
  catalogue.Registration(
    id:,
    path: "/unopened-loom-insights-test/" <> id <> ".db",
    workspace: "/workspace/insights",
    name: "insights fixture",
    configuration: "/configuration/loom.toml",
    created_at: 1_700_000_000_000,
    request_key: "insights-request-" <> int.to_string(seed),
    state: catalogue.Reserved,
    profile: None,
    model: None,
    executor: "",
    pool: "",
    subtitle: None,
  )
}

/// A path for one test's catalogue, in a scratch directory it owns.
pub fn path(name: String) -> String {
  fixtures.scratch("insights-" <> name) <> "/catalogue.db"
}

/// A catalogue file at `path`, opened, with `sessions` registered from seeds
/// `base`, `base + 1`, and so on.
pub fn open_with_sessions(
  path: String,
  sessions: Int,
  base: Int,
) -> #(Catalogue, List(catalogue.Registration)) {
  let assert Ok(store) = catalogue.open(path) as "the catalogue opens"
  let records = sessions_from(store, sessions, base, [])
  #(store, records)
}

fn sessions_from(
  store: Catalogue,
  remaining: Int,
  seed: Int,
  made: List(catalogue.Registration),
) -> List(catalogue.Registration) {
  case remaining {
    0 -> list.reverse(made)
    _ -> {
      let record = registration(seed)
      let assert Ok(_) = catalogue.reserve(store, record)
        as "a fixture session registers"
      sessions_from(store, remaining - 1, seed + 1, [record, ..made])
    }
  }
}

/// A principal that exists in the catalogue, by id.
pub fn principal(store: Catalogue, id: String) -> access.Principal {
  let assert Ok(digest) =
    access.credential_digest(string.repeat(hex_digit(id), 64))
    as "a fixture digest is valid"
  let assert Ok(found) = access.create_member(store, id, id, digest)
    as "a fixture reader is created"
  found
}

// One hex digit derived from the id's first byte, so two readers get two
// different digests.
fn hex_digit(id: String) -> String {
  case string.first(id) {
    Ok("a") -> "a"
    Ok("b") -> "b"
    Ok("c") -> "c"
    _ -> "d"
  }
}

/// The owner, who holds every session.
pub fn owner(store: Catalogue) -> access.Principal {
  let assert Ok(digest) = access.credential_digest(string.repeat("e", 64))
    as "the owner digest is valid"
  let assert Ok(found) = access.bootstrap_owner(store, "owner", "Owner", digest)
    as "the owner is created"
  found
}

/// A `Held` for a reader and a session, built as a caller must build it: from
/// the authority the access check answered.
pub fn held(
  store: Catalogue,
  reader: access.Principal,
  session_id: String,
) -> insights.Held {
  // A member holds only the sessions it was granted; the owner needs none.
  let _granted = access.grant(store, reader.id, session_id, access.Observer)
  let assert Ok(authority) = access.authorization(store, reader.id, session_id)
    as "the reader holds the session"
  insights.held(reader, authority, session_id)
}

/// A reader of an unrestricted kind for the sessions named: the owner holds
/// every session, so tests that do not care about roles use it.
pub fn held_by_owner(store: Catalogue, session_id: String) -> insights.Held {
  held(store, owner(store), session_id)
}

/// A copy with a brief covering `seq` at brief number `brief`, at the point
/// `(generation, lineage)`. Its view and cards are short synthetic text.
pub fn copy(
  generation: Int,
  lineage: Int,
  seq: Int,
  brief: Int,
) -> insights.Copy {
  insights.Copy(
    generation:,
    lineage:,
    status: insights.Current,
    covers: Some(insights.Covers(
      entry: "entry-" <> int.to_string(seq),
      seq:,
      at: 1000 + seq,
      brief:,
    )),
    newer_records: 0,
    records_at: 2000,
    model: Some("synthetic/model"),
    written_at: 3000,
    cards: "[[\"l\"," <> int.to_string(seq) <> ",1,0]]",
    view: "{\"v\":1,\"brief\":" <> int.to_string(brief) <> "}",
  )
}

/// A copy with no brief.
pub fn copy_without_brief(generation: Int, lineage: Int) -> insights.Copy {
  insights.Copy(
    ..copy(generation, lineage, 0, 1),
    status: insights.NotRead,
    covers: None,
  )
}
