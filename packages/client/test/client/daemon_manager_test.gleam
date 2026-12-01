//// Admission tests use real durable metadata and controlled assembly barriers.
//// They prove reservation and custody ordering without claiming native resource
//// retirement or integration with the daemon listener.

import client/daemon/domain as domain_service
import client/daemon/lifetime
import client/daemon/manager
import client/daemon/server
import client/delegate_key
import client/internal/ffi_os
import client/internal/instance_owner as custody
import client/internal/shared_history
import client/remote_child
import client/remote_spawn
import core/agency_limits
import core/clock
import core/ids
import core/json
import gleam/dynamic/decode
import gleam/erlang/process.{type Monitor}
import gleam/int
import gleam/list
import gleam/option
import gleam/otp/system
import gleam/string
import simplifile
import storage/access
import storage/catalogue
import storage/domain
import storage/sql
import support/cell
import support/internal/ffi_memory
import support/remote_stubs
import tools/agent
import tui/daemon/protocol as terminal_protocol
import weft/poll

fn registration(seed: Int) -> catalogue.Registration {
  let generator = ids.generator(clock.fixed(at: 1_700_000_000_000), seed:)
  let #(id, _) = ids.mint_session(generator)
  let id = ids.session_id_to_string(id)
  catalogue.Registration(
    id:,
    path: "/unopened-daemon-manager-test/" <> id <> ".db",
    workspace: "/workspace/project",
    name: "session " <> int.to_string(seed),
    configuration: "",
    created_at: 1_700_000_000_000,
    request_key: "request-" <> int.to_string(seed),
    state: catalogue.Reserved,
    profile: option.None,
    model: option.None,
    executor: "",
    pool: "",
    subtitle: option.None,
  )
}

/// Resident assembly hosts must not retain runtimes from earlier admissions.
pub fn assembly_hosts_do_not_capture_other_resident_instances_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let built = process.new_subject()
  let domain_built = process.new_subject()
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) {
          process.send(domain_built, process.self())
          Ok(domain_service.inert())
        },
        build: fn(_, _, _, _, _directory) {
          process.send(built, process.self())
          Ok(list.repeat(42, 8192))
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "daemon-test",
      limit: 3,
    )
    as "registry starts without invoking assembly"

  let sizes =
    list.map([910, 911, 912], fn(seed) {
      let record = saved(store, seed)
      let assert Ok(manager.Opening(operation)) =
        manager.open(registry, record.id)
        as "each admission starts a distinct assembly host"
      let assert Ok(builder) = process.receive(built, 2000)
        as "assembly identifies the real persistent host"
      let assert Ok(domain_builder) = process.receive(domain_built, 2000)
        as "each distinct domain identifies its persistent host"
      await_status(registry, record.id, manager.Resident(operation))

      // Residency follows publication, so later admissions see the earlier
      // payloads in the registry. Each host needs only its own build inputs.
      let assert Ok(instance) = manager.resolve(registry, record.id)
        as "published instances remain resolvable"
      assert ffi_memory.flat_words(instance) >= 8192 * 2
        as "each resident really contributes the unrelated payload"
      #(
        ffi_memory.flat_words(system.get_state(builder)),
        ffi_memory.flat_words(system.get_state(domain_builder)),
      )
    })
  let assert [first, second, third] = sizes as "all three host pairs publish"
  assert second.0 <= first.0 + 256
    as "a second host does not retain the first resident payload"
  assert third.0 <= first.0 + 256
    as "host retention stays bounded as unrelated residents accumulate"
  assert second.1 <= first.1 + 256
    as "a later domain host does not retain earlier resident payloads"
  assert third.1 <= first.1 + 256
    as "domain host retention stays bounded as residents accumulate"
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn rename_requires_owner_epoch_and_preserves_residency_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 889)
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(member) = access.credential_digest(string.repeat("b", 64))
    as "member digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  let assert Ok(_) = access.create_member(store, "member", "Member", member)
    as "member exists"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  assert manager.rename(registry, owner, "stale", record.id, "changed")
    == Error(manager.AdminStaleEpoch)
  assert manager.rename(registry, member, "daemon-test", record.id, "changed")
    == Error(manager.AdminForbidden)

  // The owner-only listings refuse a member in the registry's own dispatch,
  // whatever the server checked before calling.
  assert manager.principal_page(registry, member, after: "", now_ms: 0)
    == Error(manager.AdminForbidden)
  assert manager.membership_page(registry, member, "member", after: "")
    == Error(manager.AdminForbidden)
  let assert Ok(view) =
    manager.rename(registry, owner, "daemon-test", record.id, "changed")
    as "owner renames without opening"
  assert view.registration.name == "changed"
  assert view.status == manager.Saved
  let assert Ok(#(_, page)) = manager.page(registry, after: "") as "page loads"
  assert list.map(page, fn(view) { view.registration.name }) == ["changed"]
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "open still addresses same identity"
  await_status(registry, record.id, manager.Resident(operation))
  let assert Ok(opened) = manager.get(registry, record.id)
    as "resident metadata loads"
  assert opened.registration.name == "changed"
  let assert Ok(retried) =
    manager.create_scoped(
      registry,
      manager.Creation(
        record.request_key,
        record.workspace,
        record.name,
        record.configuration,
        option.None,
        option.None,
        "",
        "",
        agency_limits.empty,
        option.None,
      ),
      directory: "/unused-creation-retry",
      generator: ids.generator(clock.fixed(at: 1), seed: 1),
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "retry accepts the immutable original name after a display rename"
  assert retried.registration.name == "changed"
  assert retried.registration.id == record.id
  assert retried.status == manager.Resident(operation)
  assert catalogue.by_request_key(store, record.request_key) == Ok(record)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn archive_requires_owner_and_stopped_custody_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 890)
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(member) = access.credential_digest(string.repeat("b", 64))
    as "member digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  let assert Ok(_) = access.create_member(store, "member", "Member", member)
    as "member exists"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  assert manager.set_visibility(
      registry,
      owner,
      "stale",
      record.id,
      catalogue.Archived,
    )
    == Error(manager.AdminStaleEpoch)
  assert manager.set_visibility(
      registry,
      member,
      "daemon-test",
      record.id,
      catalogue.Archived,
    )
    == Error(manager.AdminForbidden)
  let assert Ok(archived) =
    manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      record.id,
      catalogue.Archived,
    )
    as "the owner archives saved metadata without opening a slot"
  assert archived.registration == record
  assert archived.status == manager.Saved
  let assert Ok(#(_, active)) = manager.page(registry, after: "")
    as "active page loads"
  assert active == []
  assert manager.archived_page(registry, member, after: "")
    == Error(manager.AdminForbidden)
  let assert Ok(#(_, hidden)) =
    manager.archived_page(registry, owner, after: "")
    as "the owner's archive page loads"
  assert list.map(hidden, fn(view) { view.registration.id }) == [record.id]
  assert manager.open(registry, record.id) == Error(manager.SessionArchived)
  assert manager.create_scoped(
      registry,
      manager.Creation(
        record.request_key,
        record.workspace,
        record.name,
        record.configuration,
        option.None,
        option.None,
        "",
        "",
        agency_limits.empty,
        option.None,
      ),
      directory: "/unused-creation-retry",
      generator: ids.generator(clock.fixed(1), 1),
      scope: domain.SessionOnly,
      configuration: "",
    )
    == Error(manager.SessionArchived)
  assert catalogue.by_request_key(store, record.request_key) == Ok(record)
  let assert Ok(restored) =
    manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      record.id,
      catalogue.Active,
    )
    as "restoring preserves saved state without opening"
  assert restored.status == manager.Saved
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "explicit opening after restoration still works"
  await_status(registry, record.id, manager.Resident(operation))
  assert manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      record.id,
      catalogue.Archived,
    )
    == Error(manager.AdminBusy)
  assert catalogue.visibility(store, record.id) == Ok(catalogue.Active)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

fn saved(store: catalogue.Catalogue, seed: Int) -> catalogue.Registration {
  let record = raw_saved(store, seed)
  let selected =
    domain.Domain(
      domain.key(domain.SessionOnly, record.workspace, record.id),
      domain.SessionOnly,
      record.workspace,
      "",
      "/fixture-domains/" <> record.id <> "/memory.db",
      "/fixture-domains/" <> record.id <> "/search.db",
    )
  assert domain.bind(store, record.id, selected) == Ok(selected)
  record
}

fn raw_saved(store: catalogue.Catalogue, seed: Int) -> catalogue.Registration {
  let record = registration(seed)
  assert catalogue.reserve(store, record) == Ok(record)
  let assert Ok(record) = catalogue.confirm(store, record.id)
    as "fixture represents initialized metadata without opening its path"
  record
}

fn start(
  store: catalogue.Catalogue,
  limit: Int,
  build: fn(catalogue.Registration, custody.Owner) -> Result(String, String),
) -> manager.Manager(String) {
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, owner, _directory) {
          build(record, owner)
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "daemon-test",
      limit:,
    )
    as "registry starts without invoking assembly"
  registry
}

fn down(watch: Monitor) -> process.Down {
  let assert Ok(down) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(2000)
    as "owned process retires within the test deadline"
  down
}

fn stop(registry: manager.Manager(instance)) -> Nil {
  let watch = process.monitor(manager.pid(registry))
  manager.shutdown(registry)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(watch)
    as "shutdown joins all successful custody scopes"
  Nil
}

fn await_status(
  registry: manager.Manager(instance),
  id: String,
  expected: manager.Status,
) -> Nil {
  let outcome =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.get(registry, id) {
        Ok(manager.View(status:, ..)) if status == expected -> poll.Done(Nil)
        Ok(_) -> poll.Retry
        Error(error) -> poll.Fail(string.inspect(error))
      }
    })
  assert outcome == poll.Answered(Nil)
}

pub fn domain_configuration_is_selected_at_creation_not_open_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 3, fn(record, _) { Ok(record.id) })
  let requests = [
    #(
      901,
      "/same-workspace",
      "/explicit.toml",
      "/default.toml",
      "/explicit.toml",
    ),
    #(
      902,
      "/same-workspace",
      "/later.toml",
      "/changed-default.toml",
      "/explicit.toml",
    ),
    #(903, "/empty-workspace", "", "", ""),
  ]
  let records =
    list.map(requests, fn(example) {
      let assert Ok(view) =
        manager.create_scoped(
          registry,
          manager.Creation(
            int.to_string(example.0),
            example.1,
            "Session",
            example.2,
            option.None,
            option.None,
            "",
            "",
            agency_limits.empty,
            option.None,
          ),
          directory: "/domain-selection/sessions",
          generator: ids.generator(clock.fixed(1), example.0),
          scope: domain.WorkspacePrivate,
          configuration: example.3,
        )
        as "creation selects domain metadata"
      let assert Ok(selected) =
        manager.session_domain(registry, view.registration.id)
        as "mapping exists before open completes"
      assert selected.configuration == example.4
      #(view.registration.id, selected)
    })
  stop(registry)
  let restored =
    start(store, 3, fn(_, _) { panic as "restore must stay metadata-only" })
  list.each(records, fn(record) {
    assert manager.session_domain(restored, record.0) == Ok(record.1)
  })
  stop(restored)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn private_domain_requires_explicit_stopped_isolation_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = raw_saved(store, 897)
  let private =
    domain.Domain(
      domain.key(domain.WorkspacePrivate, record.workspace, record.id),
      domain.WorkspacePrivate,
      record.workspace,
      "/owner/config.toml",
      "/owner/aggregate/memory.db",
      "/owner/aggregate/search.db",
    )
  assert domain.bind(store, record.id, private) == Ok(private)
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(member) = access.credential_digest(string.repeat("b", 64))
    as "member digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let invite =
    manager.Invite(
      "member",
      "Member",
      access.DigestEnrollment(member),
      record.id,
      access.Observer,
    )
  assert manager.administer(registry, owner, "daemon-test", invite)
    == Error(manager.IsolationRequired)
  let assert Ok(known) = access.credential_digest(string.repeat("c", 64))
    as "known member digest"
  let assert Ok(_) = access.create_member(store, "known", "Known", known)
    as "previously known principal"
  assert manager.administer(
      registry,
      owner,
      "daemon-test",
      manager.SetRole("known", record.id, access.Operator),
    )
    == Error(manager.IsolationRequired)
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "explicit admission"
  await_status(registry, record.id, manager.Resident(operation))
  assert manager.isolate(
      registry,
      owner,
      "daemon-test",
      record.id,
      "/new-state",
    )
    == Error(manager.AdminUnavailable)
  let assert Ok(_) = manager.stop_session(registry, record.id)
    as "ordered stop starts"
  await_status(registry, record.id, manager.Saved)
  let assert Ok(isolated) =
    manager.isolate(registry, owner, "daemon-test", record.id, "/new-state")
    as "stopped isolation succeeds"
  assert isolated.scope == domain.SessionOnly
  assert isolated.configuration == private.configuration
  assert isolated.memory_path != private.memory_path
  assert domain.get(store, private.id) == Ok(private)
  assert manager.isolate(
      registry,
      owner,
      "daemon-test",
      record.id,
      "/different-state",
    )
    == Ok(isolated)
  let assert Ok(_) = manager.administer(registry, owner, "daemon-test", invite)
    as "explicit isolation permits invitation"
  assert simplifile.is_file(isolated.memory_path) == Ok(False)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn owner_admin_rechecks_epoch_and_authority_before_mutation_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let session = raw_saved(store, 899)
  let assert Ok(_) =
    domain.bind(
      store,
      session.id,
      domain.Domain(
        domain.key(domain.SessionOnly, session.workspace, session.id),
        domain.SessionOnly,
        session.workspace,
        "",
        "/admin-domain/memory.db",
        "/admin-domain/search.db",
      ),
    )
    as "sharing fixture has explicit session-only metadata"
  let assert Ok(owner_digest) = access.credential_digest(string.repeat("a", 64))
    as "owner digest is valid"
  let assert Ok(member_digest) =
    access.credential_digest(string.repeat("b", 64))
    as "member digest is valid"
  let assert Ok(replacement) = access.credential_digest(string.repeat("c", 64))
    as "replacement digest is valid"
  let assert Ok(_) =
    access.bootstrap_owner(store, "owner", "Owner", owner_digest)
    as "owner exists"
  let registry =
    start(store, 2, fn(_, _) {
      panic as "administration never opens a conversation"
    })
  let invite =
    manager.Invite(
      "member",
      "Member",
      access.DigestEnrollment(member_digest),
      session.id,
      access.Observer,
    )
  assert manager.administer(registry, owner_digest, "previous", invite)
    == Error(manager.AdminStaleEpoch)
  assert manager.authenticate(registry, member_digest)
    == Error(manager.Catalogue(catalogue.Missing))
  let assert Ok(member) =
    manager.administer(registry, owner_digest, "daemon-test", invite)
    as "owner invitation commits in the current epoch"
  assert manager.administer(
      registry,
      member_digest,
      "daemon-test",
      manager.RotateMember(member.id, access.DigestEnrollment(replacement)),
    )
    == Error(manager.AdminForbidden)
  assert manager.administer(
      registry,
      owner_digest,
      "daemon-test",
      manager.RotateMember("owner", access.DigestEnrollment(replacement)),
    )
    == Error(manager.AdminMetadata(catalogue.Conflict))
  assert manager.administer(
      registry,
      owner_digest,
      "daemon-test",
      manager.SetRole(member.id, session.id, access.Operator),
    )
    == Ok(member)
  assert manager.session_authority(registry, member_digest, session.id)
    == Ok(#(member, access.Participant(access.Operator)))
  assert manager.administer(
      registry,
      owner_digest,
      "daemon-test",
      manager.RevokeMembership(member.id, session.id),
    )
    == Ok(member)
  assert manager.session_authority(registry, member_digest, session.id)
    == Error(manager.Catalogue(catalogue.Missing))
  assert manager.administer(
      registry,
      owner_digest,
      "daemon-test",
      manager.RevokeMember(member.id),
    )
    == Ok(member)
  assert manager.authenticate(registry, member_digest)
    == Error(manager.Catalogue(catalogue.Missing))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn credential_and_session_authority_reads_do_not_open_sessions_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let first = saved(store, 500)
  let second = saved(store, 501)
  let assert Ok(owner_digest) = access.credential_digest(string.repeat("a", 64))
    as "fixture uses a valid digest representation"
  let assert Ok(member_digest) =
    access.credential_digest(string.repeat("b", 64))
    as "member has a separate credential digest"
  let assert Ok(owner) =
    access.bootstrap_owner(store, "owner", "Owner", owner_digest)
    as "the durable owner is established before serving"
  let assert Ok(member) =
    access.create_member(store, "reader", "Reader", member_digest)
    as "the participant has no implicit session access"
  let assert Ok(Nil) = access.grant(store, member.id, first.id, access.Observer)
    as "membership grants only the selected session"
  let builds = process.new_subject()
  let registry =
    start(store, 2, fn(record, _) {
      process.send(builds, record.id)
      Ok(record.id)
    })

  assert manager.authenticate(registry, owner_digest) == Ok(owner)
  assert manager.session_authority(registry, owner_digest, second.id)
    == Ok(#(owner, access.Owner))
  assert manager.session_authority(registry, member_digest, first.id)
    == Ok(#(member, access.Participant(access.Observer)))
  assert manager.session_authority(registry, member_digest, second.id)
    == Error(manager.Catalogue(catalogue.Missing))
  assert manager.session_authority(registry, owner_digest, "missing")
    == Error(manager.Catalogue(catalogue.Missing))
  let assert Ok(#(_, member_page)) =
    manager.authorized_page(registry, member_digest, after: "")
    as "membership is applied before pagination"
  assert member_page == [manager.View(first, manager.Saved)]
  let assert Ok(#(_, owner_page)) =
    manager.authorized_page(registry, owner_digest, after: "")
    as "the owner can list every registration"
  assert list.length(owner_page) == 2

  // The role the home's rows say is the membership's: a member's answer names
  // the sessions it holds and its role in each, and the owner, who owns every
  // session, has none to name.
  assert manager.authorized_roles(registry, member_digest)
    == Ok([#(first.id, access.Observer)])
  assert manager.authorized_roles(registry, owner_digest) == Ok([])
  assert manager.authorized_roles(registry, string_digest("c"))
    == Error(manager.Catalogue(catalogue.Missing))
  assert manager.summary(registry)
    == Ok(manager.Summary(
      admission: manager.Accepting,
      capacity: 2,
      occupied: 0,
      opening: 0,
      resident: 0,
      stopping: 0,
      blocked: 0,
      domain_capacity: 2,
      domain_occupied: 0,
      domain_blocked: 0,
    ))
  assert process.receive(builds, 0) == Error(Nil)
  assert manager.resolve(registry, first.id) == Error(manager.Unavailable)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn restored_metadata_does_not_start_saved_sessions_test() {
  let assert Ok(Nil) = simplifile.create_directory_all("build/test_db")
    as "fixture directory exists"
  let path =
    "build/test_db/admission-"
    <> int.to_string(ffi_os.system_time_ms())
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
    <> ".db"
  let assert Ok(store) = catalogue.open(path) as "metadata database opens"
  let record = saved(store, 1)
  assert catalogue.close(store) == Ok(Nil)
  let assert Ok(restored) = catalogue.open(path) as "metadata survives restart"
  let builds = process.new_subject()
  let registry =
    start(restored, 1, fn(record, _) {
      process.send(builds, record.id)
      Ok(record.id)
    })

  assert manager.get(registry, record.id)
    == Ok(manager.View(record, manager.Saved))
  assert manager.page(registry, after: "")
    == Ok(#(3, [manager.View(record, manager.Saved)]))
  assert manager.resolve(registry, record.id) == Error(manager.Unavailable)
  assert simplifile.is_file(record.path) == Ok(False)
  assert process.receive(builds, 0) == Error(Nil)
  stop(registry)
  assert catalogue.close(restored) == Ok(Nil)
}

pub fn creation_retry_preserves_reservation_before_and_after_assembly_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let arrivals = process.new_subject()
  let registry =
    start(store, 1, fn(record, _) {
      let release = process.new_subject()
      process.send(arrivals, #(record, release))
      let assert Ok(Nil) = process.receive(release, 2000)
        as "test releases initialization within its deadline"
      Ok(record.id)
    })
  let request =
    manager.Creation(
      "create-once",
      "/workspace/project",
      "first",
      "",
      option.None,
      option.None,
      "",
      "",
      agency_limits.empty,
      option.None,
    )
  let generator = ids.generator(clock.fixed(at: 1_700_000_000_000), seed: 411)
  let assert Ok(manager.View(record, manager.Opening(operation))) =
    manager.create(
      registry,
      request,
      directory: "/private/sessions",
      generator:,
    )
    as "creation reserves metadata before running the builder"
  let assert Ok(#(built, release)) = process.receive(arrivals, 1000)
    as "builder receives the original reservation"
  assert built == record
  assert record.state == catalogue.Reserved
  let later = ids.generator(clock.fixed(at: 1_800_000_000_000), seed: 999)

  assert manager.create(
      registry,
      request,
      directory: "/private/sessions",
      generator: later,
    )
    == Ok(manager.View(record, manager.Opening(operation)))
  assert manager.create(
      registry,
      manager.Creation(..request, name: "different"),
      directory: "/private/sessions",
      generator: later,
    )
    == Error(manager.Catalogue(catalogue.Conflict))

  // The model, the executor and the pool are each part of the request, so a
  // retry that changes any of them is another request under the same key.
  list.each(
    [
      manager.Creation(..request, model: option.Some("fast")),
      manager.Creation(..request, executor: "box"),
      manager.Creation(..request, pool: "fleet"),
      manager.Creation(
        ..request,
        agency: agency_limits.AgencyLimits(
          option.Some(10),
          option.None,
          option.None,
        ),
      ),
    ],
    fn(changed) {
      assert manager.create(
          registry,
          changed,
          directory: "/private/sessions",
          generator: later,
        )
        == Error(manager.Catalogue(catalogue.Conflict))
    },
  )
  assert process.receive(arrivals, 0) == Error(Nil)
  process.send(release, Nil)
  await_status(registry, record.id, manager.Resident(operation))

  let saved = catalogue.Registration(..record, state: catalogue.Saved)
  assert manager.create(
      registry,
      request,
      directory: "/private/sessions",
      generator: later,
    )
    == Ok(manager.View(saved, manager.Resident(operation)))
  assert manager.set_default(registry, record.workspace, record.id)
    == Ok(manager.View(saved, manager.Resident(operation)))
  stop(registry)

  let builds = process.new_subject()
  let restarted =
    start(store, 1, fn(record, _) {
      process.send(builds, record.id)
      Ok(record.id)
    })
  assert manager.workspace_default(restarted, record.workspace)
    == Ok(manager.View(saved, manager.Saved))
  assert process.receive(builds, 0) == Error(Nil)
  stop(restarted)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn reserved_creation_requires_explicit_retry_after_capacity_refusal_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let occupied = saved(store, 412)
  let builds = process.new_subject()
  let registry =
    start(store, 1, fn(record, _) {
      process.send(builds, record.id)
      Ok(record.id)
    })
  let assert Ok(manager.Opening(operation)) =
    manager.open(registry, occupied.id)
    as "first session owns the only capacity slot"
  await_status(registry, occupied.id, manager.Resident(operation))
  let assert Ok(_) = process.receive(builds, 1000) as "first assembly ran"
  let request =
    manager.Creation(
      "capacity-retry",
      "/workspace/project",
      "second",
      "",
      option.None,
      option.None,
      "",
      "",
      agency_limits.empty,
      option.None,
    )
  let generator = ids.generator(clock.fixed(at: 1_700_000_000_000), seed: 413)
  assert manager.create(
      registry,
      request,
      directory: "/private/sessions",
      generator:,
    )
    == Error(manager.Capacity)
  let assert Ok(reserved) = catalogue.by_request_key(store, request.request_key)
    as "capacity refusal retains its durable creation identity"
  assert reserved.state == catalogue.Reserved
  let assert Ok(_) = manager.stop_session(registry, occupied.id)
    as "stop requests cleanup"
  await_status(registry, occupied.id, manager.Saved)
  assert manager.open(registry, reserved.id) == Error(manager.NotInitialized)
  assert process.receive(builds, 0) == Error(Nil)

  // Reaching `Saved` says the stopped session's record is durable. It does
  // not say the capacity slot that session held has been handed back: the
  // slot is released when its owner retires, which is a later event, and
  // an uncontended scheduler simply closed the gap before the next line
  // ran. So the retry waits on the slot rather than assuming it: a
  // capacity refusal is retried and the first answer that is not one is
  // the reservation this test is about.
  let outcome =
    poll.until(within: 30_000, every: 1, attempt: fn() {
      case
        manager.create(
          registry,
          request,
          directory: "/private/sessions",
          generator: ids.generator(
            clock.fixed(at: 1_800_000_000_000),
            seed: 414,
          ),
        )
      {
        Error(manager.Capacity) -> poll.Retry
        answer -> poll.Done(answer)
      }
    })

  let assert poll.Answered(Ok(manager.View(retried, manager.Opening(next)))) =
    outcome
    as "explicit create retry initializes the same reservation"
  assert retried == reserved
  await_status(registry, reserved.id, manager.Resident(next))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn blocked_builder_preserves_listing_and_other_session_admission_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let first = saved(store, 2)
  let second = saved(store, 3)
  let started = process.new_subject()
  let builds = process.new_subject()
  let registry =
    start(store, 2, fn(record, _) {
      process.send(builds, record.id)
      case record.id == first.id {
        True -> {
          let release = process.new_subject()
          process.send(started, release)
          process.receive_forever(release)
        }
        False -> Nil
      }
      Ok(record.id)
    })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "first open reserves one operation before assembly finishes"
  let assert Ok(release) = process.receive(started, 1000)
    as "first builder is held at the barrier"

  assert manager.open(registry, first.id) == Ok(manager.Opening(operation))
  let assert Ok(#(6, views)) = manager.page(registry, after: "")
    as "a blocked builder cannot block metadata reads"
  assert list.length(views) == 2
  let assert Ok(manager.Opening(second_operation)) =
    manager.open(registry, second.id)
    as "another session gets its independent builder"
  await_status(registry, second.id, manager.Resident(second_operation))
  assert manager.resolve(registry, second.id) == Ok(second.id)
  assert process.receive(builds, 1000) == Ok(first.id)
  assert process.receive(builds, 1000) == Ok(second.id)
  assert process.receive(builds, 0) == Error(Nil)

  process.send(release, Nil)
  await_status(registry, first.id, manager.Resident(operation))
  assert manager.open(registry, first.id) == Ok(manager.Resident(operation))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn stopping_retains_capacity_until_original_custody_retires_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let first = saved(store, 4)
  let second = saved(store, 5)
  let draining = process.new_subject()
  let built = process.new_subject()
  let registry =
    start(store, 1, fn(record, owner) {
      let assert Ok(Nil) =
        custody.publish(owner, custody.Storage, fn() {
          let release = process.new_subject()
          process.send(draining, release)
          process.receive_forever(release)
          Ok(Nil)
        })
        as "cleanup barrier is owned before result publication"
      process.send(built, custody.owner(owner))
      Ok(record.id)
    })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "first instance admitted"
  let assert Ok(owner) = process.receive(built, 1000) as "custody published"
  let watch = process.monitor(owner)
  await_status(registry, first.id, manager.Resident(operation))
  assert manager.stop_if_incarnation(registry, first.id, operation)
    == Ok(manager.Stopping(operation))
  let assert Ok(release) = process.receive(draining, 1000)
    as "cleanup is still pending"

  assert manager.open(registry, first.id) == Error(manager.Unavailable)
  assert manager.open(registry, second.id) == Error(manager.Capacity)
  assert manager.resolve(registry, first.id) == Error(manager.Unavailable)
  assert process.is_alive(owner)
  process.send(release, Nil)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(watch)
    as "original custody has now proved complete retirement"
  await_status(registry, first.id, manager.Saved)

  assert manager.operation(registry, first.id, operation)
    == Error(manager.StaleOperation)

  await_domains_retired(registry)
  let assert Ok(manager.Opening(reopened)) = manager.open(registry, first.id)
    as "same saved identity can reopen after confirmed retirement"
  assert reopened != operation
  await_status(registry, first.id, manager.Resident(reopened))
  assert manager.stop_if_incarnation(registry, first.id, operation)
    == Error(manager.StaleOperation)
  assert manager.resolve_incarnation(registry, first.id, reopened)
    == Ok(first.id)
  assert manager.resolve_incarnation(registry, first.id, operation)
    == Error(manager.StaleOperation)
  assert manager.resolve_incarnation(registry, first.id, reopened)
    == Ok(first.id)
  assert manager.operation(registry, first.id, operation)
    == Error(manager.StaleOperation)
  assert manager.operation(registry, first.id, reopened)
    == Ok(manager.View(first, manager.Resident(reopened)))
  assert manager.resolve(registry, first.id) == Ok(first.id)
  let _closing = manager.stop_session(registry, first.id)
  let assert Ok(release) = process.receive(draining, 1000)
    as "second incarnation has its own cleanup"
  process.send(release, Nil)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn failed_cleanup_retains_capacity_and_does_not_release_storage_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let first = saved(store, 6)
  let second = saved(store, 7)
  let assert Ok(admin) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", admin)
    as "owner exists"
  let released = process.new_subject()
  let registry =
    start(store, 1, fn(record, owner) {
      let assert Ok(Nil) =
        custody.publish(owner, custody.Runtime, fn() {
          Error("injected missing drain proof")
        })
        as "runtime boundary refuses to claim retirement"
      let assert Ok(Nil) =
        custody.publish(owner, custody.Storage, fn() {
          process.send(released, Nil)
          Ok(Nil)
        })
        as "storage release is behind the runtime barrier"
      Ok(record.id)
    })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "instance admitted"
  await_status(registry, first.id, manager.Resident(operation))
  let _closing = manager.stop_session(registry, first.id)
  let blocked =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.get(registry, first.id) {
        Ok(manager.View(status: manager.RecoveryBlocked(reason), ..)) ->
          poll.Done(reason)
        Ok(_) -> poll.Retry
        Error(error) -> poll.Fail(string.inspect(error))
      }
    })
  let assert poll.Answered(reason) = blocked as "failed drain becomes blocked"
  assert manager.operation(registry, first.id, operation)
    == Ok(manager.View(first, manager.RecoveryBlocked(reason)))
  assert manager.operation(registry, first.id, "different-operation")
    == Error(manager.StaleOperation)
  assert string.contains(reason, "injected missing drain proof")
  assert manager.open(registry, first.id) == Error(manager.Unavailable)
  assert manager.open(registry, second.id) == Error(manager.Capacity)
  assert manager.resolve(registry, first.id) == Error(manager.Unavailable)
  assert process.receive(released, 0) == Error(Nil)

  // The holder of a blocked slot is still alive, so archive and delete stay
  // refused: releasing the slot could let a second writer open the database.
  assert manager.set_visibility(
      registry,
      admin,
      "daemon-test",
      first.id,
      catalogue.Archived,
    )
    == Error(manager.AdminBusy)
  assert manager.delete_session(
      registry,
      admin,
      "daemon-test",
      first.id,
      "/unopened-daemon-manager-test",
    )
    == Error(manager.AdminBusy)

  // Shutdown must also preserve the blocked reservation. Its holder deliberately
  // survives until this test VM exits; there is no safe replacement verdict.
  manager.shutdown(registry)
  assert manager.get(registry, first.id)
    == Ok(manager.View(first, manager.RecoveryBlocked(reason)))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn stop_during_assembly_never_publishes_a_late_resident_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 11)
  let assembling = process.new_subject()
  let draining = process.new_subject()
  let registry =
    start(store, 1, fn(record, owner) {
      let assert Ok(Nil) =
        custody.publish(owner, custody.Storage, fn() {
          let release = process.new_subject()
          process.send(draining, release)
          process.receive_forever(release)
          Ok(Nil)
        })
        as "partial assembly retains its cleanup capability"
      let release = process.new_subject()
      process.send(assembling, release)
      process.receive_forever(release)
      Ok(record.id)
    })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "opening accepted"
  let assert Ok(release_build) = process.receive(assembling, 1000)
    as "assembly is parked before its successful result"
  assert manager.stop_session(registry, record.id)
    == Ok(manager.Stopping(operation))
  process.send(release_build, Nil)
  let assert Ok(release_drain) = process.receive(draining, 1000)
    as "builder completed and its cleanup remains pending"

  // The builder sent success before it handled cancellation. That queued result
  // cannot undo the registry's already accepted stop or expose a dying instance.
  await_status(registry, record.id, manager.Stopping(operation))
  assert manager.resolve(registry, record.id) == Error(manager.Unavailable)
  assert manager.open(registry, record.id) == Error(manager.Unavailable)
  process.send(release_drain, Nil)
  await_status(registry, record.id, manager.Saved)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn registry_death_requests_cleanup_without_losing_builder_custody_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 8)
  let built = process.new_subject()
  let closed = process.new_subject()
  let registry =
    start(store, 1, fn(record, owner) {
      let assert Ok(Nil) =
        custody.publish(owner, custody.Storage, fn() {
          process.send(closed, Nil)
          Ok(Nil)
        })
        as "independent cleanup holds partial resources"
      let release = process.new_subject()
      process.send(built, #(release, custody.owner(owner)))
      process.receive_forever(release)
      Ok(record.id)
    })
  process.unlink(manager.pid(registry))
  let assert Ok(manager.Opening(_)) = manager.open(registry, record.id)
    as "builder admitted"
  let assert Ok(#(release, owner)) = process.receive(built, 1000)
    as "assembly has published resources but has not returned"
  let watch = process.monitor(owner)
  let registry_watch = process.monitor(manager.pid(registry))
  process.kill(manager.pid(registry))
  let _gone = down(registry_watch)

  assert manager.get(registry, record.id) == Error(manager.Unavailable)
  assert manager.open(registry, record.id) == Error(manager.Unavailable)
  assert manager.stop_session(registry, record.id) == Error(manager.Unavailable)
  assert manager.page(registry, after: "") == Error(manager.Unavailable)
  assert manager.resolve(registry, record.id) == Error(manager.Unavailable)
  assert process.receive(closed, 0) == Error(Nil)
  process.send(release, Nil)
  assert process.receive(closed, 1000) == Ok(Nil)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(watch)
    as "registry loss cancels and drains its independent custody scope"
  assert catalogue.close(store) == Ok(Nil)
}

pub fn uninitialized_and_unknown_sessions_do_not_consume_capacity_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let pending = registration(9)
  assert catalogue.reserve(store, pending) == Ok(pending)
  let ready = saved(store, 10)
  let builds = process.new_subject()
  let registry =
    start(store, 1, fn(record, _) {
      process.send(builds, record.id)
      Ok(record.id)
    })
  assert manager.open(registry, pending.id) == Error(manager.NotInitialized)
  assert manager.open(registry, "unknown")
    == Error(manager.Catalogue(catalogue.Missing))
  assert manager.stop_session(registry, "unknown")
    == Error(manager.Catalogue(catalogue.Missing))
  assert process.receive(builds, 0) == Error(Nil)
  let assert Ok(manager.Opening(operation)) = manager.open(registry, ready.id)
    as "refused requests left the sole capacity slot free"
  await_status(registry, ready.id, manager.Resident(operation))
  assert process.receive(builds, 1000) == Ok(ready.id)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn outer_shutdown_waits_for_registry_to_drain_before_normal_exit_test() {
  process.trap_exits(True)
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 12)
  let draining = process.new_subject()
  let assert Ok(daemon) =
    lifetime.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, owner, _directory) {
          let assert Ok(Nil) =
            custody.publish(owner, custody.Storage, fn() {
              let release = process.new_subject()
              process.send(draining, release)
              process.receive_forever(release)
              Ok(Nil)
            })
            as "original custody owns the delayed drain"
          Ok(record.id)
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "lifetime-test",
      limit: 1,
    )
    as "daemon lifetime starts"
  let registry = lifetime.registry(daemon)
  let watch = process.monitor(lifetime.witness(daemon))
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "instance admitted"
  await_status(registry, record.id, manager.Resident(operation))

  // Outer cancellation kills the managed worker, which is the registry's
  // starter. That parent loss must request ordered shutdown, not normal exit.
  lifetime.shutdown(daemon)
  let assert Ok(release) = process.receive(draining, 1000)
    as "registry has begun shutdown after starter loss"
  assert manager.open(registry, record.id) == Error(manager.Unavailable)
  assert manager.get(registry, record.id)
    == Ok(manager.View(record, manager.Stopping(operation)))
  assert process.is_alive(lifetime.witness(daemon))
  let no_proof =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(20)
  assert no_proof == Error(Nil)
  process.send(release, Nil)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(watch)
    as "outer normal exit follows all original custody proofs"
  assert catalogue.close(store) == Ok(Nil)
  process.trap_exits(False)
}

pub fn registry_kill_loses_outer_proof_even_when_inner_cleanup_finishes_test() {
  process.trap_exits(True)
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 13)
  let built = process.new_subject()
  let draining = process.new_subject()
  let assert Ok(daemon) =
    lifetime.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, owner, _directory) {
          let assert Ok(Nil) =
            custody.publish(owner, custody.Storage, fn() {
              let release = process.new_subject()
              process.send(draining, release)
              process.receive_forever(release)
              Ok(Nil)
            })
            as "cleanup survives registry loss"
          process.send(built, custody.owner(owner))
          Ok(record.id)
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "lifetime-test",
      limit: 1,
    )
    as "daemon lifetime starts"
  let registry = lifetime.registry(daemon)
  let watch = process.monitor(lifetime.witness(daemon))
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "instance admitted"
  let assert Ok(owner) = process.receive(built, 1000) as "custody published"
  let inner_watch = process.monitor(owner)
  await_status(registry, record.id, manager.Resident(operation))
  process.kill(manager.pid(registry))
  let outer = down(watch)
  assert outer.reason != process.Normal
  let assert Ok(release) = process.receive(draining, 1000)
    as "inner scope still performs independent cleanup"
  assert process.is_alive(owner)
  process.send(release, Nil)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(inner_watch)
    as "inner cleanup can succeed after the aggregate proof was lost"

  // The production root knows only its original outer verdict. Later inner
  // success is not a new aggregate proof and cannot authorize lock release.
  assert !process.is_alive(lifetime.witness(daemon))
  assert outer.reason != process.Normal
  assert catalogue.close(store) == Ok(Nil)
  process.trap_exits(False)
}

pub fn registry_kill_with_failed_cleanup_never_proves_outer_retirement_test() {
  process.trap_exits(True)
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 14)
  let built = process.new_subject()
  let released = process.new_subject()
  let assert Ok(daemon) =
    lifetime.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, owner, _directory) {
          let assert Ok(Nil) =
            custody.publish(owner, custody.Runtime, fn() {
              Error("injected lifetime drain failure")
            })
            as "runtime cleanup can fail after the registry dies"
          let assert Ok(Nil) =
            custody.publish(owner, custody.Storage, fn() {
              process.send(released, Nil)
              Ok(Nil)
            })
            as "storage remains behind failed runtime cleanup"
          process.send(built, owner)
          Ok(record.id)
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "lifetime-test",
      limit: 1,
    )
    as "daemon lifetime starts"
  let registry = lifetime.registry(daemon)
  let watch = process.monitor(lifetime.witness(daemon))
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "instance admitted"
  let assert Ok(owner) = process.receive(built, 1000) as "custody published"
  await_status(registry, record.id, manager.Resident(operation))
  process.kill(manager.pid(registry))
  assert down(watch).reason != process.Normal
  let assert custody.RecoveryBlocked(custody.Failed(custody.Runtime, reason)) =
    custody.close(owner, within_ms: 1000)
    as "inner cleanup retains its unresolved reservation"
  assert reason == "injected lifetime drain failure"
  assert process.receive(released, 0) == Error(Nil)
  assert process.is_alive(custody.owner(owner))
  assert catalogue.close(store) == Ok(Nil)
  process.trap_exits(False)
}

pub fn outer_lifetime_survives_repeated_incarnations_with_one_registry_test() {
  process.trap_exits(True)
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 15)
  let assert Ok(daemon) =
    lifetime.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, _, _directory) { Ok(record.id) },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "lifetime-test",
      limit: 1,
    )
    as "daemon lifetime starts"
  let registry = lifetime.registry(daemon)
  let witness = lifetime.witness(daemon)
  let watch = process.monitor(witness)
  let _last =
    int.range(from: 0, to: 32, with: "", run: fn(previous, _) {
      let assert Ok(manager.Opening(operation)) =
        manager.open(registry, record.id)
        as "each cycle can reuse the sole live reservation"
      assert operation != previous
      await_status(registry, record.id, manager.Resident(operation))
      assert manager.stop_session(registry, record.id)
        == Ok(manager.Stopping(operation))
      await_status(registry, record.id, manager.Saved)
      await_domains_retired(registry)
      assert process.is_alive(witness)
      operation
    })

  // Only the registry is adopted into the outer scope. Incarnation monitors
  // stay in its bounded slot map and are removed after each normal retirement.
  lifetime.shutdown(daemon)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(watch)
    as "the unchanged outer witness retires after all repeated opens"
  assert catalogue.close(store) == Ok(Nil)
  process.trap_exits(False)
}

/// One registry turn answers every question a socket frame's authority rests
/// on: the daemon's lifetime, the session's retained incarnation, and the
/// credential's current membership.
///
/// Each refusal is distinct, because the transport reports "revoked" and
/// "stale" to the attached client in different words, and a collapsed answer
/// that could not tell them apart would report a revocation as an outage.
pub fn one_turn_answers_epoch_incarnation_and_authority_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 700)
  let assert Ok(owner_digest) = access.credential_digest(string.repeat("a", 64))
    as "owner digest is valid"
  let assert Ok(member_digest) =
    access.credential_digest(string.repeat("b", 64))
    as "member digest is valid"
  let assert Ok(owner) =
    access.bootstrap_owner(store, "owner", "Owner", owner_digest)
    as "the durable owner is established"
  let assert Ok(member) =
    access.create_member(store, "reader", "Reader", member_digest)
    as "the participant exists"
  let assert Ok(Nil) =
    access.grant(store, member.id, record.id, access.Observer)
    as "membership grants only this session"
  let registry = start(store, 2, fn(record, _) { Ok(record.id) })

  // Nothing is resident, so the credential is never read: the answer is
  // already no, and reading it would make a stale socket a membership probe.
  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: "daemon-test:0",
      digest: owner_digest,
    )
    == Error(manager.StaleIncarnation)

  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "explicit admission"
  await_status(registry, record.id, manager.Resident(operation))

  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: operation,
      digest: owner_digest,
    )
    == Ok(#(owner, access.Owner))
  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: operation,
      digest: member_digest,
    )
    == Ok(#(member, access.Participant(access.Observer)))
  assert manager.frame_authority(
      registry,
      epoch: "previous",
      id: record.id,
      incarnation: operation,
      digest: owner_digest,
    )
    == Error(manager.StaleEpoch)
  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: "daemon-test:99",
      digest: owner_digest,
    )
    == Error(manager.StaleIncarnation)

  // Revocation is answered by the very next frame check. It reaches the
  // catalogue through `administer`, which is the only way a running daemon
  // writes the credential, principal and membership tables, and which drops
  // the registry's remembered authorities as it goes. Revoking behind the
  // registry's back by writing `store` directly is not a path any production
  // caller has, and a test that took it would be pinning the mechanism rather
  // than the property.
  assert manager.administer(
      registry,
      owner_digest,
      "daemon-test",
      manager.RevokeMembership(member.id, record.id),
    )
    == Ok(member)
  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: operation,
      digest: member_digest,
    )
    == Error(manager.Unauthorized)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

/// A remembered frame authority does not outlive the slot it was resolved for.
///
/// The memo is keyed by credential and session, not by incarnation, so an entry
/// left behind by a retired slot would be read again when the same session
/// reopens. This fixture revokes while nothing is resident — the window in which
/// the registry sees no `Administer` and drops nothing — and the reopened
/// session must refuse the member. It also pins the bound on the memo: entries
/// belong to resident sessions, not to every session the daemon has ever held.
pub fn a_retired_slot_takes_its_remembered_authority_with_it_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 720)
  let assert Ok(owner_digest) = access.credential_digest(string.repeat("c", 64))
    as "owner digest is valid"
  let assert Ok(member_digest) =
    access.credential_digest(string.repeat("d", 64))
    as "member digest is valid"
  let assert Ok(_owner) =
    access.bootstrap_owner(store, "owner", "Owner", owner_digest)
    as "the durable owner is established"
  let assert Ok(member) =
    access.create_member(store, "reader", "Reader", member_digest)
    as "the participant exists"
  let assert Ok(Nil) =
    access.grant(store, member.id, record.id, access.Observer)
    as "membership grants only this session"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })

  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "explicit admission"
  await_status(registry, record.id, manager.Resident(operation))
  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: operation,
      digest: member_digest,
    )
    == Ok(#(member, access.Participant(access.Observer)))

  // The slot retires, and with it the answer just remembered for this member.
  let _closing = manager.stop_session(registry, record.id)
  await_status(registry, record.id, manager.Saved)
  await_domains_retired(registry)

  // Writing the catalogue directly is the point of the fixture rather than an
  // impersonation of a production path: it changes membership without the
  // `Administer` message that would drop the memo wholesale, so only the
  // removal at slot retirement can be what makes the next answer current.
  assert access.revoke_membership(store, member.id, record.id) == Ok(Nil)

  let assert Ok(manager.Opening(reopened)) = manager.open(registry, record.id)
    as "the saved identity reopens under a new incarnation"
  await_status(registry, record.id, manager.Resident(reopened))
  assert manager.frame_authority(
      registry,
      epoch: "daemon-test",
      id: record.id,
      incarnation: reopened,
      digest: member_digest,
    )
    == Error(manager.Unauthorized)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

/// Domain source enumeration walks its pages on the builder's own process.
///
/// A hundred and twenty sources span two pages, so a walk that stopped at the
/// first one would answer with a hundred and would look exactly like a domain
/// that is smaller than it is.
pub fn domain_sources_are_enumerated_across_pages_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let records = shared_domain_sessions(store, 120)
  let enumerated = process.new_subject()
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, sources, _) {
          process.send(enumerated, sources())
          Ok(domain_service.inert())
        },
        build: fn(record, _domain, _services, _, _directory) { Ok(record.id) },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "domain-sources",
      limit: 2,
    )
    as "registry starts"
  let assert Ok(first) = list.first(records) as "the fixture has a session"
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "opening one session builds the shared domain"
  let assert Ok(Ok(sources)) = process.receive(enumerated, 5000)
    as "the domain builder resolves its own sources"
  assert list.length(sources) == 120
  assert list.contains(
    list.map(sources, fn(source: shared_history.Source) { source.path }),
    first.path,
  )
  await_status(registry, first.id, manager.Resident(operation))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

/// The bounded source cap survives moving the walk off the registry: an
/// oversized domain is refused rather than truncated to an
/// authorized-looking prefix.
pub fn an_oversized_domain_refuses_its_source_enumeration_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let records = shared_domain_sessions(store, 513)
  let enumerated = process.new_subject()
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, sources, _) {
          process.send(enumerated, sources())
          Ok(domain_service.inert())
        },
        build: fn(record, _domain, _services, _, _directory) { Ok(record.id) },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "domain-cap",
      limit: 2,
    )
    as "registry starts"
  let assert Ok(first) = list.first(records) as "the fixture has a session"
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "opening one session builds the shared domain"
  assert process.receive(enumerated, 10_000)
    == Ok(Error("domain exceeds the bounded source limit"))
  await_status(registry, first.id, manager.Resident(operation))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

// Every registration shares one workspace, so all of them bind to the same
// `WorkspacePrivate` domain and its source enumeration has to page.
fn shared_domain_sessions(
  store: catalogue.Catalogue,
  count: Int,
) -> List(catalogue.Registration) {
  let anchor = raw_saved(store, 6000)
  let shared =
    domain.Domain(
      domain.key(domain.WorkspacePrivate, anchor.workspace, anchor.id),
      domain.WorkspacePrivate,
      anchor.workspace,
      "",
      "/fixture-domains/shared/memory.db",
      "/fixture-domains/shared/search.db",
    )
  assert domain.bind(store, anchor.id, shared) == Ok(shared)
  let rest =
    list.index_map(list.repeat(Nil, count - 1), fn(_, offset) {
      let index = offset + 1
      let record = raw_saved(store, 6000 + index)
      assert domain.bind(store, record.id, shared) == Ok(shared)
      record
    })
  [anchor, ..rest]
}

// Saved describes the session. Reopening also requires the last shared domain's
// original normal retirement, observed without repeating an admission request.
fn await_domains_retired(registry) {
  assert poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.summary(registry) {
        Ok(manager.Summary(domain_occupied: 0, ..)) -> poll.Done(Nil)
        Ok(manager.Summary(domain_blocked: blocked, ..)) if blocked > 0 ->
          poll.Fail("domain cleanup lost retirement proof")
        Ok(_) -> poll.Retry
        Error(error) -> poll.Fail(string.inspect(error))
      }
    })
    == poll.Answered(Nil)
}

// A daemon killed with SIGKILL leaves two shapes of durable wreckage behind:
// registrations whose creation never reconciled, and databases whose writer
// lease was never released. The first shape is what these two tests are about;
// the second reaches the registry as a builder error.
pub fn incomplete_reservation_lists_as_reserved_rather_than_saved_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let pending = registration(931)
  assert catalogue.reserve(store, pending) == Ok(pending)
  let ready = saved(store, 932)
  let registry = start(store, 2, fn(record, _) { Ok(record.id) })

  // The rows a terminal renders. The reservation must not wear the same label
  // as the session beside it, because only one of the two can be opened, and
  // reading liveness alone reported both of them as saved.
  let assert Ok(#(_revision, rows)) = manager.page(registry, after: "")
    as "listing reads metadata without opening either path"
  let labelled = list.map(rows, fn(row) { #(row.registration.id, row.status) })
  assert list.key_find(labelled, pending.id) == Ok(manager.Reserved)
  assert list.key_find(labelled, ready.id) == Ok(manager.Saved)

  // And the label tells the truth: the reservation is still not openable.
  assert manager.open(registry, pending.id) == Error(manager.NotInitialized)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

// An unreconciled creation owns no registry slot, so the owner can archive or
// delete it from a page (the home draws both on its "needs attention" row). The
// archive keeps the row reserved and still unopenable, and a restore does not
// open it; the delete removes the registration.
pub fn an_unreconciled_creation_can_be_archived_and_deleted_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let archived = registration(933)
  let doomed = registration(934)
  assert catalogue.reserve(store, archived) == Ok(archived)
  assert catalogue.reserve(store, doomed) == Ok(doomed)
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })

  let assert Ok(view) =
    manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      archived.id,
      catalogue.Archived,
    )
    as "the owner archives a reservation"
  assert view.status == manager.Reserved
  assert manager.open(registry, archived.id) == Error(manager.NotInitialized)
  let assert Ok(restored) =
    manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      archived.id,
      catalogue.Active,
    )
    as "a restore does not open it"
  assert restored.status == manager.Reserved

  let assert Ok(_) =
    manager.delete_session(
      registry,
      owner,
      "daemon-test",
      doomed.id,
      "/unopened-daemon-manager-test",
    )
    as "the owner deletes a reservation"
  assert catalogue.get(store, doomed.id) == Error(catalogue.Missing)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn failed_builder_answers_its_own_operation_rather_than_stale_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 941)

  // What a stranded writer lease looks like from here: the builder reaches
  // the session's own database and is refused by its dead predecessor.
  let registry = start(store, 1, fn(_record, _) { Error("storage refused") })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "admission accepts the open before the builder runs"

  // Cleanup drains and deletes the slot, usually before the requesting
  // terminal polls at all. That is what used to make a failure indistinguishable
  // from a request some replacement had overtaken.
  await_status(registry, record.id, manager.Saved)
  assert manager.operation(registry, record.id, operation)
    == Error(manager.StartFailed("storage refused"))

  // One open is all the memo answers for; anything else is genuinely stale.
  assert manager.operation(registry, record.id, "another-operation")
    == Error(manager.StaleOperation)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn delete_refuses_a_registration_outside_the_sessions_directory_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"

  // The victim is a directory holding a file, which is what makes the
  // refusal observable: a recursive unlink of `outside` would take the
  // file with it, while a refusal leaves both in place.
  let assert Ok(cwd) = simplifile.current_directory()
    as "the catalogue accepts only absolute paths"
  let root =
    cwd
    <> "/build/test_db/foreign-"
    <> int.to_string(ffi_os.system_time_ms())
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let outside = root <> "/elsewhere"
  let assert Ok(Nil) = simplifile.create_directory_all(outside)
    as "the tree the daemon must not touch exists"
  assert simplifile.write(to: outside <> "/keep", contents: "keep") == Ok(Nil)

  // Only a hand-edited or migrated row can name a path the daemon did not
  // mint, so the fixture writes one directly rather than going through
  // creation, which always lands under the sessions directory.
  let record = catalogue.Registration(..registration(4211), path: outside)
  assert catalogue.reserve(store, record) == Ok(record)
  let assert Ok(record) = catalogue.confirm(store, record.id)
    as "the foreign row is an ordinary saved registration"
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })

  // Containment is decided before the transaction, so the registration
  // survives the refusal along with the tree it names.
  assert manager.delete_session(
      registry,
      owner,
      "daemon-test",
      record.id,
      root <> "/sessions",
    )
    == Error(manager.AdminForeignPath)
  assert simplifile.is_directory(outside) == Ok(True)
  assert simplifile.is_file(outside <> "/keep") == Ok(True)
  let assert Ok(_) = manager.get(registry, record.id)
    as "a refused delete leaves the row readable"
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  let _ = simplifile.delete(root)
  Nil
}

// A parent session's file in a sessions directory of its own, registered as an
// ordinary saved session, with the owner who may delete it.
fn parent_in(
  store: catalogue.Catalogue,
  label: String,
  seed: Int,
) -> #(catalogue.Registration, String, access.Digest) {
  let assert Ok(cwd) = simplifile.current_directory()
    as "the catalogue accepts only absolute paths"
  let sessions =
    cwd
    <> "/build/test_db/release-"
    <> label
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
    <> "/sessions"
  let _removed = simplifile.delete_all([sessions])
  let assert Ok(Nil) = simplifile.create_directory_all(sessions)
    as "the sessions directory exists"
  let fresh = registration(seed)
  let record =
    catalogue.Registration(..fresh, path: sessions <> "/" <> fresh.id <> ".db")
  assert catalogue.reserve(store, record) == Ok(record)
  let assert Ok(record) = catalogue.confirm(store, record.id)
    as "the parent is an ordinary saved registration"
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  #(record, sessions, owner)
}

pub fn deleting_a_parent_owes_each_orchestrator_that_made_a_child_a_release_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(record, sessions, owner) = parent_in(store, "owed", 5101)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let rung = process.new_subject()
  manager.on_releases_owed(registry, fn() { process.send(rung, Nil) })

  // The parent started children on three orchestrators. One was refused and
  // made nothing, one may have started a child whose reply was lost, one is
  // running, and one finished.
  remote_stubs.write(record.path, [
    remote_stubs.stub("desk", 1, remote_child.Refused("the cap is 4")),
    remote_stubs.stub("box", 2, remote_child.Requested),
    remote_stubs.stub(
      "box",
      3,
      remote_child.Spawned(remote_stubs.placed(3, 9_000_000_000_000)),
    ),
    remote_stubs.stub(
      "zed",
      4,
      remote_child.Settled(
        remote_stubs.placed(4, 9_000_000_000_000),
        agent.Completed,
        remote_spawn.ChildUsage(
          input: 1,
          output: 1,
          cache_read: 0,
          cache_write: 0,
          cost: 0.0,
        ),
      ),
    ),
  ])
  let assert Ok(_) =
    manager.delete_session(registry, owner, "daemon-test", record.id, sessions)
    as "the owner deletes the parent"
  assert catalogue.get(store, record.id) == Error(catalogue.Missing)

  // One row for each orchestrator that may hold a child, each once, naming the
  // deleted session, and the drainer was rung for them.
  let assert Ok(rows) = manager.remote_releases(registry)
  assert list.map(rows, fn(row) { #(row.parent_session, row.orchestrator) })
    == [#(record.id, "box"), #(record.id, "zed")]
  assert process.receive(rung, 0) == Ok(Nil)

  // A row goes when its orchestrator answers, and settling it twice is harmless.
  let assert [first, second] = rows
  assert manager.settle_remote_release(registry, first) == Ok(Nil)
  assert manager.settle_remote_release(registry, first) == Ok(Nil)
  assert manager.remote_releases(registry) == Ok([second])
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn deleting_a_parent_that_started_nothing_elsewhere_owes_nothing_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(record, sessions, owner) = parent_in(store, "none", 5102)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let rung = process.new_subject()
  manager.on_releases_owed(registry, fn() { process.send(rung, Nil) })

  // Only a refused child: no orchestrator holds anything for this parent.
  remote_stubs.write(record.path, [
    remote_stubs.stub("desk", 1, remote_child.Refused("the cap is 4")),
  ])
  let assert Ok(_) =
    manager.delete_session(registry, owner, "daemon-test", record.id, sessions)
  assert manager.remote_releases(registry) == Ok([])
  assert process.receive(rung, 0) == Error(Nil)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_parent_whose_file_cannot_be_read_is_still_deleted_with_no_rows_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(record, sessions, owner) = parent_in(store, "damaged", 5103)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })

  // A session whose file is not a session could not have been waited on, so
  // its children run to their deadlines as they did before releases existed.
  assert simplifile.write(to: record.path, contents: "not a session file")
    == Ok(Nil)
  let assert Ok(_) =
    manager.delete_session(registry, owner, "daemon-test", record.id, sessions)
  assert catalogue.get(store, record.id) == Error(catalogue.Missing)
  assert manager.remote_releases(registry) == Ok([])
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn failed_opening_reason_precedes_closing_and_clears_on_admission_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let first = saved(store, 946)
  let second = saved(store, 947)
  let building = process.new_subject()
  let draining = process.new_subject()
  let diagnostic = "/workspace/loom.toml: missing model fixture"
  let registry =
    start(store, 1, fn(_, owner) {
      let assert Ok(Nil) =
        custody.publish(owner, custody.Storage, fn() {
          let release = process.new_subject()
          process.send(draining, release)
          process.receive_forever(release)
          Ok(Nil)
        })
        as "the existing storage custody seam holds retirement"
      let outcome = process.new_subject()
      process.send(building, #(custody.owner(owner), outcome))
      process.receive_forever(outcome)
    })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "the failed opening has an exact identity"
  let assert Ok(#(owner, outcome)) = process.receive(building, 1000)
    as "the builder waits for its controlled result"
  let watch = process.monitor(owner)
  process.send(outcome, Error(diagnostic))
  let assert Ok(release) = process.receive(draining, 1000)
    as "retirement cannot finish before the test releases custody"
  await_status(registry, first.id, manager.Stopping(operation))

  // Observe the diagnostic while the live slot still says Stopping. These
  // reads cannot release capacity or authorize a replacement incarnation.
  let failure = manager.operation(registry, first.id, operation)
  let stale = manager.operation(registry, first.id, "another-operation")
  let replacement = manager.open(registry, first.id)
  let capacity = manager.open(registry, second.id)
  let resolved = manager.resolve(registry, first.id)
  let retained = process.is_alive(owner)
  process.send(release, Nil)
  let assert process.ProcessDown(reason: process.Normal, ..) = down(watch)
    as "only the original custody witness permits replacement"
  await_status(registry, first.id, manager.Saved)
  assert failure == Error(manager.StartFailed(diagnostic))
  assert stale == Error(manager.StaleOperation)
  assert replacement == Error(manager.Unavailable)
  assert capacity == Error(manager.Capacity)
  assert resolved == Error(manager.Unavailable)
  assert retained
  assert manager.operation(registry, first.id, operation) == failure

  // Park the next builder before it can publish any result. A stale read
  // here proves admission cleared the memo, rather than a later overwrite.
  await_domains_retired(registry)
  let assert Ok(manager.Opening(reopened)) = manager.open(registry, first.id)
    as "confirmed retirement permits the next admission"
  let assert Ok(#(_, outcome)) = process.receive(building, 1000)
    as "replacement waits before publishing"
  let old = manager.operation(registry, first.id, operation)
  let current = manager.operation(registry, first.id, reopened)
  process.send(outcome, Ok(first.id))
  await_status(registry, first.id, manager.Resident(reopened))
  let _closing = manager.stop_session(registry, first.id)
  let assert Ok(release) = process.receive(draining, 1000)
    as "replacement retains its own cleanup custody"
  process.send(release, Nil)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  assert reopened != operation
  assert old == Error(manager.StaleOperation)
  assert current == Ok(manager.View(first, manager.Opening(reopened)))
}

pub fn retired_start_failure_retains_a_bounded_utf8_reason_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 945)
  let diagnostic =
    "/workspace/loom.toml: not valid toml\n" <> string.repeat("λ", 2000)
  let registry = start(store, 1, fn(_, _) { Error(diagnostic) })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, record.id)
    as "the exact operation is admitted"
  await_status(registry, record.id, manager.Saved)
  let observed = manager.operation(registry, record.id, operation)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  let assert Error(manager.StartFailed(reason)) = observed
    as "the reason survives successful cleanup"
  assert string.byte_size(reason) <= 2048
  assert string.starts_with(reason, "/workspace/loom.toml: not valid toml ")
  assert string.ends_with(reason, "…")
  assert !string.contains(reason, "\n")
}

// The wire form of a session view, wrapped as the reply the terminal decodes.
fn reply_to_get(view: manager.View) -> String {
  "{\"v\":2,\"reply_to\":1,\"event\":\"sessions.get\",\"body\":"
  <> json.to_string(server.view_json(view))
  <> "}"
}

pub fn the_registry_seeds_the_subtitle_once_and_the_wire_carries_it_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 870)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })

  // A session with no prompt omits the member, so its frame is the one an
  // older daemon sent, and the terminal's decoder reads it as no subtitle.
  let assert Ok(bare) = manager.get(registry, record.id) as "view loads"
  assert bare.registration.subtitle == option.None
  assert !string.contains(reply_to_get(bare), "subtitle")
  let assert Ok(terminal_protocol.Answer(
    _,
    _,
    terminal_protocol.SessionReply(row),
  )) = terminal_protocol.decode(reply_to_get(bare))
    as "an older frame decodes in the new terminal"
  assert row.subtitle == option.None

  // The hub's report is a cast. The registry handles it in its own turn, and
  // the next call from this process queues behind it.
  manager.seed_subtitle(registry, record.id, "  Plan the\n migration")
  let assert Ok(seeded) = manager.get(registry, record.id)
    as "view loads after the report"
  assert seeded.registration.subtitle == option.Some("Plan the")
  let assert Ok(terminal_protocol.Answer(
    _,
    _,
    terminal_protocol.SessionReply(row),
  )) = terminal_protocol.decode(reply_to_get(seeded))
    as "a newer frame decodes in the new terminal"
  assert row.subtitle == option.Some("Plan the")

  // A second report, a report for a session that is not there, and a report
  // with no text change nothing.
  manager.seed_subtitle(registry, record.id, "A different first line")
  manager.seed_subtitle(registry, "no-such-session", "ignored")
  let assert Ok(again) = manager.get(registry, record.id) as "view loads again"
  assert again == seeded
  let assert Ok(#(_, page)) = manager.page(registry, after: "") as "page loads"
  assert list.map(page, fn(view) { view.registration.subtitle })
    == [option.Some("Plan the")]
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

fn string_digest(letter: String) -> access.Digest {
  let assert Ok(digest) = access.credential_digest(string.repeat(letter, 64))
    as "fixture uses a valid digest representation"
  digest
}

pub fn every_open_builds_from_the_profile_the_registration_stores_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let profiled =
    catalogue.Registration(..registration(920), profile: option.Some("alt"))
  assert catalogue.reserve(store, profiled) == Ok(profiled)
  let assert Ok(profiled) = catalogue.confirm(store, profiled.id)
    as "fixture represents initialized metadata"
  let selected =
    domain.Domain(
      domain.key(domain.SessionOnly, profiled.workspace, profiled.id),
      domain.SessionOnly,
      profiled.workspace,
      "",
      "/fixture-domains/" <> profiled.id <> "/memory.db",
      "/fixture-domains/" <> profiled.id <> "/search.db",
    )
  assert domain.bind(store, profiled.id, selected) == Ok(selected)
  let built = process.new_subject()
  let registry =
    start(store, 1, fn(record, _) {
      process.send(built, record.profile)
      Ok(record.id)
    })

  // The first open and the open after a stop both hand the builder the stored
  // name, which is what lets a resume resolve it again.
  let assert Ok(manager.Opening(first)) = manager.open(registry, profiled.id)
    as "the first open admits the session"
  assert process.receive(built, 2000) == Ok(option.Some("alt"))
  await_status(registry, profiled.id, manager.Resident(first))
  let assert Ok(_) = manager.stop_session(registry, profiled.id)
    as "the session is stopped"
  await_status(registry, profiled.id, manager.Saved)
  let assert Ok(manager.Opening(second)) = manager.open(registry, profiled.id)
    as "the resume admits the session again"
  assert process.receive(built, 2000) == Ok(option.Some("alt"))
  await_status(registry, profiled.id, manager.Resident(second))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn every_open_builds_from_the_model_the_registration_stores_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let pinned =
    catalogue.Registration(
      ..registration(921),
      profile: option.Some("alt"),
      model: option.Some("fast"),
    )
  assert catalogue.reserve(store, pinned) == Ok(pinned)
  let assert Ok(pinned) = catalogue.confirm(store, pinned.id)
    as "fixture represents initialized metadata"
  let selected =
    domain.Domain(
      domain.key(domain.SessionOnly, pinned.workspace, pinned.id),
      domain.SessionOnly,
      pinned.workspace,
      "",
      "/fixture-domains/" <> pinned.id <> "/memory.db",
      "/fixture-domains/" <> pinned.id <> "/search.db",
    )
  assert domain.bind(store, pinned.id, selected) == Ok(selected)
  let built = process.new_subject()
  let registry =
    start(store, 1, fn(record, _) {
      process.send(built, #(record.profile, record.model))
      Ok(record.id)
    })

  // The first open and the open after a stop both hand the builder the stored
  // key beside the stored profile, which is what lets a resume resolve both
  // again.
  let assert Ok(manager.Opening(first)) = manager.open(registry, pinned.id)
    as "the first open admits the session"
  assert process.receive(built, 2000)
    == Ok(#(option.Some("alt"), option.Some("fast")))
  await_status(registry, pinned.id, manager.Resident(first))
  let assert Ok(_) = manager.stop_session(registry, pinned.id)
    as "the session is stopped"
  await_status(registry, pinned.id, manager.Saved)
  let assert Ok(manager.Opening(second)) = manager.open(registry, pinned.id)
    as "the resume admits the session again"
  assert process.receive(built, 2000)
    == Ok(#(option.Some("alt"), option.Some("fast")))
  await_status(registry, pinned.id, manager.Resident(second))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

// --- handing a session to another orchestrator (phase 5) ----------------------

const op_a = "0192f3c1-7b0e-7d2a-9c11-4f5a6b7c8d9e"

const op_b = "0192f3c1-7b0e-7d2a-9c11-4f5a6b7c8d9f"

// A saved registration on the executor `box`, whose workspace is a registered
// name, with the session-only mapping such a session has. The path is never
// opened.
fn remote_saved(
  store: catalogue.Catalogue,
  seed: Int,
) -> catalogue.Registration {
  let base = registration(seed)
  let record =
    catalogue.Registration(..base, workspace: "repo", executor: "box")
  assert catalogue.reserve(store, record) == Ok(record)
  let assert Ok(record) = catalogue.confirm(store, record.id)
    as "fixture represents initialized metadata without opening its path"
  let selected =
    domain.Domain(
      domain.key(domain.SessionOnly, "repo", record.id),
      domain.SessionOnly,
      "repo",
      "",
      "/fixture-domains/" <> record.id <> "/memory.db",
      "/fixture-domains/" <> record.id <> "/search.db",
    )
  assert domain.bind(store, record.id, selected) == Ok(selected)
  record
}

fn owner_and_member(store: catalogue.Catalogue) {
  let assert Ok(owner) = access.credential_digest(string.repeat("a", 64))
    as "owner digest"
  let assert Ok(member) = access.credential_digest(string.repeat("b", 64))
    as "member digest"
  let assert Ok(_) = access.bootstrap_owner(store, "owner", "Owner", owner)
    as "owner exists"
  let assert Ok(_) = access.create_member(store, "member", "Member", member)
    as "member exists"
  #(owner, member)
}

pub fn only_the_owner_moves_a_session_that_lives_on_an_executor_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, member) = owner_and_member(store)
  let local = saved(store, 920)
  let remote = remote_saved(store, 921)
  let registry = start(store, 2, fn(record, _) { Ok(record.id) })

  // The owner's authority and epoch are decided in the registry's own turn, as
  // for every administration, before anything is read or written.
  assert manager.begin_move(
      registry,
      owner,
      "stale",
      remote.id,
      to: "laptop",
      op: op_a,
    )
    == Error(manager.AdminStaleEpoch)
  assert manager.begin_move(
      registry,
      member,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_a,
    )
    == Error(manager.AdminForbidden)

  // A session whose checkout is a directory on this machine has nothing an
  // executor could hold for the receiver, so it cannot move.
  let assert Error(manager.AdminNotMovable(_)) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      local.id,
      to: "laptop",
      op: op_a,
    )
  assert manager.custody(registry, local.id) == Ok(catalogue.Resident)
  assert manager.custody(registry, remote.id) == Ok(catalogue.Resident)
  assert manager.begin_move(
      registry,
      owner,
      "daemon-test",
      "0192f3c1-0000-7000-8000-000000000001",
      to: "laptop",
      op: op_a,
    )
    == Error(manager.AdminMetadata(catalogue.Missing))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_archived_session_is_restored_before_it_moves_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let remote = remote_saved(store, 922)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let assert Ok(_) =
    manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      remote.id,
      catalogue.Archived,
    )
  let assert Error(manager.AdminNotMovable(_)) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_a,
    )
  assert manager.custody(registry, remote.id) == Ok(catalogue.Resident)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn beginning_a_move_commits_the_intent_and_stops_the_slot_together_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let remote = remote_saved(store, 923)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let assert Ok(manager.Opening(operation)) = manager.open(registry, remote.id)
  await_status(registry, remote.id, manager.Resident(operation))

  // One reply commits `Moving` and cancels the running slot. The row is
  // durable by the time the reply is sent, whatever the drain is doing.
  let moving = catalogue.Moving(op: op_a, to: "laptop")
  assert manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_a,
    )
    == Ok(moving)
  assert catalogue.custody(store, remote.id) == Ok(moving)
  await_status(registry, remote.id, manager.Saved)

  // No runtime may open the store while the move is in flight, and the owner
  // cannot rename the session, change its visibility or remove it from under
  // the mover.
  assert manager.open(registry, remote.id)
    == Error(manager.SessionMoving(op: op_a, to: "laptop"))
  assert manager.rename(registry, owner, "daemon-test", remote.id, "changed")
    == Error(manager.AdminMoving(op: op_a, to: "laptop"))
  assert manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      remote.id,
      catalogue.Archived,
    )
    == Error(manager.AdminMoving(op: op_a, to: "laptop"))
  assert manager.delete_session(
      registry,
      owner,
      "daemon-test",
      remote.id,
      "/unused",
    )
    == Error(manager.AdminMoving(op: op_a, to: "laptop"))

  // A second request toward the same orchestrator is the same move, and it
  // answers the stored operation and not the one it offered. Toward another
  // orchestrator it is a conflict.
  assert manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_b,
    )
    == Ok(moving)
  assert manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "desk",
      op: op_b,
    )
    == Error(manager.AdminMetadata(catalogue.Conflict))
  assert manager.moving_sessions(registry)
    == Ok([catalogue.Pending(session: remote.id, op: op_a, to: "laptop")])
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_aborted_move_gives_the_session_back_to_admission_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let remote = remote_saved(store, 924)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let assert Ok(_) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_a,
    )
  assert manager.abort_move(registry, remote.id, op: op_b)
    == Error(manager.Catalogue(catalogue.Conflict))
  assert manager.abort_move(registry, remote.id, op: op_a)
    == Ok(catalogue.Resident)
  assert manager.moving_sessions(registry) == Ok([])
  let assert Ok(manager.Opening(operation)) = manager.open(registry, remote.id)
  await_status(registry, remote.id, manager.Resident(operation))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_finished_move_leaves_a_tombstone_that_answers_for_the_session_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let remote = remote_saved(store, 925)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let assert Ok(_) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_a,
    )
  let moved = catalogue.Moved(op: op_a, to: "laptop")
  assert manager.finish_move(registry, remote.id, op: op_a) == Ok(moved)
  assert manager.finish_move(registry, remote.id, op: op_a) == Ok(moved)
  assert manager.moving_sessions(registry) == Ok([])

  // Archiving the stub hides it and leaves the tombstone naming the owner.
  let assert Ok(_) =
    manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      remote.id,
      catalogue.Archived,
    )
  assert catalogue.visibility(store, remote.id) == Ok(catalogue.Archived)
  assert manager.custody(registry, remote.id) == Ok(moved)

  // Open, restore, delete and a second move all answer with the new owner, and
  // none of them opens a slot or touches a file. The late abort of the move
  // that finished cannot undo it.
  assert manager.open(registry, remote.id)
    == Error(manager.SessionMoved(to: "laptop"))
  assert manager.rename(registry, owner, "daemon-test", remote.id, "changed")
    == Error(manager.AdminMoved(to: "laptop"))
  assert manager.isolate(
      registry,
      owner,
      "daemon-test",
      remote.id,
      "/new-state",
    )
    == Error(manager.AdminMoved(to: "laptop"))
  assert manager.set_visibility(
      registry,
      owner,
      "daemon-test",
      remote.id,
      catalogue.Active,
    )
    == Error(manager.AdminMoved(to: "laptop"))
  assert manager.delete_session(
      registry,
      owner,
      "daemon-test",
      remote.id,
      "/unused",
    )
    == Error(manager.AdminMoved(to: "laptop"))
  assert manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "desk",
      op: op_b,
    )
    == Error(manager.AdminMoved(to: "laptop"))
  assert manager.abort_move(registry, remote.id, op: op_a)
    == Error(manager.Catalogue(catalogue.Conflict))
  assert manager.custody(registry, remote.id) == Ok(moved)
  let assert Ok(view) = manager.get(registry, remote.id)
  assert view.status == manager.Saved
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn one_custody_read_answers_for_a_whole_page_of_sessions_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let going = remote_saved(store, 926)
  let gone = remote_saved(store, 927)
  let staying = remote_saved(store, 928)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let assert Ok(_) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      going.id,
      to: "laptop",
      op: op_a,
    )
  let assert Ok(_) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      gone.id,
      to: "desk",
      op: op_b,
    )
  let assert Ok(_) = manager.finish_move(registry, gone.id, op: op_b)

  // Each identity is paired with what `custody` says of it, in the order asked.
  // A session with no move row is `Resident`, and so is an identity the
  // catalogue does not hold, because the identities of a listing come from the
  // catalogue's own page and the read does not check them again.
  assert manager.custodies(registry, [
      going.id,
      "not-a-session",
      staying.id,
      gone.id,
    ])
    == Ok([
      #(going.id, catalogue.Moving(op: op_a, to: "laptop")),
      #("not-a-session", catalogue.Resident),
      #(staying.id, catalogue.Resident),
      #(gone.id, catalogue.Moved(op: op_b, to: "desk")),
    ])
  assert manager.custodies(registry, []) == Ok([])
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

// A scratch directory for the files an import places.
fn scratch(label: String) -> String {
  let assert Ok(here) = simplifile.current_directory()
    as "the working directory is known"
  let directory =
    here
    <> "/build/test_db/move-"
    <> label
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let _removed = simplifile.delete_all([directory])
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "scratch directory exists"
  directory
}

fn imported(seed: Int, directory: String, received: String) -> manager.Import {
  let base = registration(seed)
  let registration =
    catalogue.Registration(
      ..base,
      path: directory <> "/" <> base.id <> ".db",
      workspace: "repo",
      executor: "box",
      configuration: "",
      state: catalogue.Reserved,
    )
  manager.Import(
    registration:,
    mapping: domain.Domain(
      domain.key(domain.SessionOnly, "repo", registration.id),
      domain.SessionOnly,
      "repo",
      "",
      "/fixture-domains/" <> registration.id <> "/memory.db",
      "/fixture-domains/" <> registration.id <> "/search.db",
    ),
    op: op_a,
    from: "desk",
    received:,
    subtitle: option.Some("first words"),
    relay_to: option.None,
    relayed_at_ms: 0,
  )
}

pub fn an_import_registers_records_and_places_the_file_in_one_turn_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let directory = scratch("import")
  let received = directory <> "/incoming"
  let assert Ok(Nil) = simplifile.write(received, "the session file")
  let request = imported(926, directory, received)
  let id = request.registration.id
  let imported_row = catalogue.Imported(op: op_a, from: "desk")
  assert manager.import_session(registry, request) == Ok(imported_row)

  // The registration is saved with the subtitle the source showed, the file is
  // where the registration says, and the copy is no longer waiting.
  let assert Ok(view) = manager.get(registry, id)
  assert view.registration.state == catalogue.Saved
  assert view.registration.subtitle == option.Some("first words")
  assert simplifile.read(request.registration.path) == Ok("the session file")
  assert simplifile.is_file(received) == Ok(False)
  assert manager.custody(registry, id) == Ok(imported_row)

  // The same import arriving again, as a source does when the reply was lost,
  // answers the stored row and leaves the placed file alone. A copy that waits
  // beside it is a late duplicate, and it is removed and never put over the
  // file the session may have run on.
  assert manager.import_session(registry, request) == Ok(imported_row)
  assert simplifile.read(request.registration.path) == Ok("the session file")
  let assert Ok(Nil) = simplifile.write(received, "a late duplicate")
  assert manager.import_session(registry, request) == Ok(imported_row)
  assert simplifile.read(request.registration.path) == Ok("the session file")
  assert simplifile.is_file(received) == Ok(False)

  // The imported session is this catalogue's now: it opens, and it can move on
  // under a new op once it is stopped.
  let assert Ok(manager.Opening(operation)) = manager.open(registry, id)
  await_status(registry, id, manager.Resident(operation))

  // A repeat of the committed import is answered the row while the session
  // runs, and a late duplicate beside it is removed. A refusal here would be a
  // refusal after the commit, which the source takes as final. An import under
  // another operation would replace the file under a running session, and the
  // open slot refuses it.
  let assert Ok(Nil) = simplifile.write(received, "a late duplicate")
  assert manager.import_session(registry, request) == Ok(imported_row)
  assert simplifile.read(request.registration.path) == Ok("the session file")
  assert simplifile.is_file(received) == Ok(False)
  assert manager.import_session(registry, manager.Import(..request, op: op_b))
    == Error(manager.AdminBusy)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  let _removed = simplifile.delete_all([directory])
  Nil
}

pub fn an_import_whose_copy_is_gone_is_refused_and_leaves_nothing_placed_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let directory = scratch("import-gone")
  let request = imported(927, directory, directory <> "/never-received")
  let assert Error(manager.AdminFailed(_)) =
    manager.import_session(registry, request)
  assert simplifile.is_file(request.registration.path) == Ok(False)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  let _removed = simplifile.delete_all([directory])
  Nil
}

pub fn an_import_that_committed_before_its_rename_is_finished_by_its_repeat_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let directory = scratch("import-crash")
  let received = directory <> "/incoming"
  let assert Ok(Nil) = simplifile.write(received, "the session file")
  let request = imported(928, directory, received)

  // What a crash between the commit and the rename leaves: the row is written
  // and the copy still waits where it was received.
  let assert Ok(_) =
    domain.import_session(
      store,
      request.registration,
      request.mapping,
      op: op_a,
      from: "desk",
    )
  assert simplifile.is_file(request.registration.path) == Ok(False)

  // The source asks again, and the rename is done.
  assert manager.import_session(registry, request)
    == Ok(catalogue.Imported(op: op_a, from: "desk"))
  assert simplifile.read(request.registration.path) == Ok("the session file")
  assert simplifile.is_file(received) == Ok(False)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  let _removed = simplifile.delete_all([directory])
  Nil
}

pub fn a_new_import_replaces_a_stale_file_at_the_sessions_path_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let directory = scratch("import-stale")
  let received = directory <> "/incoming"
  let assert Ok(Nil) = simplifile.write(received, "the session file")
  let request = imported(929, directory, received)

  // An orphan from an earlier attempt that left no row is not the session.
  let assert Ok(Nil) = simplifile.write(request.registration.path, "orphan")
  assert manager.import_session(registry, request)
    == Ok(catalogue.Imported(op: op_a, from: "desk"))
  assert simplifile.read(request.registration.path) == Ok("the session file")
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
  let _removed = simplifile.delete_all([directory])
  Nil
}

// --- delegate sessions (protocol-change/084) ---------------------------------

fn delegate_request(
  spawner: String,
  parent: Int,
  limit: Int,
) -> manager.DelegateRequest {
  let parent_session = registration(parent).id
  manager.DelegateRequest(
    spawner:,
    parent_session:,
    child: "",
    creation: manager.Creation(
      request_key: delegate_key.key(delegate_key.Key(
        spawner,
        parent_session,
        "",
      )),
      workspace: "repo",
      name: "delegate " <> spawner <> " " <> parent_session,
      configuration: "",
      profile: option.Some("cheap"),
      model: option.None,
      executor: "box",
      pool: "",
      agency: agency_limits.empty,
      worktree: option.None,
    ),
    directory: "/delegate-sessions",
    generator: ids.generator(clock.fixed(at: 1_700_000_000_000), seed: parent),
    configuration: "",
    limit:,
    now_ms: 1000 + parent,
  )
}

pub fn a_delegate_session_is_made_once_for_a_pair_and_a_return_finds_it_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 4, fn(record, _) { Ok(record.id) })

  // The first message for a pair creates the session, owned by the registry
  // like any other, and records it under the pair.
  let request = delegate_request("laptop", 940, 2)
  let assert Ok(manager.Delegated(session_id:, status: manager.Opening(_))) =
    manager.delegate_session(registry, request)
    as "the first message creates the session"
  let assert Ok(option.Some(recorded)) =
    catalogue.delegate_for(store, "laptop", request.parent_session)
    as "the pair is recorded"
  assert recorded.session_id == session_id
  assert recorded.last_contact_ms == 1940

  // The session is an ordinary one in every other respect: it has the
  // session-only memory domain and the spawner's profile.
  let assert Ok(view) = manager.get(registry, session_id)
  assert view.registration.profile == option.Some("cheap")
  assert view.registration.executor == "box"
  let assert Ok(selected) = manager.session_domain(registry, session_id)
  assert selected.scope == domain.SessionOnly

  // A return for the same pair finds the same session, and moves the contact
  // time. A second parent of the same spawner gets a session of its own.
  let later = manager.DelegateRequest(..request, now_ms: 9000)
  let assert Ok(manager.Delegated(session_id: again, ..)) =
    manager.delegate_session(registry, later)
  assert again == session_id
  let assert Ok(option.Some(touched)) =
    catalogue.delegate_for(store, "laptop", request.parent_session)
  assert touched.last_contact_ms == 9000
  let assert Ok(manager.Delegated(session_id: other, ..)) =
    manager.delegate_session(registry, delegate_request("laptop", 941, 2))
  assert other != session_id
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

// Roasbeef/loom#1056 feared that a crash between registering a delegate
// session and writing its delegate row lets a resent Spawn create a second
// session. It cannot: the creation's request key is derived from the
// (spawner, parent, child) triple, so the resend finds the registration the
// crashed attempt left and claims the delegate row for that same session id. The
// test builds the pre-crash state by registering the session under the derived
// key without a delegate row, and checks that the resend adds no session.
pub fn a_resend_after_a_crash_before_the_delegate_row_finds_the_session_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 4, fn(record, _) { Ok(record.id) })
  let request = delegate_request("laptop", 950, 2)

  // The crashed attempt registered the session and died before the row.
  let assert Ok(manager.View(registration: crashed, ..)) =
    manager.create_scoped(
      registry,
      request.creation,
      directory: request.directory,
      generator: request.generator,
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "the crashed attempt registered the session"
  assert catalogue.delegate_for(store, "laptop", request.parent_session)
    == Ok(option.None)

  // The crash also lost the registry's live slot. A fresh registry on the same
  // store knows the session only from the catalogue, as a restarted daemon does,
  // so the resend takes the path that prepares a slot rather than the admit path
  // of a registry that still holds one.
  stop(registry)
  let restarted = start(store, 4, fn(record, _) { Ok(record.id) })

  // The resend claims the row for the registration that already exists.
  let assert Ok(manager.Delegated(session_id:, ..)) =
    manager.delegate_session(restarted, request)
    as "the resend finds the session"
  assert session_id == crashed.id
  assert catalogue.delegates_held(store, "laptop") == Ok(1)
  stop(restarted)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_spawner_holds_no_more_delegate_sessions_than_its_limit_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 8, fn(record, _) { Ok(record.id) })
  let assert Ok(manager.Delegated(..)) =
    manager.delegate_session(registry, delegate_request("laptop", 942, 2))
  let assert Ok(manager.Delegated(..)) =
    manager.delegate_session(registry, delegate_request("laptop", 943, 2))

  // A third pair is refused, naming how many the spawner holds, and creates no
  // registration. Another spawner has a cap of its own, and a pair that has a
  // session still finds it at the limit.
  assert manager.delegate_session(registry, delegate_request("laptop", 944, 2))
    == Error(manager.DelegateAtLimit(held: 2))
  assert catalogue.by_request_key(
      store,
      "delegate:laptop:" <> registration(944).id,
    )
    == Error(catalogue.Missing)
  let assert Ok(manager.Delegated(..)) =
    manager.delegate_session(registry, delegate_request("desk", 944, 2))
  let assert Ok(manager.Delegated(..)) =
    manager.delegate_session(registry, delegate_request("laptop", 942, 2))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_delegate_session_is_opened_again_after_the_registry_restarts_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let registry = start(store, 2, fn(record, _) { Ok(record.id) })
  let request = delegate_request("laptop", 945, 2)
  let assert Ok(manager.Delegated(session_id:, status: manager.Opening(first))) =
    manager.delegate_session(registry, request)
  await_status(registry, session_id, manager.Resident(first))
  stop(registry)

  // A new registry knows the session only from the catalogue. The next message
  // for the pair finds it there, creates nothing, and admits it.
  let restarted = start(store, 2, fn(record, _) { Ok(record.id) })
  let assert Ok(manager.Delegated(session_id: found, status: manager.Opening(_))) =
    manager.delegate_session(restarted, request)
  assert found == session_id
  assert catalogue.delegates_held(store, "laptop") == Ok(1)
  stop(restarted)
  assert catalogue.close(store) == Ok(Nil)
}

// A pair's reservation whose first build failed holds no slot. The next message
// for the pair builds the same reservation again under its request key, rather
// than being refused as never created, so a pool that was full for a moment is
// not a final refusal and the child keeps one session (protocol-change/107,
// addendum of 2026-11-17).
pub fn a_reserved_delegate_session_is_built_again_by_the_next_message_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let builds = cell.new(0)
  let registry =
    start(store, 2, fn(record, _) {
      cell.update(builds, fn(count) { count + 1 })

      // The first build finds every executor full; the second finds room.
      case cell.get(builds) {
        1 ->
          Error(
            "no executor accepted the session: e1: the executor already holds 1 scopes that are not cleanly closed",
          )
        _ -> Ok(record.id)
      }
    })
  let request = delegate_request("laptop", 948, 2)
  let assert Ok(manager.Delegated(session_id:, ..)) =
    manager.delegate_session(registry, request)
    as "the first message reserves the session and builds it"
  let failed =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.get(registry, session_id) {
        Ok(manager.View(status: manager.FailedStart(..), ..)) -> poll.Done(Nil)
        Ok(_) -> poll.Retry
        Error(error) -> poll.Fail(string.inspect(error))
      }
    })
  assert failed == poll.Answered(Nil)

  // The next message builds the same reservation, which now opens.
  let assert Ok(manager.Delegated(
    session_id: again,
    status: manager.Opening(operation),
  )) = manager.delegate_session(registry, request)
    as "the next message builds the reservation again"
  assert again == session_id
  await_status(registry, session_id, manager.Resident(operation))
  assert cell.get(builds) == 2
  assert catalogue.delegates_held(store, "laptop") == Ok(1)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_delegate_session_never_moves_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let registry = start(store, 4, fn(record, _) { Ok(record.id) })

  // A session on an executor can move, as the ordinary one beside it shows.
  let ordinary = remote_saved(store, 946)
  let assert Ok(catalogue.Moving(..)) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      ordinary.id,
      to: "laptop",
      op: op_a,
    )

  // The delegate session is on an executor too, and the marker alone refuses
  // it, with a reason that says why.
  let assert Ok(manager.Delegated(session_id:, ..)) =
    manager.delegate_session(registry, delegate_request("laptop", 947, 2))
  let assert Error(manager.AdminNotMovable(reason)) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      session_id,
      to: "laptop",
      op: op_a,
    )
  assert string.contains(reason, "delegate session")
  assert manager.custody(registry, session_id) == Ok(catalogue.Resident)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

/// A local census stays incomplete while the creation's domain is assembling.
///
/// ## Examples
///
/// Confirmation makes the same identity available without another creation.
pub fn local_census_waits_for_a_creation_assembling_its_domain_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let building = process.new_subject()
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) {
          let release = process.new_subject()
          process.send(building, release)
          process.receive_forever(release)
          Ok(domain_service.inert())
        },
        build: fn(record, _, _, _, _) { Ok(record.id) },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "daemon-test",
      limit: 2,
    )
    as "the registry holds its domain builder at a barrier"

  // The session slot waits for this original domain before its builder starts.
  let assert Ok(manager.View(record, manager.Opening(operation))) =
    manager.create_scoped(
      registry,
      manager.Creation(
        "domain-census",
        "/workspace",
        "local",
        "",
        option.None,
        option.None,
        "",
        "",
        agency_limits.empty,
        option.None,
      ),
      directory: "/private/sessions",
      generator: ids.generator(clock.fixed(0), 1500),
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "the local session reserves its domain"
  let assert Ok(release) = process.receive(building, 1000)
    as "the domain is held before any local confirmation"
  let waiting = manager.local_sessions(registry)
  process.send(release, Nil)
  await_status(registry, record.id, manager.Resident(operation))
  let confirmed = manager.local_sessions(registry)

  // A reserved remote session uses the directory's remote publication path,
  // so its domain builder cannot hold up the confirmed local census.
  let assert Ok(manager.View(remote, manager.Opening(remote_operation))) =
    manager.create_scoped(
      registry,
      manager.Creation(
        "remote-census",
        "repo",
        "remote",
        "",
        option.None,
        option.None,
        "box",
        "",
        agency_limits.empty,
        option.None,
      ),
      directory: "/private/sessions",
      generator: ids.generator(clock.fixed(0), 1504),
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "a remote session holds a separate unconfirmed slot"
  let assert Ok(remote_release) = process.receive(building, 1000)
    as "the remote domain is held before confirmation"
  let beside_remote = manager.local_sessions(registry)
  process.send(remote_release, Nil)
  await_status(registry, remote.id, manager.Resident(remote_operation))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)

  assert waiting == Error(manager.Unavailable)
    as "an unfinished local domain cannot complete the coverage census"
  assert confirmed == Ok([record.id])
    as "the original confirmed session becomes discoverable"
  assert beside_remote == Ok([record.id])
    as "an actively assembling remote session does not block local coverage"
}

/// Failed and inactive reservations cannot starve confirmed local coverage.
///
/// ## Examples
///
/// A failed builder may still be draining when the census completes.
pub fn failed_and_inactive_reservations_do_not_block_local_census_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let confirmed = saved(store, 1501)
  let inactive = registration(1502)
  let assert Ok(_) = catalogue.reserve(store, inactive)
    as "an inactive creation retains its unconfirmed metadata"
  let draining = process.new_subject()
  let registry =
    start(store, 1, fn(_, owner) {
      let assert Ok(Nil) =
        custody.publish(owner, custody.Services, fn() {
          let release = process.new_subject()
          process.send(draining, release)
          process.receive_forever(release)
          Ok(Nil)
        })
        as "the failed builder retains cleanup custody"
      Error("fixture assembly refused")
    })

  // A failed creation remains Reserved and owns a Closing slot until its
  // cleanup returns. Neither state promises a future confirmation to await.
  let assert Ok(manager.View(failed, manager.Opening(operation))) =
    manager.create_scoped(
      registry,
      manager.Creation(
        "failed-census",
        "/workspace",
        "failed",
        "",
        option.None,
        option.None,
        "",
        "",
        agency_limits.empty,
        option.None,
      ),
      directory: "/private/sessions",
      generator: ids.generator(clock.fixed(0), 1503),
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "the failing creation has its own original operation"
  let assert Ok(release) = process.receive(draining, 1000)
    as "cleanup is held after the builder has failed"
  let failure = manager.operation(registry, failed.id, operation)
  let census = manager.local_sessions(registry)
  let retained = catalogue.get(store, failed.id)
  process.send(release, Nil)
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)

  assert failure == Error(manager.StartFailed("fixture assembly refused"))
    as "the pending cleanup belongs to the failed builder"
  let assert Ok(catalogue.Registration(state: catalogue.Reserved, ..)) =
    retained
    as "failure does not pretend the creation was confirmed"
  assert census == Ok([confirmed.id])
    as "confirmed locals remain coverable beside failed and inactive reservations"
}

/// A bad later source refuses the whole enumeration through the real registry.
pub fn domain_source_corruption_never_returns_an_authorized_prefix_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let records =
    shared_domain_sessions(store, 3)
    |> list.sort(fn(left, right) { string.compare(left.id, right.id) })
  let assert [first, corrupt, ..] = records as "there are several sources"
  assert catalogue.statement(
      store,
      sql.set_registration_profile("INVALID", corrupt.id),
    )
    == Ok(Nil)
  let enumerated = process.new_subject()
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, sources, _) {
          process.send(enumerated, sources())
          Ok(domain_service.inert())
        },
        build: fn(record, _domain, _services, _, _directory) { Ok(record.id) },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "corrupt-domain-sources",
      limit: 2,
    )
    as "the registry starts with valid opening metadata"
  let assert Ok(manager.Opening(operation)) = manager.open(registry, first.id)
    as "a valid session starts the domain builder"
  assert process.receive(enumerated, 5000)
    == Ok(
      Error(
        string.inspect(catalogue.Invalid(
          "registration profile is not a profile name",
        )),
      ),
    )
  await_status(registry, first.id, manager.Resident(operation))
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn the_registry_records_an_attention_summary_without_opening_the_session_test() {
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let record = saved(store, 871)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })

  // A session whose summary was never made has no pair.
  assert manager.attention_for(registry, [record.id]) == Ok([])

  // The report is a cast, handled in the registry's turn, so the read from
  // this process queues behind it. The session stays saved throughout.
  let summary =
    catalogue.AttentionSummary(
      pending_approvals: 1,
      open_asks: 2,
      open_finds: 0,
      oldest_open_at: option.Some(40),
      updated_at: 50,
    )
  manager.record_attention(registry, record.id, summary)
  assert manager.attention_for(registry, [record.id, "no-such-session"])
    == Ok([#(record.id, summary)])
  let assert Ok(manager.View(status: manager.Saved, ..)) =
    manager.get(registry, record.id)
    as "the summary write does not open the session"

  // A report for a session that is not registered is dropped and breaks nothing.
  manager.record_attention(registry, "no-such-session", summary)
  assert manager.attention_for(registry, [record.id])
    == Ok([#(record.id, summary)])

  // A later report replaces the first.
  let lowered = catalogue.AttentionSummary(..summary, pending_approvals: 0)
  manager.record_attention(registry, record.id, lowered)
  assert manager.attention_for(registry, [record.id])
    == Ok([#(record.id, lowered)])
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}

/// How many attention rows the table holds for `id`, read around
/// `manager.attention_for`, which hides the row of a moved session.
fn attention_rows(store: catalogue.Catalogue, id: String) -> Int {
  let assert Ok(rows) = catalogue.query(store, sql.session_attention(id))
    as "the attention table is read"
  list.length(rows)
}

pub fn a_moved_session_shows_no_saved_attention_and_a_late_report_cannot_restore_it_test() {
  // `manager.attention_for` is the read behind both the home page and the
  // control command `sessions.saved_attention`, which answer for any session
  // the credential holds, a tombstone included.
  let assert Ok(store) = catalogue.open(":memory:") as "catalogue opens"
  let #(owner, _member) = owner_and_member(store)
  let remote = remote_saved(store, 931)

  // The fixture writes to the catalogue before the registry starts, because
  // one connection cannot be driven from two processes at once.
  let resident = saved(store, 932)
  let registry = start(store, 1, fn(record, _) { Ok(record.id) })
  let summary =
    catalogue.AttentionSummary(
      pending_approvals: 2,
      open_asks: 1,
      open_finds: 0,
      oldest_open_at: option.Some(40),
      updated_at: 50,
    )
  manager.record_attention(registry, remote.id, summary)
  let resident_summary =
    catalogue.AttentionSummary(..summary, pending_approvals: 7, updated_at: 51)
  manager.record_attention(registry, resident.id, resident_summary)
  let assert Ok(_) =
    manager.begin_move(
      registry,
      owner,
      "daemon-test",
      remote.id,
      to: "laptop",
      op: op_a,
    )

  // While the move can still be cancelled the row is shown and takes reports.
  assert manager.attention_for(registry, [remote.id])
    == Ok([#(remote.id, summary)])
  let moving = catalogue.AttentionSummary(..summary, pending_approvals: 3)
  manager.record_attention(registry, remote.id, moving)
  assert manager.attention_for(registry, [remote.id])
    == Ok([#(remote.id, moving)])

  // The finished move takes the row, and a report queued before it finished is
  // handled after and stores nothing. The table is counted directly, because
  // the read hides a moved session's row whether or not one is stored.
  assert manager.finish_move(registry, remote.id, op: op_a)
    == Ok(catalogue.Moved(op: op_a, to: "laptop"))
  assert attention_rows(store, remote.id) == 0
  manager.record_attention(registry, remote.id, summary)
  assert manager.attention_for(registry, [remote.id]) == Ok([])
  assert catalogue.attention(store, remote.id) == Ok(option.None)

  // The call above queued behind the report, so the registry has handled it by
  // now, and it saved nothing. Another session's counts come back in the same
  // request that leaves the moved one out.
  assert attention_rows(store, remote.id) == 0
  assert manager.attention_for(registry, [remote.id, resident.id])
    == Ok([#(resident.id, resident_summary)])
  assert manager.attention_for(registry, [resident.id, remote.id])
    == Ok([#(resident.id, resident_summary)])

  // A row written before the move cleared rows is not shown either.
  let #(insert, params) =
    sql.set_session_attention(remote.id, 9, 0, 0, option.None, 9)
  let assert Ok(_) =
    catalogue.query(store, #(insert, params, decode.success(Nil)))
  assert attention_rows(store, remote.id) == 1
  assert manager.attention_for(registry, [remote.id]) == Ok([])
  assert manager.attention_for(registry, [remote.id, resident.id])
    == Ok([#(resident.id, resident_summary)])
  stop(registry)
  assert catalogue.close(store) == Ok(Nil)
}
