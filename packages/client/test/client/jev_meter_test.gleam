import client/jev_meter.{Answered, Malformed, Sample, Unreachable, WithoutKey}
import core/json
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import host/bootstrap

pub fn each_outcome_adds_to_its_own_count_and_to_the_requests_test() {
  let totals =
    [
      Sample(Answered, 40, 120, 3),
      Sample(Answered, 60, 80, 2),
      Sample(Unreachable, 3000, 0, 0),
      Sample(Malformed, 20, 0, 0),
    ]
    |> list.fold(jev_meter.empty(), jev_meter.add)
  assert totals.requests == 4
  assert totals.answered == 2
  assert totals.unreachable == 1
  assert totals.malformed == 1
  assert totals.elapsed_ms == 3120
  assert totals.input_tokens == 200
  assert totals.output_tokens == 5
}

pub fn a_use_with_no_key_is_not_a_request_test() {
  let totals = jev_meter.add(jev_meter.empty(), Sample(WithoutKey, 0, 0, 0))
  assert totals.requests == 0
  assert totals.without_key == 1
  assert totals.elapsed_ms == 0
}

pub fn fallbacks_are_listed_in_reason_order_test() {
  let totals =
    ["unavailable", "low_clarity", "unavailable"]
    |> list.fold(jev_meter.empty(), jev_meter.add_fallback)
  assert jev_meter.fallbacks(totals)
    == [#("low_clarity", 1), #("unavailable", 2)]
  assert dict.size(totals.fallbacks) == 2
}

pub fn the_board_object_carries_every_count_test() {
  let totals =
    jev_meter.add(jev_meter.empty(), Sample(Answered, 40, 120, 3))
    |> jev_meter.add_fallback("low_clarity")
  assert jev_meter.json_of(totals)
    == json.Object([
      #("requests", json.Int(1)),
      #("answered", json.Int(1)),
      #("unreachable", json.Int(0)),
      #("malformed", json.Int(0)),
      #("without_key", json.Int(0)),
      #("elapsed_ms", json.Int(40)),
      #("input_tokens", json.Int(120)),
      #("output_tokens", json.Int(3)),
      #("fallbacks", json.Object([#("low_clarity", json.Int(1))])),
    ])
}

pub fn the_actor_holds_what_it_is_sent_test() {
  let assert Ok(meter) = jev_meter.start()
  jev_meter.record(meter, Sample(Answered, 10, 5, 1))
  jev_meter.fell_back(meter, "refused")
  let assert Some(totals) = jev_meter.read(meter, 1000)
  assert totals.requests == 1
  assert jev_meter.fallbacks(totals) == [#("refused", 1)]
}

pub fn a_dead_meter_is_read_at_once_and_sending_to_it_is_harmless_test() {
  let assert Ok(meter) = jev_meter.start()
  jev_meter.stop(meter)

  // The read has a minute to wait, and a dead meter cannot answer, so the call
  // must come back on the monitor and not on the clock.
  let before = bootstrap.monotonic_time_ms()
  assert jev_meter.read(meter, 60_000) == None
  assert bootstrap.monotonic_time_ms() - before < 5000

  // A count sent to it is dropped and does not raise.
  jev_meter.record(meter, Sample(Answered, 10, 5, 1))
  jev_meter.fell_back(meter, "refused")
  assert jev_meter.read(meter, 100) == None
}
