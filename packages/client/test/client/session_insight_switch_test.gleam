//// Tests for `client/session_insight/switch`: the checks a press of the
//// owner's switch makes before anything is stored (protocol-change/135,
//// sections 7 and 9). The store is real; the daemon and catalogue are made up.

import client/session_insight/control
import client/session_insight/host
import client/session_insight/store
import client/session_insight/switch
import gleam/erlang/process
import gleam/option.{None, Some}
import support/insight_rig as rig
import support/insight_routes as routes

fn deps(r: rig.Rig, catalogue, host) -> switch.Deps {
  switch.Deps(
    session: r.session,
    writer: rig.writer(r),
    catalogue:,
    host:,
    pressed: fn() { Nil },
  )
}

fn switched(r: rig.Rig) -> option.Option(control.Switch) {
  let assert Ok(found) = store.control(r.session) as "the control reads"
  option.map(found, fn(at) { at.value.switch })
}

pub fn a_press_with_the_current_recipient_approves_it_test() {
  let r = rig.open()
  let host = routes.daemon(process.new_subject())
  let recipient = routes.route(routes.catalogue()).recipient
  let press = deps(r, routes.catalogue(), Some(host))

  assert switch.apply(press, switch.TurnOn(recipient)) == Ok(Nil)
  assert switched(r) == Some(control.Approved(recipient, ""))

  // Off needs neither a route nor a daemon.
  let bare = deps(r, routes.unrouted_catalogue(), None)
  assert switch.apply(bare, switch.TurnOff) == Ok(Nil)
  assert switched(r) == Some(control.Off)
  rig.close(r)
}

pub fn a_press_that_cannot_be_checked_stores_nothing_test() {
  let r = rig.open()
  let host = routes.daemon(process.new_subject())
  let recipient = routes.route(routes.catalogue()).recipient

  // No daemon, no route, a changed route and a moved session each refuse.
  assert switch.apply(
      deps(r, routes.catalogue(), None),
      switch.TurnOn(recipient),
    )
    == Error(switch.Unavailable)
  assert switch.apply(
      deps(r, routes.unrouted_catalogue(), Some(host)),
      switch.TurnOn(recipient),
    )
    == Error(switch.NoRoute)
  let current = routes.route(routes.moved_catalogue())
  let assert Error(switch.RouteChanged(current: named, words: _)) =
    switch.apply(
      deps(r, routes.moved_catalogue(), Some(host)),
      switch.TurnOn(recipient),
    )
    as "a stale recipient is refused"
  assert named == current.recipient
  let gone = host.Host(..host, custody: fn() { Error(Nil) })
  assert switch.apply(
      deps(r, routes.catalogue(), Some(gone)),
      switch.TurnOn(recipient),
    )
    == Error(switch.MovedAway)
  assert switched(r) == None
  rig.close(r)
}

pub fn off_for_a_session_never_switched_writes_nothing_test() {
  let r = rig.open()
  assert switch.apply(deps(r, routes.catalogue(), None), switch.TurnOff)
    == Ok(Nil)
  let assert Ok(cells) = store.cells(r.session) as "the cells read"
  assert cells.control == None
  assert cells.progress == None
  rig.close(r)
}
