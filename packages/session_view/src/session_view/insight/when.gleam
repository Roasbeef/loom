//// Time words for rendered records, in UTC and without a clock.
////
//// A rendered record shows when it happened so the model can order events and
//// a reader can find them. The words are computed from the record's stored
//// time and nothing else, so rendering the same record twice gives the same
//// line. The zone is UTC because the pure code knows no zone. A host that
//// shows local time converts from the stored milliseconds.

import gleam/int
import gleam/list
import gleam/string

/// The date and minute of a Unix-millisecond time, such as `Nov 30 14:20`.
/// A negative time reads as the epoch.
///
/// ## Examples
///
/// ```gleam
/// assert when.words(0) == "Jan 01 00:00"
/// ```
///
/// ```gleam
/// assert when.words(1_796_049_600_000) == "Nov 30 14:40"
/// ```
pub fn words(ms: Int) -> String {
  let ms = int.max(ms, 0)
  let days = ms / 86_400_000
  let minute_of_day = { ms % 86_400_000 } / 60_000
  let #(month, day) = month_and_day(days)

  month_name(month)
  <> " "
  <> pad(day)
  <> " "
  <> pad(minute_of_day / 60)
  <> ":"
  <> pad(minute_of_day % 60)
}

/// Two digits, zero-padded.
fn pad(n: Int) -> String {
  string.pad_start(int.to_string(n), 2, "0")
}

/// The month (1 to 12) and day of the month for a count of days since the
/// epoch, by the civil-calendar algorithm of Howard Hinnant.
fn month_and_day(days: Int) -> #(Int, Int) {
  let z = days + 719_468
  let era = z / 146_097
  let day_of_era = z - era * 146_097
  let year_of_era =
    {
      day_of_era
      - day_of_era
      / 1460
      + day_of_era
      / 36_524
      - day_of_era
      / 146_096
    }
    / 365
  let day_of_year =
    day_of_era - { 365 * year_of_era + year_of_era / 4 - year_of_era / 100 }
  let shifted = { 5 * day_of_year + 2 } / 153
  let day = day_of_year - { 153 * shifted + 2 } / 5 + 1

  // The year starts in March in this algorithm, so January and February are the high months.
  case shifted < 10 {
    True -> #(shifted + 3, day)
    False -> #(shifted - 9, day)
  }
}

/// The three-letter name of a month.
fn month_name(month: Int) -> String {
  let names = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
    "Dec",
  ]

  // A month outside 1 to 12 cannot occur, and reads as unknown.
  case list.drop(names, month - 1) {
    [name, ..] -> name
    [] -> "???"
  }
}
