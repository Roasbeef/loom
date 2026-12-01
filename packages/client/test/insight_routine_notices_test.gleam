//// The routine notices that session insights leaves out of what a model reads
//// must be the ones their producers write. `session_view` cannot import
//// `client`, so it holds their openings as text
//// (`session_view/insight/record.routine_notices`). This test builds a real
//// notice from each producer and checks that it is read as an injection and
//// that it begins with one of the listed openings, so a reworded producer fails
//// here and not silently in a request that then sends standing configuration
//// to the model.

import client/notice
import client/rules
import client/schedule
import gleam/list
import gleam/string
import session_view/insight/record

fn a_scheduled_heartbeat() -> String {
  schedule.injection(
    schedule.Schedule(
      name: "pulse",
      target: "main",
      owner: schedule.OperatorOwned,
      timing: schedule.Interval(
        seconds: 60,
        expiry: schedule.Expiry(max_fires: 3, expires_after_s: 600),
      ),
      wake: schedule.SteersOnly,
      body: "check the build",
    ),
    schedule.OnTime,
    schedule.OperatorConfigured,
  )
}

fn an_idle_heartbeat() -> String {
  notice.heartbeat_text(600_000, ["job 1: make"])
}

fn a_triggered_rule() -> String {
  rules.injection(rules.Rule(
    name: "schema-gate",
    triggers: ["ALTER TABLE"],
    body: "Run the migration check.",
  ))
}

pub fn every_producers_notice_is_read_as_an_injection_test() {
  list.each(
    [a_scheduled_heartbeat(), an_idle_heartbeat(), a_triggered_rule()],
    fn(text) {
      assert record.frame_of_text(text) == record.InjectedFrame
    },
  )
}

pub fn every_producers_notice_begins_with_a_listed_opening_test() {
  list.each(
    [a_scheduled_heartbeat(), an_idle_heartbeat(), a_triggered_rule()],
    fn(text) {
      assert list.any(record.routine_notices, string.starts_with(text, _))
    },
  )
}

pub fn every_listed_opening_is_one_a_producer_writes_test() {
  let produced = [
    a_scheduled_heartbeat(),
    an_idle_heartbeat(),
    a_triggered_rule(),
  ]

  list.each(record.routine_notices, fn(opening) {
    assert list.any(produced, string.starts_with(_, opening))
  })
}
