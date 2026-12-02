//// The allowance of Insights reads at its boundaries
//// (protocol-change/135, section 7, test 33). The clock is an argument, so
//// every case places a request at an exact millisecond.

import client/daemon/insight_allowance.{Admitted, Refused}
import gleam/int
import gleam/list

/// Asks for `count` places at `now_ms`, answering the last verdict and the book.
fn ask(book, reader, now_ms, count) {
  list.fold(counting(1, count), #(book, Admitted), fn(state, _) {
    insight_allowance.admit(state.0, reader, now_ms)
  })
}

pub fn the_twelfth_request_passes_and_the_thirteenth_is_refused_test() {
  let #(book, twelfth) = ask(insight_allowance.new(), "a", 1000, 12)
  assert twelfth == Admitted

  let #(_, thirteenth) = insight_allowance.admit(book, "a", 1000)
  assert thirteenth == Refused
}

pub fn requests_spread_over_the_window_count_together_test() {
  // Twelve requests, one every 300 ms, fill the window at 3,300 ms.
  let book =
    list.fold(counting(0, 11), insight_allowance.new(), fn(book, n) {
      let #(next, verdict) = insight_allowance.admit(book, "a", n * 300)
      assert verdict == Admitted
      next
    })

  let #(_, verdict) = insight_allowance.admit(book, "a", 3999)
  assert verdict == Refused
}

pub fn the_window_slides_one_request_at_a_time_test() {
  // Twelve at 0 and one more at 3,999 ms is refused; at 4,000 ms the first
  // twelve are a whole window old and all twelve places are free again.
  let #(book, _) = ask(insight_allowance.new(), "a", 0, 12)
  let #(book, early) = insight_allowance.admit(book, "a", 3999)
  assert early == Refused

  let #(book, late) = insight_allowance.admit(book, "a", 4000)
  assert late == Admitted

  // The refused request at 3,999 ms took no place, so eleven are left.
  let #(book, rest) = ask(book, "a", 4000, 11)
  assert rest == Admitted
  let #(_, over) = insight_allowance.admit(book, "a", 4000)
  assert over == Refused
}

pub fn a_refused_request_does_not_extend_the_wait_test() {
  let #(book, _) = ask(insight_allowance.new(), "a", 0, 12)

  // Pounding the daemon while refused changes nothing: at 4,000 ms the places
  // are back.
  let #(book, _) = ask(book, "a", 3000, 50)
  let #(_, verdict) = insight_allowance.admit(book, "a", 4000)
  assert verdict == Admitted
}

pub fn one_readers_burst_never_limits_another_test() {
  let #(book, _) = ask(insight_allowance.new(), "busy", 0, 40)
  let #(book, verdict) = insight_allowance.admit(book, "quiet", 1)
  assert verdict == Admitted

  let #(_, busy) = insight_allowance.admit(book, "busy", 1)
  assert busy == Refused
}

pub fn a_clock_that_goes_back_does_not_hold_a_reader_test() {
  // Twelve places taken "in the future" are dropped, not honoured.
  let #(book, _) = ask(insight_allowance.new(), "a", 1_000_000, 12)
  let #(_, verdict) = insight_allowance.admit(book, "a", 5)
  assert verdict == Admitted
}

pub fn the_book_remembers_a_bounded_number_of_readers_test() {
  let flooded =
    list.fold(
      counting(1, 3 * insight_allowance.readers_most),
      insight_allowance.new(),
      fn(book, n) {
        let #(next, verdict) =
          insight_allowance.admit(book, "forged-" <> int.to_string(n), n)
        assert verdict == Admitted
        next
      },
    )

  assert insight_allowance.size(flooded) <= insight_allowance.readers_most
}

pub fn a_full_book_never_refuses_a_reader_it_holds_test() {
  // The book is full of readers who each took one place in the same window.
  let full =
    list.fold(
      counting(1, insight_allowance.readers_most),
      insight_allowance.new(),
      fn(book, n) {
        insight_allowance.admit(book, "r-" <> int.to_string(n), 100).0
      },
    )
  assert insight_allowance.size(full) == insight_allowance.readers_most

  // A holder is admitted, and the newcomer is admitted by forgetting one.
  let #(full, held) = insight_allowance.admit(full, "r-1", 200)
  assert held == Admitted
  let #(full, newcomer) = insight_allowance.admit(full, "newcomer", 200)
  assert newcomer == Admitted
  assert insight_allowance.size(full) == insight_allowance.readers_most
}

pub fn readers_whose_window_ended_are_forgotten_before_live_ones_test() {
  let old =
    list.fold(
      counting(1, insight_allowance.readers_most),
      insight_allowance.new(),
      fn(book, n) {
        insight_allowance.admit(book, "old-" <> int.to_string(n), 0).0
      },
    )

  // A reader at 10,000 ms makes room by dropping ended windows, so a holder
  // of a live window is never the one evicted while ended ones exist.
  let #(book, _) = insight_allowance.admit(old, "fresh", 10_000)
  assert insight_allowance.size(book) == 1
}

/// The integers from `first` to `last`, both included.
fn counting(first: Int, last: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, last - first + 1), fn(_, at) { first + at })
}

pub fn a_full_book_forgets_the_reader_idle_longest_test() {
  // Every reader made one request between 3 and 99 ms, except two: r-1 made eleven at 1 ms and
  // one at 200 ms, and r-2 made twelve at 2 ms.
  let book =
    list.fold(
      counting(3, insight_allowance.readers_most),
      insight_allowance.new(),
      fn(book, n) {
        insight_allowance.admit(book, "r-" <> int.to_string(n), 3 + n % 97).0
      },
    )
  let #(book, _) = ask(book, "r-2", 2, 12)
  let #(book, _) = ask(book, "r-1", 1, 11)
  let #(book, touched) = insight_allowance.admit(book, "r-1", 200)
  assert touched == Admitted
  assert insight_allowance.size(book) == insight_allowance.readers_most

  // The newcomer takes a place by forgetting r-2, whose newest request is the
  // oldest. r-1, touched at 200 ms, is kept and is still limited.
  let #(book, newcomer) = insight_allowance.admit(book, "newcomer", 300)
  assert newcomer == Admitted
  let #(book, kept) = insight_allowance.admit(book, "r-1", 300)
  assert kept == Refused

  // r-2 was forgotten, so it starts again.
  let #(_, forgotten) = insight_allowance.admit(book, "r-2", 300)
  assert forgotten == Admitted
}
