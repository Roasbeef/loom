//// A session's store arrives with its insights switched off, whatever the
//// sender wrote in it (protocol-change/135, the addendum of 2026-12-03). Each
//// test builds a real session file holding an approved switch, hands it to the
//// registry's import, and reads the file that was placed. Every value is made
//// up and nothing is sent.

import client/daemon/domain as domain_service
import client/daemon/manager
import client/remote/scope
import client/session_insight/control
import client/session_insight/store
import core/clock
import core/ids
import core/register
import core/tx.{SetRegister, Tx}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import host/bootstrap
import session/session
import simplifile
import storage/catalogue
import storage/domain
import storage/storage
import support/insight_routes as routes

const op = "0192f3c1-7b0e-7d2a-9c11-4f5a6b7c8d9e"

pub fn an_arriving_switch_is_turned_off_before_the_file_is_placed_test() {
  // The two tokens a sender could aim at: the move's operation, which it
  // chooses, and the empty token a later abandoned move would leave.
  list.each([#(op, 9301), #("", 9302)], fn(made) {
    let #(custody, seed) = made
    let directory = scratch(seed)
    let received = directory <> "/incoming"
    session_file(received, approved(custody))
    let assert Ok(catalogue_store) = catalogue.open(":memory:")
      as "the catalogue opens"
    let registry = start(catalogue_store)
    let request = imported(seed, directory, received)
    let assert Ok(_) = manager.import_session(registry, request)
      as "the session is imported"

    assert switch_of(request.registration.path)
      == Some(control.Control(control.Off, 3, 5, "an-entry"))
    finish(registry, catalogue_store, directory)
  })
}

pub fn a_repeat_that_finishes_an_import_disarms_the_waiting_copy_test() {
  let directory = scratch(9303)
  let received = directory <> "/incoming"
  session_file(received, approved(op))
  let assert Ok(catalogue_store) = catalogue.open(":memory:")
    as "the catalogue opens"
  let registry = start(catalogue_store)
  let request = imported(9303, directory, received)

  // What a crash between the commit and the rename leaves.
  let assert Ok(_) =
    domain.import_session(
      catalogue_store,
      request.registration,
      request.mapping,
      op:,
      from: "desk",
    )
    as "the row is committed"
  let assert Ok(_) = manager.import_session(registry, request)
    as "the repeat places the file"

  assert switch_of(request.registration.path)
    == Some(control.Control(control.Off, 3, 5, "an-entry"))
  finish(registry, catalogue_store, directory)
}

pub fn a_copy_that_cannot_be_disarmed_is_not_placed_test() {
  let directory = scratch(9304)
  let received = directory <> "/incoming"
  let assert Ok(Nil) = simplifile.write_bits(received, <<0:size(8192)>>)
    as "a long file that is no database"
  let assert Ok(catalogue_store) = catalogue.open(":memory:")
    as "the catalogue opens"
  let registry = start(catalogue_store)
  let request = imported(9304, directory, received)

  let assert Error(manager.AdminFailed(_)) =
    manager.import_session(registry, request)
    as "the import stalls"
  assert simplifile.is_file(request.registration.path) == Ok(False)
  finish(registry, catalogue_store, directory)
}

fn approved(custody: String) -> control.Control {
  control.Control(
    switch: control.Approved(
      recipient: routes.route(routes.catalogue()).recipient,
      custody:,
    ),
    generation: 3,
    lineage: 5,
    leaf: "an-entry",
  )
}

/// A closed session file holding the control cell as a sender wrote it.
fn session_file(path: String, cell: control.Control) -> Nil {
  let assert Ok(#(opened, retire)) =
    session.open_sqlite_owned(
      path:,
      owner: "fixture-sender",
      lease_ttl_ms: 5000,
      clock: clock.from_function(bootstrap.system_time_ms),
    )
    as "the sender's file opens"
  let assert Ok(value) = control.encode(cell) as "the cell encodes"
  let assert Ok(_) =
    storage.commit(
      opened.store,
      Tx(
        writes: [
          SetRegister(
            ns: register.FactCustom,
            key: control.key,
            value: register.value(value),
          ),
        ],
        expected: [],
      ),
    )
    as "the cell is written"
  assert retire() == Ok(Nil)
}

fn switch_of(path: String) -> option.Option(control.Control) {
  let assert Ok(found) =
    scope.with_file(
      path,
      "fixture-reader",
      clock.from_function(bootstrap.system_time_ms),
      fn(opened) {
        case store.control(opened) {
          Ok(found) -> Ok(option.map(found, fn(at) { at.value }))
          Error(_) -> Error("the control cell did not read")
        }
      },
    )
    as "the placed file opens"
  found
}

fn scratch(seed: Int) -> String {
  let assert Ok(here) = simplifile.current_directory() as "the fixture root"
  let directory =
    here
    <> "/build/insight-arrival-"
    <> int.to_string(seed)
    <> "-"
    <> int.to_string(int.random(1_000_000_000))
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "the scratch directory exists"
  directory
}

fn imported(seed: Int, directory: String, received: String) -> manager.Import {
  let #(id, _) =
    ids.mint_session(ids.generator(clock.fixed(at: 1_700_000_000_000), seed:))
  let id = ids.session_id_to_string(id)
  let registration =
    catalogue.Registration(
      id:,
      path: directory <> "/" <> id <> ".db",
      workspace: "repo",
      name: "arrival " <> int.to_string(seed),
      configuration: "",
      created_at: 1_700_000_000_000,
      request_key: "request-" <> int.to_string(seed),
      state: catalogue.Reserved,
      profile: None,
      model: None,
      executor: "box",
      pool: "",
      subtitle: None,
    )

  manager.Import(
    registration:,
    mapping: domain.Domain(
      domain.key(domain.SessionOnly, "repo", id),
      domain.SessionOnly,
      "repo",
      "",
      "/fixture-domains/" <> id <> "/memory.db",
      "/fixture-domains/" <> id <> "/search.db",
    ),
    op:,
    from: "desk",
    received:,
    subtitle: None,
    relay_to: None,
    relayed_at_ms: 0,
  )
}

fn start(store: catalogue.Catalogue) -> manager.Manager(String) {
  let assert Ok(registry) =
    manager.start(
      store,
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, _owner, _directory) {
          Ok(record.id)
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
      epoch: "insight-arrival-test",
      limit: 1,
    )
    as "the registry starts"
  registry
}

fn finish(
  registry: manager.Manager(String),
  store: catalogue.Catalogue,
  directory: String,
) -> Nil {
  let watch = process.monitor(manager.pid(registry))
  manager.shutdown(registry)
  let assert Ok(process.ProcessDown(..)) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(2000)
    as "the registry exits"
  assert catalogue.close(store) == Ok(Nil)
  let _removed = simplifile.delete_all([directory])
  Nil
}
