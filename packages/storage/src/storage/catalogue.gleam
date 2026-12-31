//// Durable daemon registrations, separate from every conversation database.
////
//// The daemon's catalogue owner serializes these calls while holding the state
//// directory's lifetime lock. Opening this connection and listing records never
//// opens a session, acquires its writer lease, or starts recovered work. Creation
//// first reserves an identity and path; completion records that initialization
//// succeeded. A retry with the same request key returns the original reservation.
////
//// This module owns SQLite transactions and total row decoding. The daemon owns
//// path canonicalization, authorization, capacity and runtime liveness. A saved
//// record is not evidence of a resident runtime. Reserved records survive a crash
//// so reconciliation can check the original file instead of creating another.
////
//// ## Flow
////
//// `open` → `reserve` → `confirm` → `get` → `rename` → `seed_subtitle` →
//// `seed_executor` → `page`
////
//// 1. `open` configures one connection and `initialize_schema` creates the
////    tables or applies the migrations a version lacks, in one transaction.
//// 2. `reserve` records a creation's identity and path before its file exists,
////    and `confirm` marks the file verified.
//// 3. `get` and `page` read the creation record with its display layers (the
////    name override and the subtitle), and neither opens a conversation file.
//// 4. `rename` writes the display-name override after `display_name` accepts it.
//// 5. `seed_subtitle` reduces a first prompt with `subtitle_from_prompt` and
////    writes the result once.
//// 6. `seed_executor` records the executor a pooled session's first attach
////    chose, once.
//// 7. `delete` removes a registration and every row that refers to it.
//// 8. `remember_folder`, `recent_folders` and `forget_folder` keep the short list
////    of folders the owner recently started a session in, which belongs to no
////    session and so outlives every one.
//// 9. `custody` reads who serves a session, `custodies` reads it for every
////    session with a move row in one statement, and `begin_move`, `finish_move`,
////    `abort_move` and `import_session` are the compare-and-set transitions of
////    a session moving between orchestrators.
//// 10. `claim_delegate` records the delegate session of a (spawner, parent
////     session) pair under the spawner's cap, and `claim_delegate_child` the
////     session of one named child of that pair (protocol-change/107, slice 4b).
////     `delegate_of` is the marker that says a session is one, `delegates`
////     lists every one for the retention sweep, and `delegates_of_parent`
////     lists the sessions one parent holds.
//// 11. `set_delegate_state` moves a delegate session through open, releasing
////     and released, and `write_remote_releases`, `remote_releases` and
////     `settle_remote_release` keep the releases a deleted parent session still
////     owes the orchestrators that may hold its children.
//// 12. `add_spawner_spend` adds tokens and spawns to the hour a clock reading
////     falls in, and `spawner_spend` sums the rolling day of 24 hours that
////     ends at a reading. A spawner's day caps are judged against that sum.
//// 13. `claim_relayed` records the top-level session another orchestrator's
////     page asked for (protocol-change/094) under the spawner's two caps, in
////     the caller's transaction with the registration it names. `relayed_of`
////     is the marker that says a session is one, and `relayed_page` lists a
////     spawner's sessions newest first.
//// 14. `create_project` and `bind_worker` record a project (protocol-change/106)
////     and its worker sessions in the caller's transaction, `project`,
////     `project_of_workspace` and `projects` read them, `archive_project`
////     retires one, `restore_project` brings it back, and `project_standing`
////     answers what a session is to project mode as a typed
////     `ProjectStanding`. `project_details` and `set_project_details` hold a
////     project's name, description and instructions (protocol-change/138),
////     and `add_project_member`, `remove_project_member` and
////     `project_members` hold the ordinary sessions the owner put in it.

import core/agency_limits.{
  type AgencyLimits, AgencyLimits, BoundedDepth, UnlimitedDepth,
}
import core/ids
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import parrot/dev
import sqlight
import storage/catalogue_agency_schema
import storage/catalogue_archives_schema
import storage/catalogue_claims_schema
import storage/catalogue_credential_kinds_schema
import storage/catalogue_delegates_schema
import storage/catalogue_deletions_schema
import storage/catalogue_executors_schema
import storage/catalogue_insights_schema
import storage/catalogue_logins_schema
import storage/catalogue_models_schema
import storage/catalogue_moves_schema
import storage/catalogue_names_schema
import storage/catalogue_passkeys_schema
import storage/catalogue_pools_schema
import storage/catalogue_profiles_schema
import storage/catalogue_project_details_schema
import storage/catalogue_projects_schema
import storage/catalogue_recent_folders_schema
import storage/catalogue_relayed_schema
import storage/catalogue_releases_schema
import storage/catalogue_routing_note_schema
import storage/catalogue_session_attention_schema
import storage/catalogue_spend_schema
import storage/catalogue_start_failures_schema
import storage/catalogue_subtitles_schema
import storage/catalogue_worktrees_schema
import storage/sql
import storage/sql_schema
import storage/sqlite_policy

/// Metadata initialization, independent of runtime residency.
pub type State {
  /// The creation request owns this identity and path but may not have a file.
  Reserved

  /// The file's canonical identity has been verified by the daemon.
  Saved
}

/// Visibility is independent of file initialization and runtime residency.
pub type Visibility {
  /// Included in ordinary listings and eligible for explicit admission.
  Active

  /// Preserved for the owner to restore, with execution admission disabled.
  Archived
}

/// A registration contains no provider credentials or conversation contents.
pub type Registration {
  Registration(
    /// The canonical conversation identity, also reserved before file creation.
    id: String,
    /// The host-validated canonical database path.
    path: String,
    /// The host-validated canonical working directory of a local session. For
    /// a session whose `executor` is set it is instead the name of a workspace
    /// registered on that executor, which is never a path on this host and is
    /// never canonicalized, statted or created here (protocol-change/078).
    workspace: String,
    /// A display label, never a routing or authorization identity.
    name: String,
    /// The host configuration reference, not its secret values.
    configuration: String,
    /// The model profile the session was created under, by name, or `None`
    /// for the configuration's default roles. It is part of the immutable
    /// creation request, so a retry compares it, and it is a name rather than
    /// the roles it resolved to: the daemon resolves it again each time the
    /// session opens (protocol-change/076).
    profile: Option(String),
    /// The `[models.<key>]` entry the session's `main` role was pinned to at
    /// creation, by key, or `None` for the chain the profile or the
    /// configuration gives. Like `profile` it is part of the immutable creation
    /// request and is a key rather than the role set it resolved to, so the
    /// daemon resolves it again each time the session opens
    /// (protocol-change/080).
    model: Option(String),
    /// The executor the session's workspace is registered on, by its
    /// `[executors.<name>]` key, or the empty string for a session whose
    /// workspace is a path on this host. For a session created with an
    /// executor it is part of the immutable creation request, so a retry
    /// compares it. For a session created in a pool it is empty until the
    /// first successful attach chooses one (`seed_executor`), and a retry then
    /// compares the pool and not the executor (protocol-change/078).
    executor: String,
    /// The `[pools.<name>]` the session was created in, or the empty string
    /// for a session that named none. A pooled session's workspace is a
    /// registered name, as an executor session's is, and the pool is part of
    /// the immutable creation request.
    pool: String,
    /// Creation time in Unix milliseconds.
    created_at: Int,
    /// The immutable creation request key.
    request_key: String,
    /// Whether database initialization has been confirmed.
    state: State,
    /// The first line of the owner's first prompt, cut to `subtitle_limit`
    /// characters and written once (`seed_subtitle`). A display aid layered
    /// over the creation record like the name override, so a reservation
    /// retry never compares it: only `get` and the pages carry it.
    subtitle: Option(String),
  )
}

/// An open metadata connection, owned by the daemon's catalogue lifetime.
pub opaque type Catalogue {
  Catalogue(connection: sqlight.Connection)
}

/// Catalogue failures never authorize modifying the conversation file.
pub type Error {
  /// An unsupported or unrelated database was supplied as the catalogue.
  Unsupported

  /// Input metadata or a persisted record failed validation.
  Invalid(reason: String)

  /// A unique key conflicts, a default selects another workspace's session, or
  /// a move transition is not allowed from the session's custody (another
  /// operation owns it, or it has already moved).
  Conflict

  /// No registration has this identity.
  Missing

  /// SQLite could not complete the operation.
  Database(reason: String)
}

/// A bounded page and the revision against which it was read.
pub type Page {
  Page(
    /// Changes to durable registrations increment this revision.
    revision: Int,
    /// At most `page_limit` records, sorted by canonical identity.
    records: List(Registration),
  )
}

/// The largest list response; callers continue after the last returned ID.
pub const page_limit = 100

/// The most characters a subtitle holds.
pub const subtitle_limit = 60

/// Opens only the metadata database, initializing an empty file or refusing it.
///
/// The parent directory must already be private and protected from model writes.
/// The caller holds the daemon lifetime lock until this connection is closed.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.open(state_root <> "/catalogue.db")
/// ```
pub fn open(path: String) -> Result(Catalogue, Error) {
  use connection <- result.try(
    sqlight.open(path) |> result.map_error(sql_error),
  )

  // Configure SQLite connection policy and verify or migrate schema.
  case initialize(connection) {
    Ok(Nil) -> Ok(Catalogue(connection))
    Error(error) -> {
      let _closed = sqlight.close(connection)
      Error(error)
    }
  }
}

/// Applies standard SQLite connection policy, verifies the schema, and configures
/// the database pragmas for catalogue access.
fn initialize(connection: sqlight.Connection) -> Result(Nil, Error) {
  let defaults = sqlite_policy.defaults()
  let options =
    sqlite_policy.Options(..defaults, foreign_keys: sqlite_policy.Enabled)
  use Nil <- result.try(
    sqlite_policy.configure_connection(connection, options)
    |> result.map_error(sql_error),
  )
  use Nil <- result.try(initialize_schema(connection))
  sqlite_policy.configure_database(connection, options)
  |> result.map_error(sql_error)
}

// Journal configuration follows schema validation, so an unrelated file is
// refused before any persistent tuning can change its header.
//
// Each version after the first adds one migration schema, and an older
// catalogue applies every schema it lacks in one transaction, so a crash
// part-way through a migration leaves the previous version intact rather
// than a catalogue that claims a version whose tables are missing.
/// Verifies application ID and user version pragmas, migrating an older schema
/// forward or initializing a fresh database layout in one transaction.
fn initialize_schema(connection: sqlight.Connection) -> Result(Nil, Error) {
  use found <- result.try(number(connection, "PRAGMA application_id"))
  use version <- result.try(number(connection, "PRAGMA user_version"))

  // Dispatch on whether this is an existing catalogue database, a blank file,
  // or an unsupported schema.
  case found, version {
    1_281_253_197, found_version if found_version == current_version -> {
      use _revision <- result.try(revision(Catalogue(connection)))
      Ok(Nil)
    }
    1_281_253_197, found_version
      if found_version >= 1 && found_version < current_version
    -> {
      use _revision <- result.try(revision(Catalogue(connection)))
      transaction(connection, fn() {
        use Nil <- result.try(migrations_after(connection, version))
        execute(connection, user_version_pragma())
      })
    }
    0, 0 -> {
      use tables <- result.try(number(connection, "PRAGMA schema_version"))

      // An uninitialized SQLite file has schema version 0 and accepts the initial tables.
      case tables {
        0 ->
          transaction(connection, fn() {
            use Nil <- result.try(execute(connection, sql_schema.schema))
            use Nil <- result.try(migrations_after(connection, 1))
            use Nil <- result.try(statement(
              Catalogue(connection),
              sql.initialize_catalogue_revision(),
            ))
            execute(
              connection,
              "PRAGMA application_id=1281253197; " <> user_version_pragma(),
            )
          })
        _ -> Error(Unsupported)
      }
    }
    _, _ -> Error(Unsupported)
  }
}

/// The `user_version` this build writes and accepts, which is the highest
/// version in `migrations`. A change that adds a migration and forgets to
/// raise this fails `migrations_end_at_the_current_version_test` rather than
/// leaving a catalogue that claims a version whose migration never ran.
@internal
pub const current_version = 27

/// The migration schemas in version order, each applied to a catalogue that
/// lacks its version.
@internal
pub fn migrations() -> List(#(Int, String)) {
  [
    #(2, catalogue_names_schema.schema),
    #(3, catalogue_archives_schema.schema),
    #(4, catalogue_claims_schema.schema),
    #(5, catalogue_subtitles_schema.schema),
    #(6, catalogue_credential_kinds_schema.schema),
    #(7, catalogue_logins_schema.schema),
    #(8, catalogue_recent_folders_schema.schema),
    #(9, catalogue_profiles_schema.schema),
    #(10, catalogue_models_schema.schema),
    #(11, catalogue_executors_schema.schema),
    #(12, catalogue_pools_schema.schema),
    #(13, catalogue_moves_schema.schema),
    #(14, catalogue_deletions_schema.schema),
    #(15, catalogue_delegates_schema.schema),
    #(16, catalogue_releases_schema.schema),
    #(17, catalogue_spend_schema.schema),
    #(18, catalogue_start_failures_schema.schema),
    #(19, catalogue_relayed_schema.schema),
    #(20, catalogue_projects_schema.schema),
    #(21, catalogue_agency_schema.schema),
    #(22, catalogue_session_attention_schema.schema),
    #(23, catalogue_passkeys_schema.schema),
    #(24, catalogue_worktrees_schema.schema),
    #(25, catalogue_insights_schema.schema),
    #(26, catalogue_project_details_schema.schema),
    #(27, catalogue_routing_note_schema.schema),
  ]
}

fn user_version_pragma() -> String {
  "PRAGMA user_version=" <> int.to_string(current_version)
}

// The schemas a catalogue at `version` lacks, applied in version order. A
// fresh catalogue is version one once `sql_schema` is in place, so creation
// and migration run the same list and cannot drift apart.
/// Applies each migration step strictly greater than `version` in numerical order.
fn migrations_after(
  connection: sqlight.Connection,
  version: Int,
) -> Result(Nil, Error) {
  migrations()
  |> list.filter(fn(migration) { migration.0 > version })
  |> list.try_each(fn(migration) { execute(connection, migration.1) })
}

/// Reserves a creation exactly once without touching its conversation file.
///
/// Retrying the same key and metadata returns the stored record, including a
/// completed state. A conflicting key or a second identity for one path fails.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.reserve(catalogue, record)
/// ```
pub fn reserve(
  catalogue: Catalogue,
  record: Registration,
) -> Result(Registration, Error) {
  transaction(catalogue.connection, fn() {
    reserve_in_transaction(catalogue, record)
  })
}

/// Reserves metadata inside the caller's existing immediate transaction.
///
/// Domain creation uses this seam so a registration and its mapping commit
/// together. It must never be called outside an enclosing catalogue transaction.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.reserve_in_transaction(store, record) })
/// ```
@internal
pub fn reserve_in_transaction(
  catalogue: Catalogue,
  record: Registration,
) -> Result(Registration, Error) {
  use Nil <- result.try(validate(record))
  use existing <- result.try(find(catalogue, "", record.request_key, ""))
  reserve_record(catalogue, record, existing)
}

/// Reserves a record or validates retry compatibility against existing registrations.
fn reserve_record(
  catalogue: Catalogue,
  record: Registration,
  existing: List(Registration),
) {
  // Check whether a registration for the request key is already recorded.
  case existing {
    [old] -> {
      case requested(old) == requested(record) {
        True -> Ok(old)
        False -> Error(Conflict)
      }
    }
    [] -> {
      use conflicts <- result.try(find(catalogue, record.id, "", record.path))

      // Ensure no conflicting session identity or path is already reserved.
      case conflicts {
        [] -> insert(catalogue, Registration(..record, state: Reserved))
        [_, ..] -> Error(Conflict)
      }
    }
    [_, _, ..] -> Error(Invalid("duplicate creation key"))
  }
}

// The part of a registration a creation request fixes. The state moves as the
// file is confirmed, and a pooled session's executor is chosen by its first
// attach and not named by the request, so neither is compared.
fn requested(record: Registration) -> Registration {
  case record.pool {
    "" -> Registration(..record, state: Reserved)
    _ -> Registration(..record, state: Reserved, executor: "")
  }
}

/// Inserts a new registration row into the catalogue and increments the global revision.
fn insert(
  catalogue: Catalogue,
  record: Registration,
) -> Result(Registration, Error) {
  use Nil <- result.try(statement(
    catalogue,
    sql.insert_registration(
      session_id: record.id,
      path: record.path,
      workspace: record.workspace,
      name: record.name,
      configuration: record.configuration,
      created_at: record.created_at,
      request_key: record.request_key,
      profile: option.unwrap(record.profile, ""),
      model: option.unwrap(record.model, ""),
      executor: record.executor,
      pool: record.pool,
    ),
  ))
  use Nil <- result.try(statement(catalogue, sql.increment_catalogue_revision()))
  Ok(record)
}

/// Confirms that the daemon verified the reserved file's canonical identity.
///
/// A repeated confirmation is a no-op and does not invalidate list cursors.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.confirm(catalogue, session_id)
/// ```
pub fn confirm(
  catalogue: Catalogue,
  id: String,
) -> Result(Registration, Error) {
  transaction(catalogue.connection, fn() {
    confirm_in_transaction(catalogue, id)
  })
}

/// Confirms a registration inside the caller's existing immediate transaction.
///
/// `domain.import_session` uses this seam so a session handed over by another
/// orchestrator is registered, confirmed and recorded as imported together. It
/// must never be called outside an enclosing catalogue transaction.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.confirm_in_transaction(store, id) })
/// ```
@internal
pub fn confirm_in_transaction(
  catalogue: Catalogue,
  id: String,
) -> Result(Registration, Error) {
  use record <- result.try(get(catalogue, id))

  // A reserved record is transitioned to saved; already saved records are returned as-is.
  case record.state {
    Saved -> Ok(record)
    Reserved -> {
      // A confirmed file is the end of a failed start: whatever reason was kept
      // for the reservation no longer describes it.
      use Nil <- result.try(clear_in_transaction(catalogue, id))
      use Nil <- result.try(statement(catalogue, sql.confirm_registration(id)))
      use Nil <- result.try(statement(
        catalogue,
        sql.increment_catalogue_revision(),
      ))
      Ok(Registration(..record, state: Saved))
    }
  }
}

/// Looks up metadata without opening the referenced database.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.get(catalogue, session_id)
/// ```
pub fn get(catalogue: Catalogue, id: String) -> Result(Registration, Error) {
  use found <- result.try(find(catalogue, id, "", ""))

  // Exactly one registration row is expected for a session ID.
  case found {
    [record] -> display_record(catalogue, record)
    [] -> Error(Missing)
    [_, _, ..] -> Error(Invalid("duplicate session identity"))
  }
}

/// Reads one bounded domain source page with each registration validated once.
///
/// The joined display layers preserve the decoding contract of `get`; neither
/// names nor subtitles authorize a source. The caller still validates current
/// domain membership before projecting canonical identities and database paths.
/// No conversation database is opened and no authorization result is cached.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.domain_source_records(store, domain_id, after: "")
/// ```
@internal
pub fn domain_source_records(
  catalogue: Catalogue,
  domain_id: String,
  after after: String,
) -> Result(List(Registration), Error) {
  use rows <- result.try(query(catalogue, sql.domain_sources(domain_id, after)))
  list.try_map(rows, fn(row) {
    decoded(
      Registration(
        id: row.session_id,
        path: row.path,
        workspace: row.workspace,
        name: option.unwrap(row.display_name, row.name),
        configuration: row.configuration,
        created_at: row.created_at,
        request_key: row.request_key,
        state: Reserved,
        profile: stored_profile(row.profile),
        model: stored_model(row.model),
        executor: row.executor,
        pool: row.pool,
        subtitle: option.then(row.subtitle, stored_subtitle),
      ),
      row.state,
    )
  })
}

/// Saves a display override without changing the original creation request.
///
/// The label and revision commit atomically. An unchanged label writes nothing.
/// The daemon manager supplies owner authorization before entering this DAL.
/// The name must pass `display_name`, which is stricter than the first version
/// of this command was: a name is drawn beside other text on a page, so it may
/// not hold a zero-width or direction-changing character.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.rename(store, session_id, "review auth")
/// ```
pub fn rename(
  catalogue: Catalogue,
  id: String,
  name: String,
) -> Result(Registration, Error) {
  use Nil <- result.try(display_name(name))
  transaction(catalogue.connection, fn() {
    use record <- result.try(get(catalogue, id))

    // Skip updating the display name if the registration already matches it.
    case record.name == name {
      True -> Ok(record)
      False -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.set_registration_display_name(id, name),
        ))
        use Nil <- result.try(statement(
          catalogue,
          sql.increment_catalogue_revision(),
        ))
        Ok(Registration(..record, name:))
      }
    }
  })
}

/// Replaces the model profile a registration names, or clears it with `None`
/// so the session routes by the configuration's default roles
/// (protocol-change/082).
///
/// The profile is a name, never the roles it resolved to, so this writes the
/// name and the revision in one transaction and nothing else. Whether the
/// configuration defines the name is the daemon's question, answered before it
/// calls: the catalogue judges only the grammar, so a damaged value cannot be
/// written that `stored_profile` would later refuse to read. An unchanged
/// profile writes nothing and keeps list cursors valid.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.set_profile(store, session_id, Some("codex"))
/// // catalogue.set_profile(store, session_id, None)
/// ```
pub fn set_profile(
  catalogue: Catalogue,
  id: String,
  profile: Option(String),
) -> Result(Registration, Error) {
  // Validate optional profile name syntax before updating.
  use Nil <- result.try(case profile {
    None -> Ok(Nil)
    Some(name) ->
      case is_profile_name(name) {
        True -> Ok(Nil)
        False -> Error(Invalid("registration profile is not a profile name"))
      }
  })

  transaction(catalogue.connection, fn() {
    use record <- result.try(get(catalogue, id))

    // Skip modifying profile metadata if the record already holds this profile.
    case record.profile == profile {
      True -> Ok(record)
      False -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.set_registration_profile(
            profile: option.unwrap(profile, ""),
            session_id: id,
          ),
        ))
        use Nil <- result.try(statement(
          catalogue,
          sql.increment_catalogue_revision(),
        ))
        Ok(Registration(..record, profile:))
      }
    }
  })
}

/// Judges a display name about to be written.
///
/// A name is nonblank after trimming, at most 256 UTF-8 bytes, and holds no
/// control character and no zero-width or direction-changing one (`invisible`).
/// Those would reorder the words around the name on a page or leave a name
/// that draws as nothing. Reads are looser, so a name written before this rule
/// still decodes.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.display_name("review auth") == Ok(Nil)
/// ```
pub fn display_name(name: String) -> Result(Nil, Error) {
  let points =
    list.map(string.to_utf_codepoints(name), string.utf_codepoint_to_int)

  // Validate length bounds and absence of control or invisible characters.
  case
    string.trim(name) != ""
    && string.byte_size(name) <= 256
    && list.all(points, fn(value) { !control(value) && !invisible(value) })
  {
    True -> Ok(Nil)
    False ->
      Error(Invalid(
        "display name must be nonblank, at most 256 bytes, and contain no controls or invisible characters",
      ))
  }
}

// The C0 and C1 control ranges and DEL.
fn control(value: Int) -> Bool {
  value < 32 || value == 127 || { value >= 128 && value <= 159 }
}

/// Whether a code point is zero-width or changes text direction: the ones
/// `session_view/text_hygiene` replaces when it draws text. A name or subtitle
/// holding one is refused or has it removed, so neither can reorder the words
/// beside it or draw as nothing.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.invisible(0x202E)
/// ```
pub fn invisible(value: Int) -> Bool {
  { value >= 0x200B && value <= 0x200F }
  || { value >= 0x202A && value <= 0x202E }
  || { value >= 0x2060 && value <= 0x2069 }
  || value == 0xFEFF
  || value == 0xAD
  || value == 0x61C
  || value == 0x2028
  || value == 0x2029
}

/// Writes the session's subtitle from its first prompt, once.
///
/// The text is reduced by `subtitle_from_prompt`. A prompt that leaves nothing
/// (blank, or only invisible characters) writes nothing, so the next prompt may
/// still seed the subtitle. Once a subtitle exists the call writes nothing and
/// returns the record as it stands, so neither a later prompt nor a retry after
/// a restart can replace it; the check and the write share one transaction. The
/// subtitle and the catalogue revision commit together. The daemon calls this
/// from the session's gateway, which is the only place a human prompt is
/// accepted, so a subtitle is always the owner's or a member's own words and
/// never a session agent's.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.seed_subtitle(store, session_id, "Fix the flaky retry test")
/// ```
pub fn seed_subtitle(
  catalogue: Catalogue,
  id: String,
  prompt: String,
) -> Result(Registration, Error) {
  case subtitle_from_prompt(prompt) {
    None -> get(catalogue, id)
    Some(subtitle) ->
      transaction(catalogue.connection, fn() {
        use record <- result.try(get(catalogue, id))

        // Record a subtitle once; ignore updates if one is already present.
        case record.subtitle {
          Some(_) -> Ok(record)
          None -> {
            use Nil <- result.try(statement(
              catalogue,
              sql.insert_registration_subtitle(id, subtitle),
            ))
            use Nil <- result.try(statement(
              catalogue,
              sql.increment_catalogue_revision(),
            ))
            Ok(Registration(..record, subtitle: Some(subtitle)))
          }
        }
      })
  }
}

/// Records the executor a pooled session's first attach chose, once.
///
/// A session created in a `[pools.<name>]` has no executor when it is
/// reserved, because the pool picks one when the session first opens. The pick
/// is recorded in the session's own store before the attach (the scope record),
/// and this writes it into the catalogue so that a listing shows it without
/// opening the store. It changes only a registration that has a pool and no
/// executor: a session that named an executor, a session with no pool and a
/// pooled session whose executor is already recorded are returned as they
/// stand, so a repeated or late call cannot move a session. The executor and
/// the catalogue revision commit together.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.seed_executor(store, session_id, "build-box")
/// ```
pub fn seed_executor(
  catalogue: Catalogue,
  id: String,
  executor: String,
) -> Result(Registration, Error) {
  case is_executor_name(executor) {
    False -> Error(Invalid("executor is not an executor name"))
    True ->
      transaction(catalogue.connection, fn() {
        use record <- result.try(get(catalogue, id))

        // Record the executor choice once for pooled sessions.
        case record.pool == "" || record.executor != "" {
          True -> Ok(record)
          False -> {
            use Nil <- result.try(statement(
              catalogue,
              sql.seed_registration_executor(executor, id),
            ))
            use Nil <- result.try(statement(
              catalogue,
              sql.increment_catalogue_revision(),
            ))
            Ok(Registration(..record, executor:))
          }
        }
      })
  }
}

/// The subtitle a prompt's text stands for, or `None` when it has none.
///
/// It is the first nonblank line, with each run of whitespace collapsed to one
/// space and every control, zero-width and direction-changing character
/// removed, cut to `subtitle_limit` characters. A line that is too long is cut
/// at the last word boundary that fits and marked with an ellipsis, which
/// counts toward the limit; a single word longer than the limit is cut where it
/// reaches it.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.subtitle_from_prompt("  fix   the\ttest\nthen ship")
///   == Some("fix the test")
/// ```
pub fn subtitle_from_prompt(prompt: String) -> Option(String) {
  let lines =
    prompt
    |> string.replace("\r\n", "\n")
    |> string.replace("\r", "\n")
    |> string.split("\n")
    |> list.map(collapse)

  // Find the first nonblank line from the prompt to format as subtitle.
  case list.find(lines, fn(line) { line != "" }) {
    Ok(line) -> Some(fit_subtitle(line))
    Error(Nil) -> None
  }
}

// One line with whitespace runs reduced to a single space and unprintable code
// points dropped, trimmed at both ends.
/// Collapses whitespace runs and drops unprintable code points across a string.
fn collapse(line: String) -> String {
  line
  |> string.to_utf_codepoints
  |> list.filter_map(fn(point) {
    let value = string.utf_codepoint_to_int(point)

    // Normalize spacing characters and filter control or invisible code points.
    case value {
      9 | 32 | 0xA0 | 0x3000 -> Ok(" ")
      _ ->
        case control(value) || invisible(value) {
          True -> Error(Nil)
          False -> Ok(string.from_utf_codepoints([point]))
        }
    }
  })
  |> string.concat
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
  |> string.join(" ")
}

/// Fits a subtitle string within the code point limit, breaking at a word boundary if possible.
fn fit_subtitle(line: String) -> String {
  // Check if the line already fits within the subtitle code point limit.
  case code_points(line) <= subtitle_limit {
    True -> line
    False -> {
      let kept = take_points(string.to_graphemes(line), subtitle_limit - 1, [])
      let rest = string.drop_start(line, string.length(kept))

      // The limit may fall exactly between two words, in which case nothing
      // is backed out. Inside a word the last, partial word is dropped, unless
      // it is the only one, which is cut where it reaches the limit.
      let cut = case string.starts_with(rest, " "), string.contains(kept, " ") {
        True, _ | False, False -> kept
        False, True -> without_last_word(kept)
      }

      string.trim_end(cut) <> "…"
    }
  }
}

/// Removes the trailing word from a space-separated string.
fn without_last_word(text: String) -> String {
  text
  |> string.split(" ")
  |> list.reverse
  |> list.drop(1)
  |> list.reverse
  |> string.join(" ")
}

// The longest run of whole graphemes holding at most `room` code points, so a
// cut never splits a character a reader sees as one.
/// Consumes whole graphemes that collectively fit within the remaining code point capacity.
fn take_points(
  graphemes: List(String),
  room: Int,
  kept: List(String),
) -> String {
  // Walk graphemes until the remaining room is exhausted.
  case graphemes {
    [] -> string.concat(list.reverse(kept))
    [next, ..rest] -> {
      let used = code_points(next)

      // Include this grapheme if remaining room permits.
      case used <= room {
        True -> take_points(rest, room - used, [next, ..kept])
        False -> string.concat(list.reverse(kept))
      }
    }
  }
}

fn code_points(text: String) -> Int {
  list.length(string.to_utf_codepoints(text))
}

// A stored subtitle decodes only when it still satisfies what `seed_subtitle`
// writes. One that does not (written by a later version, or damaged) reads as
// absent rather than failing the listing it appears in.
/// Validates and decodes a stored subtitle string, returning None on invalid format.
fn stored_subtitle(subtitle: String) -> Option(String) {
  case
    subtitle != ""
    && code_points(subtitle) <= subtitle_limit
    && list.all(string.to_utf_codepoints(subtitle), fn(point) {
      let value = string.utf_codepoint_to_int(point)
      !control(value) && !invisible(value)
    })
  {
    True -> Some(subtitle)
    False -> None
  }
}

// Display reads layer mutable labels over immutable creation metadata. This
// helper must not enter find/by_request_key, which prove retry equality.
/// Overlays mutable display name and subtitle metadata onto an immutable registration record.
fn display_record(catalogue: Catalogue, record: Registration) {
  use names <- result.try(query(
    catalogue,
    sql.registration_display_name(record.id),
  ))
  use subtitles <- result.try(query(
    catalogue,
    sql.registration_subtitle(record.id),
  ))

  // Layer the display name override if present.
  use named <- result.try(case names {
    [] -> Ok(record)
    [name] -> Ok(Registration(..record, name: name.name))
    [_, _, ..] -> Error(Invalid("duplicate session display name"))
  })

  // Layer the stored subtitle if present.
  case subtitles {
    [] -> Ok(named)
    [found] ->
      Ok(Registration(..named, subtitle: stored_subtitle(found.subtitle)))
    [_, _, ..] -> Error(Invalid("duplicate session subtitle"))
  }
}

/// Recovers the original reservation before a creation retry mints anything.
///
/// The daemon compares caller-supplied metadata with this record, then reuses
/// its identity, path and creation time. `Missing` alone permits a fresh
/// reservation; a decode or database error must not trigger another creation.
/// This lookup never opens the registered conversation file.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.by_request_key(catalogue, request_key)
/// ```
pub fn by_request_key(
  catalogue: Catalogue,
  request_key: String,
) -> Result(Registration, Error) {
  use found <- result.try(find(catalogue, "", request_key, ""))

  // Exactly one registration row is expected for a unique request key.
  case found {
    [record] -> Ok(record)
    [] -> Error(Missing)
    [_, _, ..] -> Error(Invalid("duplicate creation key"))
  }
}

/// Reads the workspace's durable default without opening its conversation.
///
/// Missing mappings return `Missing`. A dangling mapping or a registration from
/// another workspace is invalid metadata, never a candidate to start. A reserved
/// registration remains reserved; the default does not claim initialization.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.workspace_default(catalogue, workspace)
/// ```
pub fn workspace_default(
  catalogue: Catalogue,
  workspace: String,
) -> Result(Registration, Error) {
  snapshot(catalogue.connection, fn() {
    use id <- result.try(default_identity(catalogue, workspace))
    use record <- result.try(
      get(catalogue, id)
      |> result.map_error(fn(error) {
        case error {
          Missing -> Invalid("workspace default refers to a missing session")
          other -> other
        }
      }),
    )

    // Ensure the default session belongs to the queried workspace.
    case record.workspace == workspace {
      True -> Ok(record)
      False -> Error(Invalid("workspace default refers to another workspace"))
    }
  })
}

/// Selects a registered session in this workspace as its durable default.
///
/// The mapping and revision update commit together. Selecting the current
/// identity writes nothing and leaves pagination revisions unchanged. Neither
/// selection nor validation opens a conversation or changes runtime residency.
/// A session registered on an executor or in a pool is refused with
/// `Conflict`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.set_workspace_default(catalogue, workspace, session_id)
/// ```
pub fn set_workspace_default(
  catalogue: Catalogue,
  workspace: String,
  id: String,
) -> Result(Registration, Error) {
  transaction(catalogue.connection, fn() {
    use record <- result.try(get(catalogue, id))
    use state <- result.try(archive_state(catalogue, id))

    // Only active sessions may be chosen as workspace defaults.
    use Nil <- result.try(case state {
      Active -> Ok(Nil)
      Archived -> Error(Conflict)
    })

    // A registered workspace name is only unique within its executor, and a
    // default is keyed by the name alone, so a registered session has none.
    use Nil <- result.try(
      case
        record.workspace == workspace
        && record.executor == ""
        && record.pool == ""
      {
        True -> Ok(Nil)
        False -> Error(Conflict)
      },
    )

    // Check whether the requested default is already recorded.
    case default_identity(catalogue, workspace) {
      Ok(current) if current == id -> Ok(record)
      Ok(_) | Error(Missing) -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.set_workspace_default(workspace, id),
        ))
        use Nil <- result.try(statement(
          catalogue,
          sql.increment_catalogue_revision(),
        ))
        Ok(record)
      }
      Error(error) -> Error(error)
    }
  })
}

/// Reads visibility independently of the immutable creation record.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.visibility(store, session_id)
/// ```
@internal
pub fn visibility(
  catalogue: Catalogue,
  id: String,
) -> Result(Visibility, Error) {
  use _record <- result.try(get(catalogue, id))
  archive_state(catalogue, id)
}

/// Reads whether a session is currently marked archived in the catalogue.
fn archive_state(
  catalogue: Catalogue,
  id: String,
) -> Result(Visibility, Error) {
  use rows <- result.try(query(catalogue, sql.session_archive(id)))

  // Absence of an archive row indicates an active session.
  case rows {
    [] -> Ok(Active)
    [sql.SessionArchive(found)] if found == id -> Ok(Archived)
    _ -> Error(Invalid("invalid archive metadata"))
  }
}

/// Changes visibility and the catalogue revision in one transaction.
///
/// Archiving clears an existing workspace default. Restoring never selects a
/// default or starts a runtime. The caller serializes this write with runtime
/// admission and proves the session holds no slot before entering this seam.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.set_visibility(store, session_id, catalogue.Archived)
/// ```
@internal
pub fn set_visibility(
  catalogue: Catalogue,
  id: String,
  visibility: Visibility,
) -> Result(Registration, Error) {
  transaction(catalogue.connection, fn() {
    use record <- result.try(get(catalogue, id))
    use current <- result.try(archive_state(catalogue, id))

    // Skip modifications when the current visibility matches the target.
    case current == visibility {
      True -> Ok(record)
      False -> {
        // Either restore to active or record an archive tombstone and clear defaults.
        use Nil <- result.try(case visibility {
          Active -> statement(catalogue, sql.restore_session(id))
          Archived -> {
            use Nil <- result.try(statement(
              catalogue,
              sql.delete_session_default(id),
            ))
            statement(catalogue, sql.archive_session(id))
          }
        })

        use Nil <- result.try(statement(
          catalogue,
          sql.increment_catalogue_revision(),
        ))
        Ok(record)
      }
    }
  })
}

/// Who serves a session. It is independent of `State` (whether the file was
/// verified) and of `Visibility` (whether the owner hid the session): a
/// session can be active and moving, or archived and imported. The state is a
/// row in `catalogue_session_moves`, and no row means `Resident`.
///
/// The transitions are compare-and-set on the row, in one immediate
/// transaction each, keyed by the move's `op`. On the side that gives a
/// session up they run `Resident -> Moving -> Moved`, with `Moving ->
/// Resident` for an early abort. On the side that receives it, `Resident ->
/// Imported`.
///
/// Two further transitions let a session travel more than once, and each needs
/// a new `op`. An imported session can move onward (`Imported -> Moving`),
/// because the catalogue that received it is its owner. A session that moved
/// away can come back (`Moved -> Imported`), because the catalogue that handed
/// it over keeps its registration. A move under the `op` that wrote a `Moved`
/// row cannot undo it, so a stale mover or a late message of that move can
/// never bring a session back to a catalogue that handed it over. Only a move
/// that began after it can.
pub type Custody {
  /// No move row: this catalogue serves the session and has never moved it.
  Resident

  /// This catalogue is handing the session to the orchestrator `to`, under the
  /// move `op`. The slot is stopped and the session is not admitted until the
  /// move finishes or aborts.
  Moving(op: String, to: String)

  /// This catalogue handed the session to `to`. It is a tombstone: `open`,
  /// `restore` and `delete` answer with the new owner and never run here.
  /// `archive` is the one command that does run: it hides the stub and leaves
  /// the row, so the tombstone keeps naming the owner.
  Moved(op: String, to: String)

  /// The orchestrator `from` handed the session to this catalogue under the
  /// move `op`.
  Imported(op: String, from: String)
}

/// The longest move operation identifier, in bytes. A UUID is 36.
pub const move_op_limit = 64

/// Whether text can identify a move: one to `move_op_limit` bytes drawn from
/// ASCII letters, digits, `-` and `_`. The identifier is minted by the source
/// and travels in file names and messages, so it can hold no separator, space
/// or control.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_move_op("0192f3c1-7b0e-7d2a-9c11-4f5a6b7c8d9e")
/// assert !catalogue.is_move_op("")
/// assert !catalogue.is_move_op("a b")
/// assert !catalogue.is_move_op("../b")
/// ```
pub fn is_move_op(text: String) -> Bool {
  let size = string.byte_size(text)
  size >= 1
  && size <= move_op_limit
  && list.all(string.to_utf_codepoints(text), fn(codepoint) {
    let code = string.utf_codepoint_to_int(codepoint)
    { code >= 0x30 && code <= 0x39 }
    || { code >= 0x41 && code <= 0x5a }
    || { code >= 0x61 && code <= 0x7a }
    || code == 0x2d
    || code == 0x5f
  })
}

/// Whether text is an orchestrator name: the key of an `[orchestrators.<name>]`
/// table in the configuration. It has the grammar of an executor name, so a
/// peer is named alike in the configuration and in a stored move.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_orchestrator_name("laptop")
/// assert !catalogue.is_orchestrator_name("Laptop")
/// ```
pub fn is_orchestrator_name(text: String) -> Bool {
  is_profile_name(text)
}

/// Reads who serves a session, without opening its conversation file.
///
/// A stored row that does not decode (a state that is not one of the three, an
/// op or a peer outside its grammar) fails the read with `Invalid`. It is never
/// read as `Resident`, because that would let a damaged tombstone open a session
/// the catalogue handed to another orchestrator.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.custody(store, session_id) == Ok(catalogue.Resident)
/// ```
pub fn custody(catalogue: Catalogue, id: String) -> Result(Custody, Error) {
  use _record <- result.try(get(catalogue, id))
  stored_custody(catalogue, id)
}

/// Reads the custody of every session that has a move row, in one statement.
///
/// A listing needs the custody of a whole page. Asking `custody` for each
/// session costs two statements apiece, while the move table holds a row only
/// for a session that is in a move or after one, so reading it whole is the
/// smaller query whatever the catalogue's size. A session with no pair here is
/// `Resident`.
///
/// A row that does not decode is left out, so the session reads as `Resident`
/// here. That is for display only: `custody`, and every transition that
/// consults it, still fail on the same row with `Invalid`, so `open`, `restore`
/// and `delete` refuse on their own.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.custodies(store)
/// //   == Ok([#(session_id, catalogue.Moving(op: "a", to: "bravo"))])
/// ```
pub fn custodies(
  catalogue: Catalogue,
) -> Result(List(#(String, Custody)), Error) {
  use rows <- result.map(query(catalogue, sql.all_session_moves()))
  list.filter_map(rows, fn(row) {
    decode_custody(row.op, row.peer, row.state)
    |> result.map(fn(custody) { #(row.session_id, custody) })
  })
}

/// Queries the custody row for a session, returning Resident when no move row exists.
fn stored_custody(catalogue: Catalogue, id: String) -> Result(Custody, Error) {
  use rows <- result.try(query(catalogue, sql.session_move(id)))

  // Absence of move metadata signifies normal resident custody.
  case rows {
    [] -> Ok(Resident)
    [row] -> decode_custody(row.op, row.peer, row.state)
    [_, _, ..] -> Error(Invalid("duplicate move metadata"))
  }
}

/// Decodes custody move operation and peer strings into a verified Custody value.
fn decode_custody(
  op: String,
  peer: String,
  state: String,
) -> Result(Custody, Error) {
  case is_move_op(op) && is_orchestrator_name(peer) {
    False -> Error(Invalid("invalid move metadata"))
    True ->
      case state {
        "moving" -> Ok(Moving(op:, to: peer))
        "moved" -> Ok(Moved(op:, to: peer))
        "imported" -> Ok(Imported(op:, from: peer))
        _ -> Error(Invalid("unknown move state"))
      }
  }
}

/// Why a creation's start failed, kept on the reservation it belongs to
/// (protocol-change/093).
///
/// A reservation is deliberately durable: a retry under the same request key
/// resumes the same identity and any partial database. The reason a start
/// failed used to live only in the registry's memory, so after a restart nobody
/// could tell a failed start from a creation in progress. This row is that
/// reason, and it never changes what a retry may do.
pub type StartFailure {
  StartFailure(
    /// One cleaned line of at most `start_failure_limit` bytes.
    reason: String,
    /// When the start failed, in Unix milliseconds.
    at: Int,
  )
}

/// The longest start failure reason, in bytes: the column's own bound.
pub const start_failure_limit = 512

/// Records why the reserved session's start failed, replacing an earlier
/// failure, so a registration holds at most one.
///
/// Only a `Reserved` registration can hold a failure: a `Saved` one has a
/// verified file and so is not a creation that failed, and answers `Conflict`.
/// The reason must be one to `start_failure_limit` bytes with no line break or
/// control character. Cleaning an arbitrary failure into that shape is the
/// caller's job, because the catalogue owns rows and not display text.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.record_start_failure(store, session_id, "census reports []", at: 1_000)
/// ```
pub fn record_start_failure(
  catalogue: Catalogue,
  id: String,
  reason: String,
  at at: Int,
) -> Result(Nil, Error) {
  use failure <- result.try(decode_start_failure(reason, at))
  transaction(catalogue.connection, fn() {
    use record <- result.try(get(catalogue, id))

    // Only reserved registrations can record start failure details.
    case record.state {
      Saved -> Error(Conflict)
      Reserved -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.upsert_start_failure(
            session_id: id,
            reason: failure.reason,
            failed_at: failure.at,
          ),
        ))
        statement(catalogue, sql.increment_catalogue_revision())
      }
    }
  })
}

/// Reads the failure kept for a session, or `None` when it has none.
///
/// A stored row that breaks the grammar fails this read with `Invalid` rather
/// than reading as "no failure". The registry's listing treats that error
/// conservatively and shows a plain reservation, so damaged text is never drawn
/// and never blocks the row.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.start_failure(store, session_id) == Ok(None)
/// ```
pub fn start_failure(
  catalogue: Catalogue,
  id: String,
) -> Result(Option(StartFailure), Error) {
  use rows <- result.try(query(catalogue, sql.start_failure(id)))

  // Decode the start failure record if present.
  case rows {
    [] -> Ok(None)
    [row] -> decode_start_failure(row.reason, row.failed_at) |> result.map(Some)
    [_, _, ..] -> Error(Invalid("duplicate start failure"))
  }
}

/// Forgets the failure kept for a session, when a retry begins. A session with
/// none is left alone and the revision does not move.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.clear_start_failure(store, session_id) == Ok(Nil)
/// ```
pub fn clear_start_failure(
  catalogue: Catalogue,
  id: String,
) -> Result(Nil, Error) {
  transaction(catalogue.connection, fn() { clear_in_transaction(catalogue, id) })
}

/// Clears any recorded start failure for a session within the current transaction.
fn clear_in_transaction(
  catalogue: Catalogue,
  id: String,
) -> Result(Nil, Error) {
  use kept <- result.try(start_failure(catalogue, id))

  // Delete failure record and bump catalogue revision if a failure was kept.
  case kept {
    None -> Ok(Nil)
    Some(_) -> {
      use Nil <- result.try(statement(catalogue, sql.delete_start_failure(id)))
      statement(catalogue, sql.increment_catalogue_revision())
    }
  }
}

// The one grammar of a kept reason: one to `start_failure_limit` bytes of
// printable text. The table's CHECK holds the same length bound, and the
// control-character half is held here, where the text is judged on its way in
// and again on its way out.
/// Validates and decodes start failure reason text and timestamp.
fn decode_start_failure(
  reason: String,
  at: Int,
) -> Result(StartFailure, Error) {
  let size = string.byte_size(reason)
  let plain =
    list.all(string.to_utf_codepoints(reason), fn(codepoint) {
      let code = string.utf_codepoint_to_int(codepoint)
      code >= 0x20 && code != 0x7f
    })

  // Ensure byte size, ASCII printability, and timestamp validity.
  case size >= 1 && size <= start_failure_limit && plain && at >= 0 {
    True -> Ok(StartFailure(reason:, at:))
    False -> Error(Invalid("invalid start failure"))
  }
}

// A move names a well-formed operation and peer before any row is read, so a
// malformed request is refused the same way whatever the stored custody is.
fn validate_move(op: String, peer: String) -> Result(Nil, Error) {
  case is_move_op(op) && is_orchestrator_name(peer) {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid move operation or peer"))
  }
}

/// Records the intent to hand a session to the orchestrator `to`, under the
/// move `op`: `Resident -> Moving`.
///
/// This is the write-ahead step of a move. The caller commits it in the same
/// turn that stops the session's slot, before any file is cut or any message is
/// sent, so a crash leaves a `Moving` row that a restart resumes and never a
/// copy with no record of why it exists. A repeat of the same op and peer
/// answers the stored custody (`Moving`, or `Moved` once it finished). A
/// session that another op is moving and one that has moved are `Conflict`.
/// A session that was imported here is the owner's to move onward, so it goes
/// `Imported -> Moving` and the import row is replaced. A malformed op or peer
/// is `Invalid`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.begin_move(store, session_id, op: "0192f3c1", to: "laptop")
/// // == Ok(catalogue.Moving(op: "0192f3c1", to: "laptop"))
/// ```
pub fn begin_move(
  catalogue: Catalogue,
  id: String,
  op op: String,
  to to: String,
) -> Result(Custody, Error) {
  use Nil <- result.try(validate_move(op, to))
  transaction(catalogue.connection, fn() {
    use current <- result.try(custody(catalogue, id))

    // Transition resident or imported sessions into the moving state.
    case current {
      Resident -> {
        use Nil <- result.try(insert_move(catalogue, id, op, to, "moving"))
        Ok(Moving(op:, to:))
      }
      Imported(..) -> {
        use Nil <- result.try(statement(catalogue, sql.delete_session_move(id)))
        use Nil <- result.try(insert_move(catalogue, id, op, to, "moving"))
        Ok(Moving(op:, to:))
      }
      Moving(op: held, to: peer)
        | Moved(op: held, to: peer)
        if held == op && peer == to
      -> Ok(current)
      Moving(..) | Moved(..) -> Error(Conflict)
    }
  })
}

/// Completes a move on the side that gave the session up:
/// `Moving -> Moved`.
///
/// The caller does this only after the receiving orchestrator has confirmed it
/// activated the session. `Moved` has no outgoing transition. A repeat of the
/// same op answers the stored `Moved`. Any other op, a session that is not
/// moving, and one that was imported here are `Conflict`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.finish_move(store, session_id, op: "0192f3c1")
/// // == Ok(catalogue.Moved(op: "0192f3c1", to: "laptop"))
/// ```
pub fn finish_move(
  catalogue: Catalogue,
  id: String,
  op op: String,
) -> Result(Custody, Error) {
  transaction(catalogue.connection, fn() {
    use current <- result.try(custody(catalogue, id))

    // Transition moving sessions into the terminal moved state.
    case current {
      Moving(op: held, to: peer) if held == op -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.finish_session_move(id, op),
        ))

        // The copy, the marks and the attention row describe a session this
        // catalogue served. Once it has given the session away they would keep
        // showing insights and counts that the receiving daemon now owns and
        // rebuilds, and `record_attention` refuses a late write from here on.
        use Nil <- result.try(delete_served_rows_in_transaction(catalogue, id))
        use Nil <- result.try(statement(
          catalogue,
          sql.increment_catalogue_revision(),
        ))
        Ok(Moved(op:, to: peer))
      }
      Moved(op: held, ..) if held == op -> Ok(current)
      Resident | Moving(..) | Moved(..) | Imported(..) -> Error(Conflict)
    }
  })
}

/// Abandons a move before anything reached the receiver: `Moving -> Resident`.
///
/// This is the only way back, and the caller uses it only while nothing exists
/// on the receiving side. Once a copy has been sent the caller abandons only on
/// the receiver's definite refusal, never because it is unreachable. A repeat on
/// a session that is already resident answers `Resident`. A session moving under
/// another op, one that has moved, and one that was imported here are
/// `Conflict`, so an abort that arrives after the move finished cannot undo it.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.abort_move(store, session_id, op: "0192f3c1")
/// // == Ok(catalogue.Resident)
/// ```
pub fn abort_move(
  catalogue: Catalogue,
  id: String,
  op op: String,
) -> Result(Custody, Error) {
  transaction(catalogue.connection, fn() {
    use current <- result.try(custody(catalogue, id))

    // Abort active move operation and revert session custody to resident.
    case current {
      Resident -> Ok(Resident)
      Moving(op: held, ..) if held == op -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.abort_session_move(id, op),
        ))
        use Nil <- result.try(statement(
          catalogue,
          sql.increment_catalogue_revision(),
        ))
        Ok(Resident)
      }
      Moving(..) | Moved(..) | Imported(..) -> Error(Conflict)
    }
  })
}

/// A move that has begun and not finished: the session, the move's `op` and the
/// orchestrator it is going to.
pub type Pending {
  Pending(session: String, op: String, to: String)
}

/// Whether a session's deletion has begun (protocol-change/083).
pub type Deletion {
  /// No deletion has begun.
  NotDeleting

  /// The session is marked for deletion: admission refuses it, and the mark
  /// stays until the directory's record is gone or proves to be another
  /// daemon's.
  Deleting
}

/// Marks a session for deletion, in one immediate transaction. The registration
/// must exist. Marking a marked session changes nothing.
///
/// A daemon that is a member of the session directory writes the mark in the
/// registry turn that checks no slot is open, before it deletes the session's
/// record, so a restart knows which deletions to finish and admission refuses
/// the session meanwhile.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.mark_deleting(store, session_id) == Ok(Nil)
/// ```
pub fn mark_deleting(catalogue: Catalogue, id: String) -> Result(Nil, Error) {
  transaction(catalogue.connection, fn() {
    use _record <- result.try(get(catalogue, id))
    statement(catalogue, sql.insert_session_deletion(id))
  })
}

/// Removes a session's deletion mark, for a delete the directory refused.
/// Removing an absent mark changes nothing.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.unmark_deleting(store, session_id) == Ok(Nil)
/// ```
pub fn unmark_deleting(catalogue: Catalogue, id: String) -> Result(Nil, Error) {
  statement(catalogue, sql.delete_session_deletion(id))
}

/// Whether a session is marked for deletion.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.deletion(store, session_id) == Ok(catalogue.NotDeleting)
/// ```
pub fn deletion(catalogue: Catalogue, id: String) -> Result(Deletion, Error) {
  use rows <- result.try(query(catalogue, sql.session_deletion(id)))

  // Check whether a session deletion marker row exists.
  case rows {
    [] -> Ok(NotDeleting)
    [_, ..] -> Ok(Deleting)
  }
}

/// The sessions marked for deletion, in identity order, for a pass that
/// finishes them.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.deleting(store) == Ok([])
/// ```
pub fn deleting(catalogue: Catalogue) -> Result(List(String), Error) {
  use rows <- result.map(query(catalogue, sql.deleting_sessions()))
  list.map(rows, fn(row) { row.session_id })
}

/// Lists every move still in `Moving`, in session order, for a restart to
/// resume. A row whose op or peer breaks its grammar fails the read, since
/// skipping it would leave a session stopped and moving with nobody driving it.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.moving(store)
/// // == Ok([catalogue.Pending(session: id, op: "0192f3c1", to: "laptop")])
/// ```
pub fn moving(catalogue: Catalogue) -> Result(List(Pending), Error) {
  use rows <- result.try(query(catalogue, sql.moving_sessions()))
  list.try_map(rows, fn(row) {
    case is_move_op(row.op) && is_orchestrator_name(row.peer) {
      True -> Ok(Pending(session: row.session_id, op: row.op, to: row.peer))
      False -> Error(Invalid("invalid move metadata"))
    }
  })
}

/// Records that the orchestrator `from` handed this catalogue a session under
/// the move `op`: `Resident -> Imported`.
///
/// The session's registration must already exist (`reserve`), as a move imports
/// the conversation file beside it. A repeat of the same op and source answers
/// the stored `Imported`, which is what lets the receiver answer a lost
/// activation reply a second time. A session that has moved away comes back
/// under a new op: `Moved -> Imported` replaces the tombstone and unarchives
/// the stub if the owner archived it meanwhile, and a session
/// that moved under this same `op` stays `Moved`. A session that is moving, or
/// one imported under another op or from another source, is `Conflict`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.import_session(store, session_id, op: "0192f3c1", from: "desk")
/// // == Ok(catalogue.Imported(op: "0192f3c1", from: "desk"))
/// ```
pub fn import_session(
  catalogue: Catalogue,
  id: String,
  op op: String,
  from from: String,
) -> Result(Custody, Error) {
  transaction(catalogue.connection, fn() {
    import_in_transaction(catalogue, id, op:, from:)
  })
}

/// `import_session` inside the caller's existing immediate transaction.
///
/// It must never be called outside an enclosing catalogue transaction.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.import_in_transaction(store, id, op:, from:) })
/// ```
@internal
pub fn import_in_transaction(
  catalogue: Catalogue,
  id: String,
  op op: String,
  from from: String,
) -> Result(Custody, Error) {
  use Nil <- result.try(validate_move(op, from))
  use current <- result.try(custody(catalogue, id))

  // Validate state transitions when importing an incoming session.
  case current {
    Resident -> {
      use Nil <- result.try(delete_served_rows_in_transaction(catalogue, id))
      use Nil <- result.try(insert_move(catalogue, id, op, from, "imported"))
      Ok(Imported(op:, from:))
    }
    Imported(op: held, from: source) if held == op && source == from ->
      Ok(current)
    Moved(op: held, ..) if held != op -> {
      use Nil <- result.try(statement(catalogue, sql.delete_session_move(id)))

      // Nothing the session showed before it left may come back with it.
      // `finish_move` removed the rows and the copy and attention writers
      // refuse a moved session, so none should exist; clearing them again
      // means that a row that got in some other way is not inherited either.
      // The receiving daemon rebuilds the copy and the counts when it opens
      // the session.
      use Nil <- result.try(delete_served_rows_in_transaction(catalogue, id))

      // The owner may have archived the stub while the session was away. The
      // session is back and serves here again, so it must not return hidden.
      use Nil <- result.try(statement(catalogue, sql.restore_session(id)))
      use Nil <- result.try(insert_move(catalogue, id, op, from, "imported"))
      Ok(Imported(op:, from:))
    }
    Imported(..) | Moving(..) | Moved(..) -> Error(Conflict)
  }
}

/// Inserts a move record row and increments the catalogue revision.
fn insert_move(
  catalogue: Catalogue,
  id: String,
  op: String,
  peer: String,
  state: String,
) -> Result(Nil, Error) {
  use Nil <- result.try(statement(
    catalogue,
    sql.insert_session_move(id, op, peer, state),
  ))
  statement(catalogue, sql.increment_catalogue_revision())
}

/// The delegate session a remote orchestrator's subagents run in
/// (protocol-change/084): the session this daemon created for one
/// (spawner, parent session) pair, or, when `child` is named, for one child of
/// that pair (protocol-change/107, slice 4b).
///
/// A child has a session of its own when its workspace has to be its own: a
/// seeded child on an executor is given the parent's state in a worktree that no
/// other child shares. The table keeps one text key for the parent, which is the
/// parent's identity for the pair's session and the parent's identity, a slash
/// and the child's name for a child's. The primary key and every query keep their
/// shape, and no table is rebuilt. This type is where the two are told apart:
/// `parent_session` is always the parent's identity, which the session's mail and
/// progress are addressed to, and `child` is empty for the pair's session.
pub type Delegate {
  Delegate(
    /// The `[spawners.<name>]` key of the spawning orchestrator.
    spawner: String,
    /// The spawning orchestrator's own identity for the parent session.
    parent_session: String,
    /// The child this session exists for, or the empty string for the session
    /// that serves the pair's other children.
    child: String,
    /// This daemon's identity for the delegate session.
    session_id: String,
    /// The last message from the spawner, in Unix milliseconds.
    last_contact_ms: Int,
    /// How far the session's release has got.
    state: DelegateState,
  )
}

/// How far the release of a delegate session has got (catalogue version 16).
/// A state only moves forward: a released session is never open again, and a
/// parent that is deleted and later recreated under the same identity is not
/// possible, because session identities are never reused.
pub type DelegateState {
  /// The spawner may still send the session children.
  Open

  /// The spawner sent `Release`. Every child is stopped, no spawn is admitted,
  /// and the registry deletes the session once its slot drains.
  Releasing

  /// The slot has drained and the registry is deleting the session. A row that
  /// stays here is a deletion that failed, and the retention sweep removes it.
  Released
}

/// What `claim_delegate` decided.
pub type DelegateClaim {
  /// The pair has a delegate session: the one it already had, or the one just
  /// recorded for it.
  Claimed(
    /// The pair's record, with its contact time at the call's `now_ms`.
    record: Delegate,
  )

  /// The pair has none and the spawner already holds as many as it may. Nothing
  /// was written.
  AtLimit(
    /// How many delegate sessions the spawner holds.
    held: Int,
  )
}

/// Records, or finds, the delegate session of a (spawner, parent session)
/// pair, under the spawner's cap on the sessions it holds.
///
/// A pair that already has a row answers it and moves its contact time to
/// `now_ms`, whatever the count is: the cap bounds how many sessions a spawner
/// opens, not how often it returns to one. A pair with no row is recorded for
/// `session_id` unless the spawner already holds `limit` sessions, which answers
/// `AtLimit` and writes nothing. The count and the insert share one immediate
/// transaction, so two callers cannot both pass the cap. The session's
/// registration must exist (`reserve`): a session with none is `Missing`,
/// checked before the pair is read, so it is the answer even for a pair
/// another session already holds. A spawner outside the profile-name
/// grammar, a parent or a session that is not a canonical session identity, and
/// a negative time are `Invalid`. A pair already recorded for another session
/// is `Conflict`: one pair has one delegate session.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.claim_delegate(store, "laptop", parent, id, limit: 4, now_ms: 1_000)
/// // == Ok(catalogue.Claimed(catalogue.Delegate("laptop", parent, "", id, 1_000, catalogue.Open)))
/// ```
pub fn claim_delegate(
  catalogue: Catalogue,
  spawner: String,
  parent_session: String,
  session_id: String,
  limit limit: Int,
  now_ms now_ms: Int,
) -> Result(DelegateClaim, Error) {
  claim_delegate_child(
    catalogue,
    spawner,
    parent_session,
    "",
    session_id,
    limit:,
    now_ms:,
  )
}

/// `claim_delegate` for one named child of a pair: the session a seeded child
/// runs in (protocol-change/107, slice 4b). The empty `child` is the pair's own
/// session, so `claim_delegate` is this function with it.
///
/// A child's session counts against the spawner's cap as any delegate session
/// does, which is what bounds how many seeded children a spawner has in flight.
/// A `child` that is not a profile-name-shaped word of at most 24 bytes is
/// `Invalid`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.claim_delegate_child(store, "laptop", parent, "seed-0123456789abcdef", id, limit: 4, now_ms: 1_000)
/// ```
pub fn claim_delegate_child(
  catalogue: Catalogue,
  spawner: String,
  parent_session: String,
  child: String,
  session_id: String,
  limit limit: Int,
  now_ms now_ms: Int,
) -> Result(DelegateClaim, Error) {
  use Nil <- result.try(validate_delegate(
    spawner,
    parent_session,
    child,
    session_id,
    now_ms,
  ))
  let key = delegate_key(parent_session, child)
  transaction(catalogue.connection, fn() {
    // The delegate row's foreign key would refuse an unregistered session as
    // a bare `Database` error; naming it here is what keeps the refusal a
    // domain answer, and it runs inside the transaction so a concurrent
    // `delete` cannot slip between the check and the insert.
    use registered <- result.try(find(catalogue, session_id, "", ""))

    // Ensure the delegate session ID is already registered in the catalogue.
    use Nil <- result.try(case registered {
      [] -> Error(Missing)
      [_, ..] -> Ok(Nil)
    })

    use held <- result.try(delegate_child_for(
      catalogue,
      spawner,
      parent_session,
      child,
    ))

    // Claim existing delegate session or check spawner limit before insertion.
    case held {
      Some(found) if found.session_id != session_id -> Error(Conflict)
      Some(found) -> {
        use Nil <- result.try(statement(
          catalogue,
          sql.touch_delegate_session(now_ms, spawner, key),
        ))
        Ok(Claimed(Delegate(..found, last_contact_ms: now_ms)))
      }
      None -> {
        use count <- result.try(delegates_held(catalogue, spawner))

        // Check whether the spawner has reached its delegate session limit.
        case count >= limit {
          True -> Ok(AtLimit(held: count))
          False -> {
            use Nil <- result.map(statement(
              catalogue,
              sql.insert_delegate_session(spawner, key, session_id, now_ms),
            ))
            Claimed(Delegate(
              spawner:,
              parent_session:,
              child:,
              session_id:,
              last_contact_ms: now_ms,
              state: Open,
            ))
          }
        }
      }
    }
  })
}

/// The longest child name a delegate row accepts, in bytes. The stored key is a
/// session identity of 36 bytes, a slash and the name, and the column holds 64.
const delegate_child_limit = 24

/// Whether text can name a child in a delegate row: empty, for the pair's own
/// session, or a profile-name-shaped word that fits beside the parent's identity.
fn is_delegate_child(child: String) -> Bool {
  child == ""
  || is_profile_name(child)
  && bit_array.byte_size(<<child:utf8>>) <= delegate_child_limit
}

/// The text a delegate row keeps in its `parent_session` column: the parent's
/// identity alone for the pair's session, and the identity, a slash and the
/// child's name for a child's.
fn delegate_key(parent_session: String, child: String) -> String {
  case child {
    "" -> parent_session
    named -> parent_session <> "/" <> named
  }
}

/// Reads a stored key back into the parent's identity and the child's name, or
/// `Error(Nil)` for a key that is neither shape. It is total: a damaged row is
/// reported and never read as a different pair.
fn split_delegate_key(key: String) -> Result(#(String, String), Nil) {
  // A key with a slash names a child, and the name has to be there: `p/` is a
  // damaged key and is not read as the pair's session.
  use #(parent, child) <- result.try(case string.split_once(key, "/") {
    Ok(#(_parent, "")) -> Error(Nil)
    Ok(#(parent, child)) -> Ok(#(parent, child))
    Error(Nil) -> Ok(#(key, ""))
  })

  // The parent is a session identity, and the name, which may not hold a second
  // slash, fits the grammar of a child.
  case result.is_ok(ids.parse_session_id(parent)) && is_delegate_child(child) {
    True -> Ok(#(parent, child))
    False -> Error(Nil)
  }
}

/// Validates syntax of a spawner profile name, a parent session identity and a
/// child name.
fn validate_pair(
  spawner: String,
  parent_session: String,
  child: String,
) -> Result(Nil, Error) {
  case
    is_profile_name(spawner)
    && result.is_ok(ids.parse_session_id(parent_session))
    && is_delegate_child(child)
  {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid delegate session metadata"))
  }
}

/// Validates spawner name, parent session, child name, session identity, and
/// timestamp.
fn validate_delegate(
  spawner: String,
  parent_session: String,
  child: String,
  session_id: String,
  now_ms: Int,
) -> Result(Nil, Error) {
  case
    validate_pair(spawner, parent_session, child),
    result.is_ok(ids.parse_session_id(session_id)) && now_ms >= 0
  {
    Ok(Nil), True -> Ok(Nil)
    _, _ -> Error(Invalid("invalid delegate session metadata"))
  }
}

/// Reads the delegate session record of a (spawner, parent session) pair, or
/// `None` when the pair has no session yet.
///
/// A spawner outside the profile-name grammar and a parent that is not a
/// canonical session identity are `Invalid`. The registry reads the pair first,
/// so a malformed one fails before it creates anything and leaves no
/// registration behind.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delegate_for(store, "laptop", parent) == Ok(None)
/// ```
pub fn delegate_for(
  catalogue: Catalogue,
  spawner: String,
  parent_session: String,
) -> Result(Option(Delegate), Error) {
  delegate_child_for(catalogue, spawner, parent_session, "")
}

/// `delegate_for` for one named child of a pair: the session a seeded child runs
/// in, or `None` when it has none. The empty `child` is the pair's own session.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delegate_child_for(store, "laptop", parent, "seed-0123456789abcdef") == Ok(None)
/// ```
pub fn delegate_child_for(
  catalogue: Catalogue,
  spawner: String,
  parent_session: String,
  child: String,
) -> Result(Option(Delegate), Error) {
  use Nil <- result.try(validate_pair(spawner, parent_session, child))
  use rows <- result.try(query(
    catalogue,
    sql.delegate_session(spawner, delegate_key(parent_session, child)),
  ))

  // Decode the single delegate row if present.
  case rows {
    [] -> Ok(None)
    [row] -> {
      use state <- result.map(delegate_state(row.state))
      Some(Delegate(
        spawner:,
        parent_session:,
        child:,
        session_id: row.session_id,
        last_contact_ms: row.last_contact_ms,
        state:,
      ))
    }
    [_, _, ..] -> Error(Invalid("duplicate delegate session metadata"))
  }
}

/// Reads the delegate record of a session, or `None` for an ordinary session.
///
/// This is the marker the manager reads before it hands a session to another
/// orchestrator: a delegate session serves its spawner and is never moved. A
/// stored row that is duplicated, or whose spawner or parent is outside its
/// grammar, is `Invalid` and is never read as "not a delegate", because that
/// would let a damaged row release a session the design keeps in place.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delegate_of(store, session_id) == Ok(None)
/// ```
pub fn delegate_of(
  catalogue: Catalogue,
  session_id: String,
) -> Result(Option(Delegate), Error) {
  use rows <- result.try(query(catalogue, sql.delegate_of_session(session_id)))

  // Decode the delegate row referencing this session.
  case rows {
    [] -> Ok(None)
    [row] ->
      case
        is_profile_name(row.spawner),
        split_delegate_key(row.parent_session)
      {
        True, Ok(#(parent_session, child)) -> {
          use state <- result.map(delegate_state(row.state))
          Some(Delegate(
            spawner: row.spawner,
            parent_session:,
            child:,
            session_id:,
            last_contact_ms: row.last_contact_ms,
            state:,
          ))
        }
        _, _ -> Error(Invalid("invalid delegate session metadata"))
      }
    [_, _, ..] -> Error(Invalid("duplicate delegate session metadata"))
  }
}

/// Every delegate session, in session identity order, for the retention sweep
/// that deletes the ones whose spawner has gone quiet.
///
/// A stored row whose spawner or parent is outside its grammar makes the whole
/// read `Invalid`, as it does for `delegate_of`: a damaged row is reported and
/// never skipped as if it were not a delegate session.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delegates(store) == Ok([])
/// ```
pub fn delegates(catalogue: Catalogue) -> Result(List(Delegate), Error) {
  use rows <- result.try(query(catalogue, sql.all_delegate_sessions()))
  list.try_map(rows, fn(row) {
    // Validate identifiers and decode the delegate record.
    case is_profile_name(row.spawner), split_delegate_key(row.parent_session) {
      True, Ok(#(parent_session, child)) -> {
        use state <- result.map(delegate_state(row.state))
        Delegate(
          spawner: row.spawner,
          parent_session:,
          child:,
          session_id: row.session_id,
          last_contact_ms: row.last_contact_ms,
          state:,
        )
      }
      _, _ -> Error(Invalid("invalid delegate session metadata"))
    }
  })
}

/// Every delegate session one parent holds on one spawner: its own pair session,
/// if any, and the session of each seeded child. This is what a parent's release
/// walks, since the pair's row is not the only one a deleted parent leaves.
///
/// It reads the table once and keeps the rows whose parent matches, which is
/// bounded by the spawner's `max_sessions`, so no query of its own is needed.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delegates_of_parent(store, "laptop", parent) == Ok([])
/// ```
pub fn delegates_of_parent(
  catalogue: Catalogue,
  spawner: String,
  parent_session: String,
) -> Result(List(Delegate), Error) {
  use all <- result.map(delegates(catalogue))
  list.filter(all, fn(row) {
    row.spawner == spawner && row.parent_session == parent_session
  })
}

// The stored text of a state, total: a word this build does not know is a
// damaged row, never an open session.
/// Decodes the textual representation of a delegate lifecycle state.
fn delegate_state(text: String) -> Result(DelegateState, Error) {
  case text {
    "open" -> Ok(Open)
    "releasing" -> Ok(Releasing)
    "released" -> Ok(Released)
    _ -> Error(Invalid("invalid delegate session state"))
  }
}

/// Returns the canonical database string representation of a delegate state.
fn delegate_state_text(state: DelegateState) -> String {
  case state {
    Open -> "open"
    Releasing -> "releasing"
    Released -> "released"
  }
}

/// Assigns monotonic ranks to delegate states to enforce forward-only transitions.
fn delegate_state_rank(state: DelegateState) -> Int {
  case state {
    Open -> 0
    Releasing -> 1
    Released -> 2
  }
}

/// Moves a delegate session to `state`, and only forward.
///
/// Setting the state a session already has succeeds, so a repeated release
/// writes the same word. Moving back is `Conflict`: a released session is never
/// open again. A session with no delegate row is `Missing`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.set_delegate_state(store, session_id, catalogue.Releasing) == Ok(Nil)
/// ```
pub fn set_delegate_state(
  catalogue: Catalogue,
  session_id: String,
  state: DelegateState,
) -> Result(Nil, Error) {
  transaction(catalogue.connection, fn() {
    use found <- result.try(delegate_of(catalogue, session_id))

    // Ensure the delegate session exists and state transition is strictly forward.
    case found {
      None -> Error(Missing)
      Some(current) ->
        case delegate_state_rank(state) < delegate_state_rank(current.state) {
          True -> Error(Conflict)
          False ->
            statement(
              catalogue,
              sql.set_delegate_session_state(
                delegate_state_text(state),
                session_id,
              ),
            )
        }
    }
  })
}

/// A release a deleted parent session still owes an orchestrator
/// (catalogue version 16): the parent session and the `[orchestrators.<name>]`
/// that may hold children for it.
pub type RemoteRelease {
  RemoteRelease(
    /// The deleted parent session's identity on this orchestrator.
    parent_session: String,
    /// The `[orchestrators.<name>]` to send `Release` to.
    orchestrator: String,
    /// When the row was written, in Unix milliseconds.
    written_ms: Int,
  )
}

/// Writes one release row for each orchestrator, in one immediate transaction,
/// and leaves a row that is already there as it was.
///
/// The caller writes these before it deletes the parent session, so a crash
/// between the two leaves rows for a session that still exists, which are
/// harmless: a release for a pair with no children answers zero. A name outside
/// the profile-name grammar, a parent that is not a session identity and a
/// negative time are `Invalid`, and nothing is written.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.write_remote_releases(store, parent, ["box"], now_ms: 1_000) == Ok(Nil)
/// ```
pub fn write_remote_releases(
  catalogue: Catalogue,
  parent_session: String,
  orchestrators: List(String),
  now_ms now_ms: Int,
) -> Result(Nil, Error) {
  // Validate parent session ID, timestamp, and orchestrator profile names.
  use Nil <- result.try(
    case
      result.is_ok(ids.parse_session_id(parent_session))
      && now_ms >= 0
      && list.all(orchestrators, is_profile_name)
    {
      True -> Ok(Nil)
      False -> Error(Invalid("invalid remote release metadata"))
    },
  )

  transaction(catalogue.connection, fn() {
    list.try_each(orchestrators, fn(orchestrator) {
      statement(
        catalogue,
        sql.insert_remote_release(parent_session, orchestrator, now_ms),
      )
    })
  })
}

/// Every release still owed, in parent and orchestrator order.
///
/// A stored row outside the grammar makes the whole read `Invalid`, and is not
/// skipped, so a damaged row is reported.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.remote_releases(store) == Ok([])
/// ```
pub fn remote_releases(
  catalogue: Catalogue,
) -> Result(List(RemoteRelease), Error) {
  use rows <- result.try(query(catalogue, sql.all_remote_releases()))
  list.try_map(rows, fn(row) {
    case
      result.is_ok(ids.parse_session_id(row.parent_session))
      && is_profile_name(row.orchestrator)
    {
      True ->
        Ok(RemoteRelease(
          parent_session: row.parent_session,
          orchestrator: row.orchestrator,
          written_ms: row.written_ms,
        ))
      False -> Error(Invalid("invalid remote release metadata"))
    }
  })
}

/// Deletes the release row of one parent and orchestrator, once the
/// orchestrator has answered. A row that is not there is not an error.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.settle_remote_release(store, parent, "box") == Ok(Nil)
/// ```
pub fn settle_remote_release(
  catalogue: Catalogue,
  parent_session: String,
  orchestrator: String,
) -> Result(Nil, Error) {
  statement(catalogue, sql.delete_remote_release(parent_session, orchestrator))
}

/// The number of delegate sessions a spawner holds, which its `max_sessions`
/// bounds.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delegates_held(store, "laptop") == Ok(0)
/// ```
pub fn delegates_held(
  catalogue: Catalogue,
  spawner: String,
) -> Result(Int, Error) {
  use rows <- result.try(query(catalogue, sql.count_delegate_sessions(spawner)))

  // Exactly one count row is returned by the aggregation query.
  case rows {
    [row] -> Ok(row.count)
    [] | [_, _, ..] -> Error(Invalid("expected one delegate count row"))
  }
}

/// A top-level session another orchestrator's page started here
/// (protocol-change/094, catalogue version 19).
pub type Relayed {
  Relayed(
    /// The `[spawners.<name>]` key of the orchestrator that asked.
    spawner: String,
    /// The request id that orchestrator minted for the submit. A resent
    /// create carries the same one.
    request_id: String,
    /// This daemon's identity for the session.
    session_id: String,
    /// When the row was written, in Unix milliseconds.
    created_at: Int,
  )
}

/// One of the two caps a spawner's `top_level` table sets on its relayed
/// sessions.
pub type RelayedCap {
  /// Relayed sessions of the spawner that are not archived.
  RelayedSessions

  /// Creations over the rolling hour that ends at the request's clock.
  RelayedPerHour
}

/// What `claim_relayed` decided.
pub type RelayedClaim {
  /// The request id already had a row, so nothing was written. The session may
  /// still be a `Reserved` registration whose store was never made, and the
  /// caller finishes that.
  RelayedFound(record: Relayed)

  /// The request was new: the registration, in the `Reserved` state, and the
  /// row that names it were written together.
  RelayedMade(record: Relayed, registration: Registration)

  /// A cap was reached. Nothing was written.
  RelayedCapped(
    /// Which cap.
    cap: RelayedCap,
    /// Its value.
    limit: Int,
  )
}

/// One line of a spawner's relayed sessions, as `relayed_page` reads it.
pub type RelayedListing {
  RelayedListing(
    /// The row.
    record: Relayed,
    /// The session's display name, with a rename applied.
    name: String,
    /// The workspace, or the executor's workspace name.
    workspace: String,
    /// The executor the session is on, or the empty string.
    executor: String,
    /// The pool the session is in, or the empty string.
    pool: String,
    /// Whether the owner archived the session.
    visibility: Visibility,
  )
}

/// The most rows `relayed_page` returns.
pub const relayed_page_limit = 64

/// The most bytes of a request id the catalogue stores.
pub const request_id_limit = 64

/// The length of the rolling window `max_per_hour` counts over, in
/// milliseconds.
pub const relayed_hour_ms = 3_600_000

/// What a create asks the catalogue to judge: the caps of the spawner's
/// `top_level` table and the clock.
pub type RelayedLimits {
  RelayedLimits(
    /// The most relayed sessions that are not archived.
    max_sessions: Int,
    /// The most creations over the rolling hour that ends at `now_ms`.
    max_per_hour: Int,
    /// The current time, in Unix milliseconds.
    now_ms: Int,
  )
}

/// Whether the text is a request id: one to 64 ASCII letters, numbers or
/// hyphens. The orchestrator that asks mints a UUIDv7, and the grammar is
/// what keeps the id usable as part of a registration key.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_request_id("0198c0de-0000-7000-8000-000000000001")
/// assert !catalogue.is_request_id("")
/// ```
pub fn is_request_id(text: String) -> Bool {
  let graphemes = string.to_graphemes(text)
  graphemes != []
  && string.byte_size(text) <= request_id_limit
  && list.all(graphemes, fn(grapheme) {
    is_letter(grapheme)
    || grapheme == "-"
    || list.contains(string.to_graphemes("0123456789"), grapheme)
  })
}

/// The registration key a relayed create is reserved under. It is derived from
/// the spawner and the request id, so a create resent after a crash finds the
/// registration it reserved.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.relayed_key("laptop", "0198c0de") == "relayed:laptop:0198c0de"
/// ```
pub fn relayed_key(spawner: String, request_id: String) -> String {
  "relayed:" <> spawner <> ":" <> request_id
}

fn validate_relayed(spawner: String, request_id: String) -> Result(Nil, Error) {
  case is_profile_name(spawner) && is_request_id(request_id) {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid relayed session metadata"))
  }
}

/// Reads the row a create request left, or `None` when the request is new.
///
/// A spawner outside the profile-name grammar and a request id outside its own
/// are `Invalid`. A row that belongs to another spawner is `Conflict`: one
/// request id names one spawner's create.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.relayed_for(store, "laptop", "0198c0de") == Ok(None)
/// ```
pub fn relayed_for(
  catalogue: Catalogue,
  spawner: String,
  request_id: String,
) -> Result(Option(Relayed), Error) {
  use Nil <- result.try(validate_relayed(spawner, request_id))
  use rows <- result.try(query(catalogue, sql.relayed_by_request(request_id)))

  // Decode the relayed session row matching the request id.
  case rows {
    [] -> Ok(None)
    [row] ->
      case row.spawner == spawner {
        True ->
          Ok(
            Some(Relayed(
              spawner:,
              request_id:,
              session_id: row.session_id,
              created_at: row.created_at,
            )),
          )
        False -> Error(Conflict)
      }
    [_, _, ..] -> Error(Invalid("duplicate relayed session metadata"))
  }
}

/// Makes a session that another orchestrator moved here reachable by that
/// orchestrator's page, as a session its page asked for is
/// (protocol-change/108, the addendum on moved sessions), inside the caller's
/// transaction. `domain.import_session` calls it after the `Imported` row, so
/// the session, its custody and its relayed row commit together and no later
/// step can leave the session unreachable.
///
/// The row is the one `claim_relayed` writes, with a request id made from the
/// move's `op` because no create asked for the session. It is written without
/// the spawner's two caps: the owner of the other orchestrator chose the move,
/// and an import that a cap refused would leave a session the sender had
/// already retired. The row still counts toward `max_sessions` and
/// `max_per_hour` for later creates. A session that already has a row, of any
/// spawner, keeps it, so a repeat of the import writes nothing. A session that
/// had no row and returns after moving away gets one then.
///
/// It must never be called outside an enclosing catalogue transaction.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() {
/// //   catalogue.relay_import_in_transaction(store, "laptop", id, op: "0192f3c1", now_ms: 1_000)
/// // })
/// ```
@internal
pub fn relay_import_in_transaction(
  catalogue: Catalogue,
  spawner: String,
  session_id: String,
  op op: String,
  now_ms now_ms: Int,
) -> Result(Nil, Error) {
  let request_id = "moved-" <> string.replace(op, "_", "-")
  use Nil <- result.try(validate_relayed(spawner, request_id))
  use found <- result.try(relayed_of(catalogue, session_id))

  // Only a session with no row gets one.
  case found {
    Some(_) -> Ok(Nil)
    None ->
      statement(
        catalogue,
        sql.insert_relayed_session(request_id, spawner, session_id, now_ms),
      )
  }
}

/// Reads the relayed row of a session, or `None` for a session no orchestrator
/// asked for.
///
/// A stored row that is duplicated is `Invalid` and is never read as "not
/// relayed", because that would let a damaged row hand a relayed session's
/// conversation to a caller that must not have it.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.relayed_of(store, session_id) == Ok(None)
/// ```
pub fn relayed_of(
  catalogue: Catalogue,
  session_id: String,
) -> Result(Option(Relayed), Error) {
  use rows <- result.try(query(catalogue, sql.relayed_of_session(session_id)))

  // Decode the relayed session row for this session ID if present.
  case rows {
    [] -> Ok(None)
    [row] ->
      Ok(
        Some(Relayed(
          spawner: row.spawner,
          request_id: row.request_id,
          session_id:,
          created_at: row.created_at,
        )),
      )
    [_, _, ..] -> Error(Invalid("duplicate relayed session metadata"))
  }
}

/// How many relayed sessions of the spawner are not archived. The count joins
/// the rows against the catalogue's own archive state, so archiving a session
/// frees its place the moment the archive commits.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.relayed_held(store, "laptop") == Ok(0)
/// ```
pub fn relayed_held(
  catalogue: Catalogue,
  spawner: String,
) -> Result(Int, Error) {
  use rows <- result.try(query(catalogue, sql.count_relayed_held(spawner)))

  // Exactly one count row is returned by the count query.
  case rows {
    [row] -> Ok(row.count)
    [] | [_, _, ..] -> Error(Invalid("expected one relayed count row"))
  }
}

/// How many creations the spawner has had since `since_ms`, in Unix
/// milliseconds.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.relayed_since(store, "laptop", 0) == Ok(0)
/// ```
pub fn relayed_since(
  catalogue: Catalogue,
  spawner: String,
  since_ms: Int,
) -> Result(Int, Error) {
  use rows <- result.try(query(
    catalogue,
    sql.count_relayed_since(spawner, since_ms),
  ))

  // Exactly one count row is returned by the time-windowed count query.
  case rows {
    [row] -> Ok(row.count)
    [] | [_, _, ..] -> Error(Invalid("expected one relayed count row"))
  }
}

/// Records, or finds, the session another orchestrator's page asked for, in
/// the caller's existing immediate transaction (protocol-change/094).
///
/// The steps run in this order, and every one is in the caller's transaction,
/// so none of them can be interleaved with another create:
///
/// 1. A request id that has a row answers `RelayedFound` and writes nothing.
/// 2. The spawner's sessions that are not archived, and its creations over the
///    last hour, are counted against the limits. A cap that is reached answers
///    `RelayedCapped` and writes nothing.
/// 3. `reserve` writes the registration in the `Reserved` state, with whatever
///    else must commit with it, and the row naming it is inserted.
///
/// `reserve` is the caller's step because the registration's domain mapping
/// belongs to `storage/domain`, which sits above this module.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.claim_relayed(store, "laptop", id, limits, reserve) })
/// ```
@internal
pub fn claim_relayed(
  catalogue: Catalogue,
  spawner: String,
  request_id: String,
  limits: RelayedLimits,
  reserve: fn() -> Result(Registration, Error),
) -> Result(RelayedClaim, Error) {
  use found <- result.try(relayed_for(catalogue, spawner, request_id))

  // Return existing record on retry or evaluate limits for a new creation.
  case found {
    Some(record) -> Ok(RelayedFound(record:))
    None -> {
      use held <- result.try(relayed_held(catalogue, spawner))
      use recent <- result.try(relayed_since(
        catalogue,
        spawner,
        limits.now_ms - relayed_hour_ms,
      ))

      // Enforce total active and hourly relayed session rate limits.
      case held >= limits.max_sessions, recent >= limits.max_per_hour {
        True, _ ->
          Ok(RelayedCapped(cap: RelayedSessions, limit: limits.max_sessions))
        False, True ->
          Ok(RelayedCapped(cap: RelayedPerHour, limit: limits.max_per_hour))
        False, False -> {
          use registration <- result.try(reserve())
          use Nil <- result.map(statement(
            catalogue,
            sql.insert_relayed_session(
              request_id,
              spawner,
              registration.id,
              limits.now_ms,
            ),
          ))
          RelayedMade(
            record: Relayed(
              spawner:,
              request_id:,
              session_id: registration.id,
              created_at: limits.now_ms,
            ),
            registration:,
          )
        }
      }
    }
  }
}

/// Lists a spawner's relayed sessions newest first, at most `limit` of them
/// (and never more than `relayed_page_limit`), after the identity `after`. An
/// empty `after` starts at the newest. Archived sessions are not listed, so the
/// listing is bounded by the spawner's `max_sessions` however many it has
/// archived.
///
/// The read opens no conversation file. A page is a coherent snapshot, and the
/// caller continues after the last row's identity.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.relayed_page(store, "laptop", after: "", limit: 64) == Ok([])
/// ```
pub fn relayed_page(
  catalogue: Catalogue,
  spawner: String,
  after after: String,
  limit limit: Int,
) -> Result(List(RelayedListing), Error) {
  // Validate spawner profile name before listing relayed sessions.
  use Nil <- result.try(case is_profile_name(spawner) {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid relayed session metadata"))
  })

  let bound = int.max(1, int.min(limit, relayed_page_limit))
  snapshot(catalogue.connection, fn() {
    // Choose between first page or subsequent continuation page.
    case after {
      "" -> {
        use rows <- result.try(query(
          catalogue,
          sql.relayed_first_page(spawner, bound),
        ))
        list.try_map(rows, fn(row) {
          relayed_listing(
            spawner,
            row.request_id,
            row.session_id,
            row.created_at,
            row.name,
            row.workspace,
            row.executor,
            row.pool,
            row.archived,
          )
        })
      }
      after -> {
        use rows <- result.try(query(
          catalogue,
          sql.relayed_page_after(spawner, after, bound),
        ))
        list.try_map(rows, fn(row) {
          relayed_listing(
            spawner,
            row.request_id,
            row.session_id,
            row.created_at,
            row.name,
            row.workspace,
            row.executor,
            row.pool,
            row.archived,
          )
        })
      }
    }
  })
}

/// Decodes a flat query row into a RelayedListing record with mapped visibility.
fn relayed_listing(
  spawner: String,
  request_id: String,
  session_id: String,
  created_at: Int,
  name: String,
  workspace: String,
  executor: String,
  pool: String,
  archived: Int,
) -> Result(RelayedListing, Error) {
  // Decode the integer archived flag into a typed Visibility value.
  use visibility <- result.map(case archived {
    0 -> Ok(Active)
    1 -> Ok(Archived)
    _ -> Error(Invalid("invalid archive metadata"))
  })

  RelayedListing(
    record: Relayed(spawner:, request_id:, session_id:, created_at:),
    name:,
    workspace:,
    executor:,
    pool:,
    visibility:,
  )
}

/// How long one spend bucket is, in milliseconds.
pub const spend_bucket_ms = 3_600_000

/// How many buckets make the rolling day a spawner's caps are judged over.
pub const spend_day_buckets = 24

/// What a spawner has used over a rolling day (catalogue version 17).
pub type Spend {
  Spend(
    /// Tokens its children used: input plus output.
    tokens: Int,
    /// Spawns admitted for it.
    spawns: Int,
  )
}

/// The bucket a clock reading falls in: the reading divided by the bucket
/// length, so a bucket is an hour of Unix time and not an hour since the
/// daemon started.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.spend_bucket(7_199_999) == 1
/// ```
pub fn spend_bucket(now_ms: Int) -> Int {
  now_ms / spend_bucket_ms
}

/// Adds tokens and spawns to the bucket `now_ms` falls in, and removes the
/// spawner's buckets that have left the rolling day, in one immediate
/// transaction.
///
/// The prune is in the write so the table stays bounded without a sweep: a
/// spawner has at most one row per bucket of the day it is judged over, and the
/// next write after a bucket expires removes it. A name outside the profile-name
/// grammar, a negative time and a negative amount are `Invalid`, and nothing is
/// written.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.add_spawner_spend(store, "laptop", now_ms: 1_000, tokens: 512, spawns: 0)
/// // == Ok(Nil)
/// ```
pub fn add_spawner_spend(
  catalogue: Catalogue,
  spawner: String,
  now_ms now_ms: Int,
  tokens tokens: Int,
  spawns spawns: Int,
) -> Result(Nil, Error) {
  // Validate spawner profile name, timestamp, and spend metrics.
  use Nil <- result.try(
    case is_profile_name(spawner) && now_ms >= 0 && tokens >= 0 && spawns >= 0 {
      True -> Ok(Nil)
      False -> Error(Invalid("invalid spawner spend metadata"))
    },
  )

  let bucket = spend_bucket(now_ms)
  transaction(catalogue.connection, fn() {
    use Nil <- result.try(statement(
      catalogue,
      sql.add_spawner_spend(spawner, bucket, tokens, spawns),
    ))
    statement(
      catalogue,
      sql.prune_spawner_spend(spawner, bucket - spend_day_buckets + 1),
    )
  })
}

/// What a spawner has used over the rolling day that ends at `now_ms`: the
/// sum of its buckets from `spend_day_buckets - 1` before the reading's bucket
/// up to and including it. A spawner with no rows has used nothing.
///
/// This is one bounded read of at most `spend_day_buckets` rows. A bucket after
/// the reading's (a clock that stepped back) counts too, which errs toward
/// refusing; a stored amount outside its range makes the read `Invalid`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.spawner_spend(store, "laptop", now_ms: 1_000) == Ok(Spend(tokens: 0, spawns: 0))
/// ```
pub fn spawner_spend(
  catalogue: Catalogue,
  spawner: String,
  now_ms now_ms: Int,
) -> Result(Spend, Error) {
  // Validate spawner profile name and timestamp before querying spend.
  use Nil <- result.try(case is_profile_name(spawner) && now_ms >= 0 {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid spawner spend metadata"))
  })

  let first = spend_bucket(now_ms) - spend_day_buckets + 1
  use rows <- result.try(query(
    catalogue,
    sql.spawner_spend_since(spawner, first),
  ))
  list.try_fold(rows, Spend(tokens: 0, spawns: 0), fn(total, row) {
    case row.tokens >= 0 && row.spawns >= 0 {
      True ->
        Ok(Spend(
          tokens: total.tokens + row.tokens,
          spawns: total.spawns + row.spawns,
        ))
      False -> Error(Invalid("invalid spawner spend metadata"))
    }
  })
}

/// Removes one registration and every catalogue row that refers to it.
///
/// The registration, its memberships, its display name and subtitle, a workspace default
/// naming it, its domain mapping and the provenance of an import are removed in one immediate transaction, so no reader can
/// observe a catalogue whose foreign keys point at a session that is half
/// gone. The domain record itself survives: a domain owns remembered notes
/// for a workspace and outlives any one conversation that fed it.
///
/// A session that is moving or has moved is `Conflict`: its move row is the only
/// record of who owns it.
///
/// This never touches the conversation database on disk. The caller unlinks
/// the file after this returns, which is the safe order: a crash between the
/// two leaves an unreferenced file rather than a registration pointing at a
/// file that no longer exists.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.delete(catalogue, session_id)
/// ```
pub fn delete(catalogue: Catalogue, id: String) -> Result(Registration, Error) {
  transaction(catalogue.connection, fn() {
    use record <- result.try(get(catalogue, id))

    // A session in the middle of a move, or one that already moved, is not
    // this catalogue's to delete: the row is the only record of who owns it,
    // and the move's tombstone has no way out. An imported session's row is
    // only provenance, so it leaves with the session.
    use current <- result.try(stored_custody(catalogue, id))

    // Verify custody state allows deletion and remove imported move rows.
    use Nil <- result.try(case current {
      Moving(..) | Moved(..) -> Error(Conflict)
      Imported(..) -> statement(catalogue, sql.delete_session_move(id))
      Resident -> Ok(Nil)
    })

    // A deletion mark (version 14) refers to the registration, and a delete
    // that went through the directory's record leaves with its mark.
    use Nil <- result.try(statement(catalogue, sql.delete_session_deletion(id)))

    // A kept start failure refers to the registration the same way.
    use Nil <- result.try(statement(catalogue, sql.delete_start_failure(id)))

    // Dependants first: foreign keys are enabled on this connection, so the
    // registration row cannot leave while anything still references it.
    use Nil <- result.try(statement(catalogue, sql.delete_session_default(id)))
    use Nil <- result.try(statement(
      catalogue,
      sql.delete_session_memberships(id),
    ))
    use Nil <- result.try(statement(catalogue, sql.delete_session_domain(id)))
    use Nil <- result.try(statement(catalogue, sql.restore_session(id)))

    // The display name and the subtitle are keyed by session id and nothing
    // else, so each would otherwise outlive the registration and be inherited by a later session
    // that happened to reuse the identity.
    use Nil <- result.try(statement(
      catalogue,
      sql.delete_session_display_name(id),
    ))
    use Nil <- result.try(statement(catalogue, sql.delete_session_subtitle(id)))

    // A delegate session's row names its registration, so it leaves first. The
    // spawner's cap then counts one session fewer.
    use Nil <- result.try(statement(catalogue, sql.delete_delegate_session(id)))

    // A relayed session's row (version 19) names the registration the same
    // way and leaves with it, so the spawner's caps count one session fewer.
    use Nil <- result.try(statement(catalogue, sql.delete_relayed_session(id)))
    use Nil <- result.try(statement(
      catalogue,
      sql.delete_session_agency_limits(id),
    ))

    // A session created in a worktree (version 24) leaves its base with it, so
    // a later session that reuses the identity does not inherit the choice.
    use Nil <- result.try(statement(
      catalogue,
      sql.delete_session_worktree_base(id),
    ))

    // A session's place in a project (version 26) names the registration, and a
    // later session that reuses the identity must not inherit the project.
    use Nil <- result.try(statement(catalogue, sql.delete_project_member(id)))

    // The attention summary (version 22) names the registration too, and a
    // later session that reuses the identity must not inherit its counts.
    use Nil <- result.try(statement(catalogue, sql.delete_session_attention(id)))

    // The insights copy and every reader's marks (version 25) name the
    // registration, so they leave before it, and a later session that reuses
    // the identity inherits no insights, place or mark.
    use Nil <- result.try(delete_insights_in_transaction(catalogue, id))
    use Nil <- result.try(statement(catalogue, sql.delete_registration(id)))

    // The revision moves so an open listing page is refused rather than
    // silently continuing after a row it already returned has gone.
    use Nil <- result.try(statement(
      catalogue,
      sql.increment_catalogue_revision(),
    ))
    Ok(record)
  })
}

/// Looks up the session ID configured as default for the given workspace.
fn default_identity(
  catalogue: Catalogue,
  workspace: String,
) -> Result(String, Error) {
  use rows <- result.try(query(catalogue, sql.workspace_default(workspace)))

  // Decode the default session identity row.
  case rows {
    [sql.WorkspaceDefault(id)] -> Ok(id)
    [] -> Error(Missing)
    [_, _, ..] -> Error(Invalid("duplicate workspace default"))
  }
}

/// Lists one identity-ordered metadata page from a coherent SQLite snapshot.
///
/// Use an empty `after` for the first page. Restart pagination if a subsequent
/// page has a different revision. No page scan opens conversation databases.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.page(catalogue, after: "")
/// ```
pub fn page(catalogue: Catalogue, after after: String) -> Result(Page, Error) {
  page_for(catalogue, after, Active)
}

/// Lists one bounded owner archive page without opening conversation files.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.archived_page(store, after: "")
/// ```
@internal
pub fn archived_page(
  catalogue: Catalogue,
  after after: String,
) -> Result(Page, Error) {
  page_for(catalogue, after, Archived)
}

/// Reads one snapshot page of registrations filtered by visibility status.
fn page_for(
  catalogue: Catalogue,
  after: String,
  visibility: Visibility,
) -> Result(Page, Error) {
  // Map visibility domain type to database archived integer column.
  let archived = case visibility {
    Active -> 0
    Archived -> 1
  }

  snapshot(catalogue.connection, fn() {
    use revision <- result.try(revision(catalogue))
    use rows <- result.try(query(
      catalogue,
      sql.registration_page(after, archived),
    ))
    use records <- result.try(
      list.try_map(rows, fn(row) {
        decoded(
          Registration(
            id: row.session_id,
            path: row.path,
            workspace: row.workspace,
            name: row.name,
            configuration: row.configuration,
            created_at: row.created_at,
            request_key: row.request_key,
            state: Reserved,
            profile: stored_profile(row.profile),
            model: stored_model(row.model),
            executor: row.executor,
            pool: row.pool,
            subtitle: option.then(row.subtitle, stored_subtitle),
          ),
          row.state,
        )
      }),
    )
    Ok(Page(revision:, records:))
  })
}

/// Reads the current monotonic revision number of the catalogue database.
fn revision(catalogue: Catalogue) -> Result(Int, Error) {
  use rows <- result.try(query(catalogue, sql.catalogue_revision()))

  // Exactly one catalogue revision row must exist.
  case rows {
    [sql.CatalogueRevision(revision)] -> Ok(revision)
    [] | [_, _, ..] -> Error(Invalid("expected one catalogue revision"))
  }
}

/// Lists only registrations with a valid membership for this principal.
///
/// Authorization precedes pagination in SQL, so neither an empty filtered page
/// nor its continuation identity reveals an unrelated registration. This is an
/// internal read capability; the daemon authenticates the credential on each
/// page. The global revision can reveal metadata activity, not hidden identities.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.member_page(store, principal.id, after: "")
/// ```
@internal
pub fn member_page(
  catalogue: Catalogue,
  principal_id: String,
  after after: String,
) -> Result(Page, Error) {
  snapshot(catalogue.connection, fn() {
    use revision <- result.try(revision(catalogue))
    use rows <- result.try(query(
      catalogue,
      sql.member_registration_page(principal_id, after),
    ))
    use records <- result.try(
      list.try_map(rows, fn(row) {
        decoded(
          Registration(
            id: row.session_id,
            path: row.path,
            workspace: row.workspace,
            name: row.name,
            configuration: row.configuration,
            created_at: row.created_at,
            request_key: row.request_key,
            state: Reserved,
            profile: stored_profile(row.profile),
            model: stored_model(row.model),
            executor: row.executor,
            pool: row.pool,
            subtitle: option.then(row.subtitle, stored_subtitle),
          ),
          row.state,
        )
      }),
    )
    Ok(Page(revision:, records:))
  })
}

/// The most folders the catalogue remembers. A creation that would make an
/// eleventh forgets the oldest, so the list a page draws stays short and the
/// table cannot grow without bound.
pub const recent_folder_limit = 10

/// Remembers a folder a session was just created in, as the newest.
///
/// A folder already remembered moves to the front instead of appearing twice,
/// and one that falls past `recent_folder_limit` is forgotten. The delete, the
/// insert and the trim commit together, so a reader never sees the folder
/// twice or the list over its bound. The text is the daemon's canonical
/// workspace path; an empty one or one longer than a path may be is refused
/// rather than stored. Recency is the table's sequence, not a clock, so the
/// order survives a restart and a clock that moves backward.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.remember_folder(store, "/Users/o/code/app")
/// ```
pub fn remember_folder(
  catalogue: Catalogue,
  workspace: String,
) -> Result(Nil, Error) {
  case workspace != "" && string.byte_size(workspace) <= 4096 {
    False -> Error(Invalid("recent folder is empty or too long"))
    True ->
      transaction(catalogue.connection, fn() {
        use Nil <- result.try(statement(
          catalogue,
          sql.delete_recent_folder(workspace),
        ))
        use Nil <- result.try(statement(
          catalogue,
          sql.insert_recent_folder(workspace),
        ))
        statement(catalogue, sql.trim_recent_folders(recent_folder_limit))
      })
  }
}

/// One remembered folder: its path, and the identity the table gave it when it
/// was remembered. The identity is the table's sequence, which no later row
/// reuses, so a page that keys its list by it and a press that names it can only
/// reach that entry, or nothing once it is gone or remembered again.
pub type Recent {
  Recent(id: Int, workspace: String)
}

/// The remembered folders, newest first.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.recent_folders(store)
/// ```
pub fn recent_folders(catalogue: Catalogue) -> Result(List(Recent), Error) {
  query(catalogue, sql.recent_folders())
  |> result.map(list.map(_, fn(row) { Recent(row.seq, row.workspace) }))
}

/// Forgets one remembered folder by its identity. An identity that is not
/// remembered (forgotten already, or remembered again since) is not an error:
/// the list is what the caller asked for either way.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.forget_folder(store, 4)
/// ```
pub fn forget_folder(catalogue: Catalogue, id: Int) -> Result(Nil, Error) {
  statement(catalogue, sql.forget_recent_folder(id))
}

/// Closes the metadata connection without stopping or opening any session.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.close(catalogue)
/// ```
pub fn close(catalogue: Catalogue) -> Result(Nil, Error) {
  sqlight.close(catalogue.connection) |> result.map_error(sql_error)
}

// The three unique keys share a generated row type. Empty arguments exclude
// unused keys because valid registrations cannot contain an empty key or path.
/// Queries registration rows matching session id, request key, or database path.
fn find(catalogue: Catalogue, id: String, request_key: String, path: String) {
  use rows <- result.try(query(
    catalogue,
    sql.find_registrations(id, request_key, path),
  ))
  list.try_map(rows, fn(row) {
    decoded(
      Registration(
        id: row.session_id,
        path: row.path,
        workspace: row.workspace,
        name: row.name,
        configuration: row.configuration,
        created_at: row.created_at,
        request_key: row.request_key,
        state: Reserved,
        profile: stored_profile(row.profile),
        model: stored_model(row.model),
        executor: row.executor,
        pool: row.pool,
        subtitle: None,
      ),
      row.state,
    )
  })
}

/// Validates a decoded registration record and parses its stored state text.
fn decoded(record: Registration, state: String) -> Result(Registration, Error) {
  use Nil <- result.try(validate(record))

  // Decode the database state string into a typed RegistrationState.
  case state {
    "reserved" -> Ok(record)
    "saved" -> Ok(Registration(..record, state: Saved))
    _ -> Error(Invalid("unknown registration state"))
  }
}

/// Runs a generated internal query on the catalogue's existing connection.
/// The daemon still owns serialization; this creates no second connection.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.query(store, sql.access_owner())
/// ```
@internal
pub fn query(
  catalogue: Catalogue,
  generated: #(String, List(dev.Param), decode.Decoder(a)),
) {
  let #(text, params, decoder) = generated
  use arguments <- result.try(list.try_map(params, parameter))
  sqlight.query(
    text,
    on: catalogue.connection,
    with: arguments,
    expecting: decoder,
  )
  |> result.map_error(sql_error)
}

/// Runs a generated internal statement under the catalogue's current owner.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.statement(store, sql.revoke_access_credential(digest))
/// ```
@internal
pub fn statement(catalogue: Catalogue, generated: #(String, List(dev.Param))) {
  let #(text, params) = generated
  query(catalogue, #(text, params, decode.success(Nil))) |> result.replace(Nil)
}

// These queries bind strings, integers and nullable values of those. Parrot
// types a parameter that assigns a nullable column as `ParamNullable`: a
// present value binds as itself and an absent one binds NULL. The attention
// summary relies on that to clear `oldest_open_at` when nothing is open. Any
// other parameter type is refused, so a generator change that introduces one
// must add an explicit conversion here.
/// Converts an internal query parameter into an sqlight value.
fn parameter(param: dev.Param) -> Result(sqlight.Value, Error) {
  case param {
    dev.ParamInt(value) -> Ok(sqlight.int(value))
    dev.ParamString(value) -> Ok(sqlight.text(value))
    dev.ParamNullable(Some(value)) -> parameter(value)
    dev.ParamNullable(None) -> Ok(sqlight.null())
    dev.ParamFloat(_)
    | dev.ParamBool(_)
    | dev.ParamBitArray(_)
    | dev.ParamTimestamp(_)
    | dev.ParamDate(_)
    | dev.ParamList(_)
    | dev.ParamDynamic(_) ->
      Error(Invalid("unsupported generated catalogue parameter"))
  }
}

/// Validates the structural integrity and semantic invariants of a registration record.
fn validate(record: Registration) -> Result(Nil, Error) {
  use _id <- result.try(
    ids.parse_session_id(record.id)
    |> result.replace_error(Invalid("invalid canonical session ID")),
  )

  // A local workspace is an absolute path and a registered one is a name, and
  // the two grammars cannot overlap because a name has no `/`. That is what
  // lets every later reader tell them apart from the text alone.
  let placed = case record.executor, record.pool {
    "", "" -> string.starts_with(record.workspace, "/")
    executor, "" ->
      is_executor_name(executor) && is_workspace_name(record.workspace)
    "", pool -> is_pool_name(pool) && is_workspace_name(record.workspace)
    executor, pool ->
      is_executor_name(executor)
      && is_pool_name(pool)
      && is_workspace_name(record.workspace)
  }

  // Verify paths, placement, request key, and creation timestamp.
  case
    string.starts_with(record.path, "/")
    && placed
    && record.request_key != ""
    && record.created_at >= 0
  {
    True -> {
      // Validate optional profile name syntax.
      use Nil <- result.try(case record.profile {
        None -> Ok(Nil)
        Some(name) ->
          case is_profile_name(name) {
            True -> Ok(Nil)
            False ->
              Error(Invalid("registration profile is not a profile name"))
          }
      })

      // Validate optional model key syntax.
      case record.model {
        None -> Ok(Nil)
        Some(key) ->
          case is_model_key(key) {
            True -> Ok(Nil)
            False -> Error(Invalid("registration model is not a model key"))
          }
      }
    }
    False ->
      Error(Invalid(
        "registration needs an absolute database path, a workspace path or an executor's workspace name, a request key and a nonnegative creation time",
      ))
  }
}

/// The longest profile name, in bytes.
pub const profile_name_limit = 32

/// Whether text is a model profile name: one to `profile_name_limit` characters
/// of lowercase ASCII letters, digits, `_` and `-`, beginning with a letter. It
/// is the one grammar for a `[profiles.<name>]` table key, a `--profile`
/// argument and a stored registration, so the same word means the same thing
/// in the configuration file, on the wire and in the catalogue.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_profile_name("deepseek")
/// assert catalogue.is_profile_name("glm-5_3")
/// assert !catalogue.is_profile_name("")
/// assert !catalogue.is_profile_name("9lives")
/// assert !catalogue.is_profile_name("Deep Seek")
/// ```
pub fn is_profile_name(text: String) -> Bool {
  let bytes = bit_array.from_string(text)
  let size = bit_array.byte_size(bytes)

  // Accepted names are ASCII, so byte and grapheme bounds are identical.
  // Reject the size before walking; even an enormous invalid name costs O(1).
  case bytes {
    <<first, rest:bits>>
      if first >= 97 && first <= 122 && size <= profile_name_limit
    -> profile_name_tail(rest)
    _ -> False
  }
}

/// Checks the remaining ASCII bytes after the required lowercase first letter.
fn profile_name_tail(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bits>>
      if byte >= 97
      && byte <= 122
      || byte >= 48
      && byte <= 57
      || byte == 95
      || byte == 45
    -> profile_name_tail(rest)
    _ -> False
  }
}

/// The longest model key a registration, the wire and the web form carry, in
/// bytes. It is the catalogue column's bound.
pub const model_key_limit = 64

/// Whether text is a model key a session may be created with: one to
/// `model_key_limit` bytes. A `[models.<key>]` key is any TOML key and has no
/// grammar, so the bound is all this checks. Whether a configuration defines the
/// key is the daemon's check against that configuration
/// (`client/daemon/profiles.check_model`), made before a registration exists and
/// again at every open.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_model_key("baseten-glm-5-3")
/// assert catalogue.is_model_key("opus 4.8")
/// assert !catalogue.is_model_key("")
/// assert !catalogue.is_model_key(string.repeat("k", 65))
/// ```
pub fn is_model_key(text: String) -> Bool {
  let size = bit_array.byte_size(bit_array.from_string(text))
  size >= 1 && size <= model_key_limit
}

fn is_letter(grapheme: String) -> Bool {
  list.contains(string.to_graphemes("abcdefghijklmnopqrstuvwxyz"), grapheme)
}

/// Whether text is an executor name: the key of an `[executors.<name>]` table
/// in the orchestrator's configuration. It has the grammar of a profile name,
/// so a configuration key means the same thing on the wire and in a stored
/// registration (protocol-change/078).
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_executor_name("build-box")
/// assert !catalogue.is_executor_name("Build Box")
/// ```
pub fn is_executor_name(text: String) -> Bool {
  is_profile_name(text)
}

/// Whether text is a pool name: the key of a `[pools.<name>]` table in the
/// orchestrator's configuration. It has the grammar of an executor name, so a
/// pool and an executor are named alike on the wire and in a stored
/// registration (protocol-change/078).
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_pool_name("linux-builders")
/// assert !catalogue.is_pool_name("Linux Builders")
/// ```
pub fn is_pool_name(text: String) -> Bool {
  is_profile_name(text)
}

/// The longest registered workspace name, in bytes.
pub const workspace_name_limit = 128

/// Whether text is the name of a workspace registered on an executor: one to
/// `workspace_name_limit` bytes with no `/` and no NUL. The executor validates
/// the name against its own `[workspaces.<name>]` table when a scope attaches;
/// the orchestrator only needs a string that cannot be mistaken for, or joined
/// into, a path on its own disk. A name has no `/`, so it can never be an
/// absolute path, which is how a stored workspace tells the two apart.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_workspace_name("loom")
/// assert !catalogue.is_workspace_name("")
/// assert !catalogue.is_workspace_name("/work/loom")
/// assert !catalogue.is_workspace_name("a/b")
/// ```
pub fn is_workspace_name(text: String) -> Bool {
  text != ""
  && string.byte_size(text) <= workspace_name_limit
  && !string.contains(text, "/")
  && !string.contains(text, "\u{0}")
}

/// Whether text may name the commit-ish a session's worktree branches from: 1
/// to 255 bytes, not starting with `-` (which Git would read as an option), and
/// with no space or control character. Whether the name resolves in the folder
/// is Git's to say when the worktree is made. `workspaces.usable_base` applies
/// the same rule to `[workspaces.<name>] base`.
///
/// ## Examples
///
/// ```gleam
/// assert catalogue.is_worktree_base("origin/main")
/// assert !catalogue.is_worktree_base("--detach")
/// assert !catalogue.is_worktree_base("a b")
/// ```
pub fn is_worktree_base(text: String) -> Bool {
  text != ""
  && string.byte_size(text) <= 255
  && !string.starts_with(text, "-")
  && list.all(string.to_utf_codepoints(text), fn(point) {
    let code = string.utf_codepoint_to_int(point)
    code > 32 && code != 127
  })
}

// The column's default, the empty string, means no profile. Any other text is
// kept as it was stored and judged by `validate`, so a value that is not a
// profile name fails the read with `Invalid` instead of reading as no profile:
// a session that was created under a profile must not quietly open under the
// default roles because its row was damaged.
fn stored_profile(text: String) -> Option(String) {
  case text {
    "" -> None
    name -> Some(name)
  }
}

// The model column follows the profile column's rule: the default, the empty
// string, means no choice, and any other text is kept as stored and judged by
// `validate`, so a damaged value fails the read instead of opening the session
// on the default model.
fn stored_model(text: String) -> Option(String) {
  case text {
    "" -> None
    key -> Some(key)
  }
}

/// Executes a scalar integer query over the connection.
fn number(connection: sqlight.Connection, sql: String) -> Result(Int, Error) {
  use values <- result.try(
    sqlight.query(
      sql,
      on: connection,
      with: [],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(sql_error),
  )

  // Ensure exactly one scalar value was returned.
  case values {
    [value] -> Ok(value)
    [] | [_, _, ..] -> Error(Invalid("expected one catalogue metadata row"))
  }
}

fn transaction(
  connection: sqlight.Connection,
  run: fn() -> Result(a, Error),
) -> Result(a, Error) {
  transact(connection, Write, run)
}

// Generated query cardinality is not transaction intent: writes may return rows.
// Read-only compound reads take a coherent snapshot without reserving the writer.
type Intent {
  Read
  Write
}

fn snapshot(
  connection: sqlight.Connection,
  run: fn() -> Result(a, Error),
) -> Result(a, Error) {
  transact(connection, Read, run)
}

/// Executes a callback inside a SQLite transaction, committing on success or rolling back on error.
fn transact(
  connection: sqlight.Connection,
  intent: Intent,
  run: fn() -> Result(a, Error),
) -> Result(a, Error) {
  // Select deferred or immediate transaction mode according to intent.
  let begin = case intent {
    Read -> "BEGIN DEFERRED"
    Write -> "BEGIN IMMEDIATE"
  }

  use Nil <- result.try(execute(connection, begin))
  let outcome =
    run()
    |> result.try(fn(value) {
      execute(connection, "COMMIT") |> result.replace(value)
    })

  // Return the committed outcome or roll back and return the failure.
  case outcome {
    Ok(value) -> Ok(value)
    Error(error) -> {
      let _rolled_back = execute(connection, "ROLLBACK")
      Error(error)
    }
  }
}

/// Whether a project takes new work. An archived project keeps its row, its
/// workers' rows and its ledger file; the word is the owner's.
pub type ProjectState {
  /// The project is in use.
  ProjectActive

  /// The owner retired the project. Nothing in the catalogue deletes it.
  ProjectArchived
}

/// A project (protocol-change/106, catalogue version 20): one workspace, the
/// router session that serves it, and the ledger file that holds its history.
/// The catalogue records the ledger's path and never opens the file.
pub type Project {
  Project(
    /// The project's identity, one to 64 bytes of printable text.
    id: String,
    /// The workspace the project is bound to. The first version binds exactly
    /// one, and no two projects share it.
    workspace: String,
    /// The registered session that is the project's router. It is the router of
    /// this project only, and a registration naming it cannot be deleted while
    /// the project stands.
    router_session: String,
    /// The project's SQLite ledger file, as the daemon canonicalized it.
    ledger_path: String,
    /// Whether the project takes new work.
    state: ProjectState,
    /// Creation time in Unix milliseconds, read from the system clock.
    created_ms: Int,
  )
}

/// The binding of one worker session to the n-th assignment of a ticket.
pub type ProjectWorker {
  ProjectWorker(
    /// The worker's registered session.
    session_id: String,
    /// The project the worker belongs to.
    project: String,
    /// The ticket the worker was assigned, one to 128 bytes of printable text.
    ticket: String,
    /// Which assignment of the ticket this session is. The worker's request key
    /// derives from the pair, so a ticket's n-th assignment binds one session.
    seq: Int,
  )
}

/// What a session is to project mode. It is a typed answer so that a site which
/// must decide what to do with a session matches on every case; a new case then
/// fails to compile there. It is not a field of any other standing type.
pub type ProjectStanding {
  /// The session belongs to no project.
  NotProject

  /// The session is the router of a project.
  RouterOf(
    /// The project's identity.
    project: String,
  )

  /// The session is a worker bound to an assignment.
  WorkerOf(
    /// The project's identity.
    project: String,
    /// The ticket the session was assigned.
    ticket: String,
    /// Which assignment of the ticket the session is.
    seq: Int,
  )

  /// The session is an ordinary one the owner put in a project.
  MemberOf(
    /// The project's identity.
    project: String,
  )
}

/// What the owner says about a project (protocol-change/138).
pub type ProjectDetails {
  ProjectDetails(
    /// The project's name, one line of 1 to 256 bytes.
    name: String,
    /// A description, at most 2048 bytes. Of the project's models only its
    /// router reads it.
    description: String,
    /// Standing guidance carried in the prompt of the project's sessions, at
    /// most 16384 bytes.
    instructions: String,
    /// What belongs in the project and what does not, at most 500 bytes
    /// (protocol-change/139). The router reads it, and with
    /// `[project] router = "jev"` it is sent to the decision service.
    routing_note: String,
    /// How many times these were changed. A project nobody described is at 0.
    revision: Int,
  )
}

/// One member session of a project.
pub type ProjectMember {
  ProjectMember(
    /// The registered session.
    session_id: String,
    /// When the owner added it, in Unix milliseconds.
    added_ms: Int,
  )
}

/// The most bytes a project id holds.
pub const project_id_limit = 64

/// The most bytes a ticket id holds in a worker binding.
pub const project_ticket_limit = 128

/// The most bytes a project's name holds.
pub const project_name_limit = 256

/// The most bytes a project's description holds.
pub const project_description_limit = 2048

/// The most bytes a project's instructions hold.
pub const project_instructions_limit = 16_384

/// The most bytes a project's routing note holds.
pub const project_routing_note_limit = 500

/// The most bytes a workspace or ledger path holds in a project row.
pub const project_path_limit = 4096

/// Records a project in the caller's transaction.
///
/// The router session must be registered and must have no standing yet: a
/// session that is already a router or a worker is `Conflict`, and so is a
/// project id or workspace that another project holds, because the schema's
/// primary key and unique indexes refuse the row and this function answers the
/// refusal as `Conflict`. A malformed field is `Invalid` and nothing is
/// written.
///
/// This writes one row and takes no transaction of its own, because its caller
/// creates the router's registration in the same turn (`atomic`), so no
/// project exists whose router does not, and no router registration exists
/// without the project that explains it. Called outside `atomic` it is still
/// one statement, but the standing check and the insert are then not one step.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.create_project(store, project) })
/// ```
@internal
pub fn create_project(
  catalogue: Catalogue,
  project: Project,
) -> Result(Nil, Error) {
  use Nil <- result.try(validate_project(project))
  use standing <- result.try(project_standing(catalogue, project.router_session))

  // A router is a session with no other part in project mode.
  case standing {
    NotProject ->
      insert_or_conflict(
        catalogue,
        sql.insert_project(
          project.id,
          project.workspace,
          project.router_session,
          project.ledger_path,
          project_state_text(project.state),
          project.created_ms,
        ),
      )
    RouterOf(..) | WorkerOf(..) | MemberOf(..) -> Error(Conflict)
  }
}

/// Reads the project bound to a workspace, or `None` for a workspace no project
/// holds. A stored row that breaks its grammar is `Invalid` and is never read
/// as "no project".
///
/// ## Examples
///
/// ```gleam
/// // catalogue.project_of_workspace(store, "/work/repo") == Ok(None)
/// ```
pub fn project_of_workspace(
  catalogue: Catalogue,
  workspace: String,
) -> Result(Option(Project), Error) {
  use rows <- result.try(query(catalogue, sql.project_by_workspace(workspace)))

  // A workspace has at most one project, so more than one row is damage.
  case rows {
    [] -> Ok(None)
    [row] ->
      decode_project(
        row.project_id,
        row.workspace,
        row.router_session,
        row.ledger_path,
        row.state,
        row.created_ms,
      )
      |> result.map(Some)
    [_, _, ..] -> Error(Invalid("duplicate project metadata"))
  }
}

/// Reads a project by identity, or `None` when there is none. A stored row that
/// breaks its grammar is `Invalid`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.project(store, "proj-1") == Ok(None)
/// ```
pub fn project(
  catalogue: Catalogue,
  id: String,
) -> Result(Option(Project), Error) {
  use rows <- result.try(query(catalogue, sql.project_by_id(id)))

  // The id is the primary key, so more than one row is damage.
  case rows {
    [] -> Ok(None)
    [row] ->
      decode_project(
        row.project_id,
        row.workspace,
        row.router_session,
        row.ledger_path,
        row.state,
        row.created_ms,
      )
      |> result.map(Some)
    [_, _, ..] -> Error(Invalid("duplicate project metadata"))
  }
}

/// Every project in identity order, archived ones included, for the boot sweep
/// that reopens the active ones. One damaged row makes the whole read
/// `Invalid`; it is reported and never skipped.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.projects(store) == Ok([])
/// ```
pub fn projects(catalogue: Catalogue) -> Result(List(Project), Error) {
  use rows <- result.try(query(catalogue, sql.all_projects()))
  list.try_map(rows, fn(row) {
    decode_project(
      row.project_id,
      row.workspace,
      row.router_session,
      row.ledger_path,
      row.state,
      row.created_ms,
    )
  })
}

/// Marks a project archived, in one immediate transaction. Archiving an
/// archived project changes nothing, and `restore_project` undoes it. An
/// unknown project is `Missing`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.archive_project(store, "proj-1")
/// ```
pub fn archive_project(catalogue: Catalogue, id: String) -> Result(Nil, Error) {
  set_project_state(catalogue, id, ProjectArchived)
}

/// Marks an archived project active again, in one immediate transaction. The
/// workspace stayed the project's while it was archived, because the row holds
/// it, so nothing can have taken its place. An active project is left as it is,
/// and an unknown one is `Missing`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.restore_project(store, "proj-1")
/// ```
pub fn restore_project(catalogue: Catalogue, id: String) -> Result(Nil, Error) {
  set_project_state(catalogue, id, ProjectActive)
}

/// Moves a project to a state it may already be in.
fn set_project_state(
  catalogue: Catalogue,
  id: String,
  state: ProjectState,
) -> Result(Nil, Error) {
  transaction(catalogue.connection, fn() {
    use found <- result.try(project(catalogue, id))

    // A project already in the state has nothing to change.
    case found {
      None -> Error(Missing)
      Some(found) if found.state == state -> Ok(Nil)
      Some(_) ->
        statement(
          catalogue,
          sql.set_project_state(project_state_text(state), id),
        )
    }
  })
}

/// Reads what the owner says about a project. A project nobody described, and
/// one made before catalogue version 26, reads as the last component of its
/// workspace path with nothing else said, at revision 0. A stored row outside
/// its bounds is `Invalid`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.project_details(store, project)
/// //   == Ok(catalogue.ProjectDetails("repo", "", "", "", 0))
/// ```
pub fn project_details(
  catalogue: Catalogue,
  project: Project,
) -> Result(ProjectDetails, Error) {
  use rows <- result.try(query(catalogue, sql.project_details(project.id)))

  // The table holds at most one row for a project, and none until its first
  // words.
  case rows {
    [] ->
      Ok(ProjectDetails(
        name: unnamed(project.workspace),
        description: "",
        instructions: "",
        routing_note: "",
        revision: 0,
      ))
    [row] -> {
      let details =
        ProjectDetails(
          name: row.name,
          description: row.description,
          instructions: row.instructions,
          routing_note: row.routing_note,
          revision: row.revision,
        )
      validate_details(details) |> result.replace(details)
    }
    [_, _, ..] -> Error(Invalid("duplicate project details"))
  }
}

/// The name a project reads as until a person gives it one. The root directory
/// has no last component, so its path stands in, and a component longer than a
/// name may be is the path's problem and never the reader's.
fn unnamed(workspace: String) -> String {
  let last =
    string.split(workspace, "/")
    |> list.filter(fn(part) { part != "" })
    |> list.last
    |> result.unwrap(workspace)

  // The stand-in obeys the bounds of a name that a person gives.
  case printable_text(last, project_name_limit) {
    True -> last
    False -> "project"
  }
}

/// Writes a project's details over the ones at `details.revision`, in the
/// caller's transaction, and answers them at the next revision.
///
/// `details.revision` is the revision the writer read. Any other revision in
/// force is `Conflict` and writes nothing, so two writers cannot each overwrite
/// words the other has not seen. A field outside its bounds is `Invalid`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() {
/// //   catalogue.set_project_details(store, project, details)
/// // })
/// ```
pub fn set_project_details(
  catalogue: Catalogue,
  project: Project,
  details: ProjectDetails,
) -> Result(ProjectDetails, Error) {
  use Nil <- result.try(validate_details(details))
  use held <- result.try(project_details(catalogue, project))

  // The revision is compared inside the transaction that writes, so nothing
  // can change it between the two.
  case held.revision == details.revision {
    False -> Error(Conflict)
    True -> {
      let next = ProjectDetails(..details, revision: details.revision + 1)
      statement(
        catalogue,
        sql.set_project_details(
          project.id,
          next.name,
          next.description,
          next.instructions,
          next.routing_note,
          next.revision,
        ),
      )
      |> result.replace(next)
    }
  }
}

/// Checks a project's details against the bounds the table's CHECKs also hold.
/// The name is one printable line. The others are the owner's prose, which keeps
/// its line breaks and tabs and may hold no other control character. The
/// daemon's reply frame depends on that: a line break costs two bytes in JSON
/// and any other control character six.
fn validate_details(details: ProjectDetails) -> Result(Nil, Error) {
  case
    printable_text(details.name, project_name_limit)
    && string.trim(details.name) != ""
    && prose(details.description, project_description_limit)
    && prose(details.instructions, project_instructions_limit)
    && prose(details.routing_note, project_routing_note_limit)
    && details.revision >= 0
  {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid project details"))
  }
}

/// Whether text of any number of lines fits in `limit` bytes and holds no
/// control character but a tab, a line feed and a carriage return.
fn prose(text: String, limit: Int) -> Bool {
  string.byte_size(text) <= limit
  && list.all(string.to_utf_codepoints(text), fn(codepoint) {
    case string.utf_codepoint_to_int(codepoint) {
      9 | 10 | 13 -> True
      code -> !control(code)
    }
  })
}

/// Puts an ordinary session in a project, in the caller's transaction. A
/// session that is a member of another project moves, and one already in this
/// project keeps the time it was added.
///
/// A router or a worker is `Conflict`, because its place is the project's to
/// decide. The project must be active and both must exist, or the answer is
/// `Missing`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() {
/// //   catalogue.add_project_member(store, "p-1", session_id, now_ms)
/// // })
/// ```
pub fn add_project_member(
  catalogue: Catalogue,
  project_id: String,
  session_id: String,
  added_ms: Int,
) -> Result(Nil, Error) {
  use found <- result.try(project(catalogue, project_id))

  // An archived project takes no members, so it reads as one that is not there.
  use Nil <- result.try(case found {
    Some(Project(state: ProjectActive, ..)) -> Ok(Nil)
    Some(Project(state: ProjectArchived, ..)) | None -> Error(Missing)
  })

  use _registered <- result.try(get(catalogue, session_id))
  use standing <- result.try(project_standing(catalogue, session_id))
  let insert = fn() {
    statement(
      catalogue,
      sql.insert_project_member(session_id, project_id, added_ms),
    )
  }

  // A move is the removal and the insertion in the one transaction, so no
  // reader sees the session in neither project or in both.
  case standing {
    NotProject -> insert()
    MemberOf(project:) if project == project_id -> Ok(Nil)
    MemberOf(..) -> {
      use Nil <- result.try(statement(
        catalogue,
        sql.delete_project_member(session_id),
      ))
      insert()
    }
    RouterOf(..) | WorkerOf(..) -> Error(Conflict)
  }
}

/// Takes a session out of a project, in the caller's transaction. A session
/// that is not a member of this project is `Missing`. An archived project gives
/// its members up like any other.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() {
/// //   catalogue.remove_project_member(store, "p-1", session_id)
/// // })
/// ```
pub fn remove_project_member(
  catalogue: Catalogue,
  project_id: String,
  session_id: String,
) -> Result(Nil, Error) {
  use standing <- result.try(project_standing(catalogue, session_id))

  // Only membership of the named project is this call's to end.
  case standing {
    MemberOf(project:) if project == project_id ->
      statement(catalogue, sql.delete_project_member(session_id))
    MemberOf(..) | NotProject | RouterOf(..) | WorkerOf(..) -> Error(Missing)
  }
}

/// The member sessions of a project, newest first.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.project_members(store, "p-1") == Ok([])
/// ```
pub fn project_members(
  catalogue: Catalogue,
  project_id: String,
) -> Result(List(ProjectMember), Error) {
  query(catalogue, sql.project_members(project_id))
  |> result.map(
    list.map(_, fn(row) {
      ProjectMember(session_id: row.session_id, added_ms: row.added_ms)
    }),
  )
}

/// Binds a worker session to a ticket's assignment in the caller's
/// transaction.
///
/// The project and the session must both exist. A session that already has a
/// standing (a router, or a worker bound before) is `Conflict`, and so is an
/// assignment the project has already bound, which is the catalogue's side of
/// the idempotent creation the request key gives. A malformed field is
/// `Invalid`. Like `create_project` it takes no transaction of its own: the
/// caller reserves the worker's registration in the same turn.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.bind_worker(store, worker) })
/// ```
@internal
pub fn bind_worker(
  catalogue: Catalogue,
  worker: ProjectWorker,
) -> Result(Nil, Error) {
  use Nil <- result.try(validate_worker(worker))
  use standing <- result.try(project_standing(catalogue, worker.session_id))

  // A session takes one part in project mode, once.
  case standing {
    NotProject ->
      insert_or_conflict(
        catalogue,
        sql.insert_project_worker(
          worker.session_id,
          worker.project,
          worker.ticket,
          worker.seq,
        ),
      )
    RouterOf(..) | WorkerOf(..) | MemberOf(..) -> Error(Conflict)
  }
}

/// The sessions of every worker a project ever had, ended ones among them.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.project_worker_sessions(store, "p-1") == Ok([])
/// ```
pub fn project_worker_sessions(
  catalogue: Catalogue,
  project_id: String,
) -> Result(List(String), Error) {
  query(catalogue, sql.project_worker_sessions(project_id))
  |> result.map(list.map(_, fn(row) { row.session_id }))
}

/// What a session is to project mode, in one statement and so from one state of
/// the catalogue.
///
/// A session that is both a router and a worker, or a worker twice, cannot be
/// written (`create_project` and `bind_worker` refuse it, and the primary key
/// holds the rest). A catalogue that nonetheless says so is damaged, and the
/// answer is `Invalid`: reading it as `NotProject` would let a damaged file
/// move or sweep a session that project mode keeps in place.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.project_standing(store, session_id) == Ok(catalogue.NotProject)
/// ```
pub fn project_standing(
  catalogue: Catalogue,
  session_id: String,
) -> Result(ProjectStanding, Error) {
  use rows <- result.try(query(
    catalogue,
    sql.project_standing_of_session(session_id),
  ))

  // Each table holds at most one row for a session, so one row is the answer.
  case rows {
    [] -> Ok(NotProject)
    [row] ->
      decode_standing(
        row.role,
        row.project_id,
        row.ticket_id,
        row.assignment_seq,
      )
    [_, _, ..] -> Error(Invalid("duplicate project standing"))
  }
}

// A role word this build does not know is a damaged read and never a session
// with no standing, for the reason `project_standing` gives.
/// Decodes one standing row, refusing a role or field outside its grammar.
fn decode_standing(
  role: String,
  project: String,
  ticket: String,
  seq: Int,
) -> Result(ProjectStanding, Error) {
  let named = printable_text(project, project_id_limit)
  let assigned = printable_text(ticket, project_ticket_limit) && seq >= 0

  // The router row carries no ticket, so only the worker row checks one.
  case role, named, assigned {
    "router", True, _ -> Ok(RouterOf(project:))
    "worker", True, True -> Ok(WorkerOf(project:, ticket:, seq:))
    "member", True, _ -> Ok(MemberOf(project:))
    _, _, _ -> Error(Invalid("invalid project standing metadata"))
  }
}

/// Decodes a stored project row, refusing a state word or field outside its
/// grammar.
fn decode_project(
  id: String,
  workspace: String,
  router_session: String,
  ledger_path: String,
  state: String,
  created_ms: Int,
) -> Result(Project, Error) {
  // The state word is the table's two-valued CHECK, read back as a type.
  use state <- result.try(case state {
    "active" -> Ok(ProjectActive)
    "archived" -> Ok(ProjectArchived)
    _ -> Error(Invalid("unknown project state"))
  })

  // The fields of a stored row are judged as a caller's would be.
  let project =
    Project(id:, workspace:, router_session:, ledger_path:, state:, created_ms:)
  validate_project(project)
  |> result.replace_error(Invalid("invalid project metadata"))
  |> result.replace(project)
}

/// The word the table stores for a project state.
fn project_state_text(state: ProjectState) -> String {
  case state {
    ProjectActive -> "active"
    ProjectArchived -> "archived"
  }
}

/// Checks a project's fields against the grammar the table's CHECKs also hold.
fn validate_project(project: Project) -> Result(Nil, Error) {
  case
    printable_text(project.id, project_id_limit)
    && printable_text(project.workspace, project_path_limit)
    && printable_text(project.ledger_path, project_path_limit)
    && result.is_ok(ids.parse_session_id(project.router_session))
    && project.created_ms >= 0
  {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid project metadata"))
  }
}

/// Checks a worker binding's fields against the grammar the table's CHECKs also
/// hold.
fn validate_worker(worker: ProjectWorker) -> Result(Nil, Error) {
  case
    result.is_ok(ids.parse_session_id(worker.session_id))
    && printable_text(worker.project, project_id_limit)
    && printable_text(worker.ticket, project_ticket_limit)
    && worker.seq >= 0
  {
    True -> Ok(Nil)
    False -> Error(Invalid("invalid project worker metadata"))
  }
}

/// Whether the text is one to `limit` bytes with no control code point.
fn printable_text(text: String, limit: Int) -> Bool {
  let size = string.byte_size(text)
  size >= 1
  && size <= limit
  && list.all(string.to_utf_codepoints(text), fn(codepoint) {
    !control(string.utf_codepoint_to_int(codepoint))
  })
}

// A unique, primary-key or foreign-key refusal is the caller asking for a row
// the catalogue already holds or naming a row it lacks, which is `Conflict`
// whichever key said so. Any other failure stays a database error.
/// Runs an insert, answering a constraint refusal as `Conflict`.
fn insert_or_conflict(
  catalogue: Catalogue,
  generated: #(String, List(dev.Param)),
) -> Result(Nil, Error) {
  let #(text, params) = generated
  use arguments <- result.try(list.try_map(params, parameter))

  // Separate a refused row from a failed statement.
  case
    sqlight.query(
      text,
      on: catalogue.connection,
      with: arguments,
      expecting: decode.success(Nil),
    )
  {
    Ok(_) -> Ok(Nil)
    Error(sqlight.SqlightError(code:, ..) as refusal) ->
      case constraint_refusal(code) {
        True -> Error(Conflict)
        False -> Error(sql_error(refusal))
      }
  }
}

// SQLite reports the kind of constraint in the bits above the low byte, and the
// low byte is the family the refusal belongs to (19, SQLITE_CONSTRAINT).
/// Whether a SQLite result code is any constraint refusal.
fn constraint_refusal(code: sqlight.ErrorCode) -> Bool {
  int.bitwise_and(sqlight.error_code_to_int(code), 255) == 19
}

/// Groups internal catalogue changes in one immediate transaction.
///
/// The seam exists because several metadata changes are only meaningful whole:
/// a registration with its domain mapping, an invitation with its credential
/// and first membership. Inside a body, use the in-transaction pieces —
/// `reserve_in_transaction`, `query` and `statement` — never another
/// transactional function from this module.
///
/// Callers must not nest this inside another catalogue transaction, `coherent`
/// included. SQLite has no nested transactions: the inner `BEGIN` fails, and the
/// `ROLLBACK` the inner call then issues aborts the *outer* transaction, so
/// writes the caller believes are staged are discarded and the failure is
/// reported as an unrelated database error. Every call site is checked by hand
/// today; making the nesting unrepresentable means passing the body an opaque
/// in-transaction token, which changes this function's shape and every caller's.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { rotate_credential_rows(store) })
/// ```
@internal
pub fn atomic(
  catalogue: Catalogue,
  run: fn() -> Result(a, Error),
) -> Result(a, Error) {
  transaction(catalogue.connection, run)
}

/// Groups internal catalogue reads in one deferred transaction.
///
/// This is `atomic`'s read-intent sibling: a compound read answers from one
/// coherent snapshot without reserving the writer. It carries the same
/// no-nesting rule, and for the same reason. Reads that already wrap themselves
/// — `page`, `member_page`, `workspace_default` — must not be called inside it.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.coherent(store, fn() { principal_and_membership(store) })
/// ```
@internal
pub fn coherent(
  catalogue: Catalogue,
  run: fn() -> Result(a, Error),
) -> Result(a, Error) {
  snapshot(catalogue.connection, run)
}

/// Reads the per-session Agency limits persisted for `id`, returning default
/// empty overrides when no custom row was stored.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.agency_limits(catalogue, id) == Ok(agency_limits.defaults())
/// ```
pub fn agency_limits(
  catalogue: Catalogue,
  id: String,
) -> Result(AgencyLimits, Error) {
  use rows <- result.try(query(catalogue, sql.session_agency_limits(id)))

  // A session with no agency row inherits every daemon/Agency default.
  case rows {
    [] -> Ok(agency_limits.defaults())
    [row] -> decode_agency_row(row)
    [_, _, ..] -> Error(Invalid("duplicate session agency limits"))
  }
}

/// Reads the commit-ish a session's own Git worktree branches from, or `None`
/// for a session that works in its folder (protocol-change/133).
///
/// ## Examples
///
/// ```gleam
/// // catalogue.worktree_base(catalogue, id) == Ok(None)
/// ```
pub fn worktree_base(
  catalogue: Catalogue,
  id: String,
) -> Result(Option(String), Error) {
  use rows <- result.try(query(catalogue, sql.session_worktree_base(id)))

  // A session with no row works in its folder.
  case rows {
    [] -> Ok(None)
    [row] -> Ok(Some(row.base))
    [_, _, ..] -> Error(Invalid("duplicate session worktree base"))
  }
}

/// Reads the worktree bases of `ids`, pairing each identity that works in its
/// own worktree with its base and omitting the rest, in the order of `ids`. The
/// caller bounds `ids` to one listing page and has already dropped the sessions
/// its credential does not hold.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.worktree_bases(catalogue, ["a", "b"]) == Ok([#("a", "HEAD")])
/// ```
pub fn worktree_bases(
  catalogue: Catalogue,
  ids: List(String),
) -> Result(List(#(String, String)), Error) {
  list.try_fold(ids, [], fn(found, id) {
    use base <- result.try(worktree_base(catalogue, id))

    // A session in its folder has no row and is left out.
    case base {
      Some(text) -> Ok([#(id, text), ..found])
      None -> Ok(found)
    }
  })
  |> result.map(list.reverse)
}

/// Records, inside an existing catalogue transaction, that a session works in
/// its own worktree started from `base`. `None` stores nothing, so a session in
/// its folder has no row.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.set_worktree_base_in_transaction(catalogue, id, Some("HEAD"))
/// ```
@internal
pub fn set_worktree_base_in_transaction(
  catalogue: Catalogue,
  id: String,
  base: Option(String),
) -> Result(Nil, Error) {
  case base {
    None -> Ok(Nil)
    Some(text) ->
      case is_worktree_base(text) {
        True -> statement(catalogue, sql.set_session_worktree_base(id, text))
        False -> Error(Invalid("not a usable worktree base"))
      }
  }
}

/// Persists per-session Agency limits inside an existing catalogue transaction.
///
/// Empty overrides remove any existing row so default sessions store nothing.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.set_agency_limits_in_transaction(catalogue, id, agency_limits.defaults())
/// ```
@internal
pub fn set_agency_limits_in_transaction(
  catalogue: Catalogue,
  id: String,
  limits: AgencyLimits,
) -> Result(Nil, Error) {
  // Validates limits before persisting to match SQLite CHECK constraints.
  use valid <- result.try(
    agency_limits.validate(limits) |> result.map_error(Invalid),
  )

  // Avoid storing a row when every override inherits the default.
  case agency_limits.is_empty(valid) {
    True -> statement(catalogue, sql.delete_session_agency_limits(id))
    False -> {
      let #(depth_mode, depth_cap) = encode_depth_cap(valid.depth_cap)
      statement(
        catalogue,
        sql.set_session_agency_limits(
          session_id: id,
          fan_out: valid.fan_out,
          session_strands: valid.session_strands,
          depth_mode:,
          depth_cap:,
        ),
      )
    }
  }
}

/// Decodes one `catalogue_session_agency` row into typed `AgencyLimits`.
fn decode_agency_row(
  row: sql.SessionAgencyLimits,
) -> Result(AgencyLimits, Error) {
  // Map stored depth_mode and nullable integer cap onto DepthCap.
  use depth_cap <- result.try(case row.depth_mode, row.depth_cap {
    "inherit", None -> Ok(None)
    "unlimited", None -> Ok(Some(UnlimitedDepth))
    "bounded", Some(depth) -> Ok(Some(BoundedDepth(depth)))
    _, _ -> Error(Invalid("corrupt session agency depth_cap"))
  })

  agency_limits.validate(AgencyLimits(
    fan_out: row.fan_out,
    session_strands: row.session_strands,
    depth_cap:,
  ))
  |> result.map_error(Invalid)
}

/// Encodes an optional `DepthCap` into `(depth_mode, depth_cap)` SQL columns.
fn encode_depth_cap(
  cap: Option(agency_limits.DepthCap),
) -> #(String, Option(Int)) {
  // Map DepthCap variants into the table's two-column check constraint.
  case cap {
    None -> #("inherit", None)
    Some(UnlimitedDepth) -> #("unlimited", None)
    Some(BoundedDepth(depth)) -> #("bounded", Some(depth))
  }
}

/// One session's attention figures as the catalogue stores them
/// (protocol-change/122).
///
/// The summary is a cache of the session's own records, written when a record
/// commits so that a count survives a daemon restart and covers a session
/// that is saved. The records stay the truth; opening a session rewrites its
/// row from them.
pub type AttentionSummary {
  AttentionSummary(
    /// Escalation records whose status is pending.
    pending_approvals: Int,
    /// Open asks routed to the owner.
    open_asks: Int,
    /// Open finds.
    open_finds: Int,
    /// Unix milliseconds of the oldest open ask or find, or `None` when there
    /// is none. Approvals carry no raise time and never lower it.
    oldest_open_at: Option(Int),
    /// Unix milliseconds on the daemon's clock when the row was written.
    updated_at: Int,
  )
}

/// Writes `summary` as the attention row for `id`, replacing any earlier one.
///
/// The write is an upsert on the session id, so repeating it is idempotent
/// and the last write wins. A negative count is refused by the table's CHECK
/// constraints and surfaces as `Database`. An identity with no registration
/// is refused by the foreign key.
///
/// A session that has moved to another orchestrator takes no write: the call
/// answers `Ok(Nil)` and stores nothing, because the row describes records
/// this catalogue's daemon no longer serves, and the registry may have queued
/// this write before the move finished. A session that is moving still takes
/// writes, since an abort returns it. The custody is read in the same
/// immediate transaction as the write, so a move cannot finish in between.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.record_attention(catalogue, id, summary) == Ok(Nil)
/// ```
pub fn record_attention(
  catalogue: Catalogue,
  id: String,
  summary: AttentionSummary,
) -> Result(Nil, Error) {
  transaction(catalogue.connection, fn() {
    use current <- result.try(stored_custody(catalogue, id))

    // Only a session this catalogue gave away is refused. An identity with no
    // registration reads as resident here and meets the foreign key below.
    case current {
      Moved(..) -> Ok(Nil)
      Resident | Moving(..) | Imported(..) ->
        statement(
          catalogue,
          sql.set_session_attention(
            session_id: id,
            pending_approvals: summary.pending_approvals,
            open_asks: summary.open_asks,
            open_finds: summary.open_finds,
            oldest_open_at: summary.oldest_open_at,
            updated_at: summary.updated_at,
          ),
        )
    }
  })
}

/// Reads the attention row for `id`, or `None` when the session's summary has
/// never been made. A row of zeros is `Some`: it says the records were read
/// and nothing was open, which absence does not. A session that has moved to
/// another orchestrator has no summary here, whatever an older catalogue left
/// in its row. A move row that breaks its grammar fails the read, as it does
/// for `custody`.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.attention(catalogue, id) == Ok(None)
/// ```
pub fn attention(
  catalogue: Catalogue,
  id: String,
) -> Result(Option(AttentionSummary), Error) {
  use found <- result.try(stored_attention(catalogue, id))

  // `finish_move` removes the row and `record_attention` refuses a moved
  // session, so a row for one can only be left from before they did. It
  // describes records this catalogue's daemon no longer serves, so it reads as
  // absent. A damaged move row fails the read, as it does for `custody`.
  case found {
    None -> Ok(None)
    Some(#(summary, custody_read)) -> {
      use current <- result.map(custody_read)

      // Only a session this catalogue still serves shows its counts.
      case current {
        Moved(..) -> None
        Resident | Moving(..) | Imported(..) -> Some(summary)
      }
    }
  }
}

/// Reads the attention row for `id` and, only when there is one, the custody of
/// the session, and returns the custody read apart from the row read.
///
/// The two reads fail differently. A row that cannot be read (a database error,
/// counts the decoder refuses, a duplicate) fails the call. A custody read that
/// fails is handed back inside the answer, so `attention` can fail on it and
/// `attention_for` can tell a damaged move row from every other failure by
/// where the error came from and not by what it says. Both cost the one
/// statement for the row and, when it exists, the one for the move row.
fn stored_attention(
  catalogue: Catalogue,
  id: String,
) -> Result(Option(#(AttentionSummary, Result(Custody, Error))), Error) {
  use rows <- result.try(query(catalogue, sql.session_attention(id)))

  // No row is a summary never made. One row is the answer, and a second would
  // mean the primary key failed.
  case rows {
    [] -> Ok(None)
    [row] ->
      Ok(
        Some(#(
          AttentionSummary(
            pending_approvals: row.pending_approvals,
            open_asks: row.open_asks,
            open_finds: row.open_finds,
            oldest_open_at: row.oldest_open_at,
            updated_at: row.updated_at,
          ),
          stored_custody(catalogue, id),
        )),
      )
    [_, _, ..] -> Error(Invalid("duplicate session attention"))
  }
}

/// Reads the attention rows for `ids`, pairing each identity that has one with
/// its summary and omitting the rest, in the order of `ids`.
///
/// The caller bounds `ids`: Home passes one listing page, at most 100
/// identities. A member's caller filters `ids` to the sessions the member
/// holds before this runs, so the read never widens what it may learn.
///
/// A session that has moved away is left out, as `attention` reads it as
/// having no row. So is a session whose move row breaks its grammar, because it
/// might have moved, and the rest of the page is still answered, as Home's
/// custody list does. `attention` for that session still fails. Any other
/// failure, a database error or counts that do not decode, fails the whole call.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.attention_for(catalogue, ["a", "b"]) == Ok([#("a", summary)])
/// ```
pub fn attention_for(
  catalogue: Catalogue,
  ids: List(String),
) -> Result(List(#(String, AttentionSummary)), Error) {
  list.try_fold(ids, [], fn(found, id) {
    use row <- result.try(stored_attention(catalogue, id))

    // A session with a row is kept, and one without is left out rather than
    // given zeros, so absence stays distinct from "nothing was open".
    case row {
      None -> Ok(found)
      Some(#(summary, custody_read)) ->
        case custody_read {
          Ok(Resident) | Ok(Moving(..)) | Ok(Imported(..)) ->
            Ok([#(id, summary), ..found])
          Ok(Moved(..)) -> Ok(found)

          // A move row that breaks its grammar leaves its session out and
          // nothing more, as `custodies` does for Home's list: the session
          // might have moved, so its counts are not shown, and the others on
          // the page are. Only this custody read is excused. A failed row
          // read above, and any other failure of this one, still fails.
          Error(Invalid(_)) -> Ok(found)
          Error(error) -> Error(error)
        }
    }
  })
  |> result.map(list.reverse)
}

/// Removes what a catalogue caches about a session it serves, other than its
/// registration: the insights rows and the attention row. A move finishing and
/// an import both start the session's served state from nothing.
fn delete_served_rows_in_transaction(
  catalogue: Catalogue,
  id: String,
) -> Result(Nil, Error) {
  use Nil <- result.try(delete_insights_in_transaction(catalogue, id))
  statement(catalogue, sql.delete_session_attention(id))
}

/// Removes a session's insights rows: every reader's line marks, every
/// reader's caught-up mark, and the saved copy, in that order.
///
/// The three tables name the registration, so the order is the
/// dependants-first one the rest of `delete` follows. Deleting rows that are
/// absent is not an error, which is what lets `import_in_transaction` call it
/// for a session that has none. It must run inside the caller's immediate
/// transaction.
///
/// ## Examples
///
/// ```gleam
/// // catalogue.atomic(store, fn() { catalogue.delete_insights_in_transaction(store, id) })
/// ```
@internal
pub fn delete_insights_in_transaction(
  catalogue: Catalogue,
  id: String,
) -> Result(Nil, Error) {
  use Nil <- result.try(statement(catalogue, sql.delete_insight_marks(id)))
  use Nil <- result.try(statement(catalogue, sql.delete_insight_caught_up(id)))
  statement(catalogue, sql.delete_insight_copy(id))
}

fn execute(connection: sqlight.Connection, sql: String) -> Result(Nil, Error) {
  sqlight.exec(sql, on: connection) |> result.map_error(sql_error)
}

fn sql_error(error: sqlight.Error) -> Error {
  Database(string.inspect(error))
}
