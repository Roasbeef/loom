//// How often one reader may read the Insights feed (protocol-change/135,
//// section 7).
////
//// The four reads of the feed share one allowance for each credential: 12
//// requests in any window of 4,000 ms. A read that has no allowance left is
//// refused before the daemon touches the catalogue, so a client that polls in
//// a loop costs the daemon a map lookup and nothing else. Commands do not
//// spend it.
////
//// This module is the whole of that rule and holds no clock and no process.
//// The caller says what time it is, so the boundary of the window is a plain
//// function of its arguments and a test can place a request at any
//// millisecond. `client/daemon/insight_door` owns the one process that holds a
//// `Book` for the daemon.
////
//// ## Flow
////
//// `admit` → `recent` → `forget_one`
////
//// 1. `admit` keeps, for the named reader, the times of the requests that were
////    admitted within the last window, and drops older ones.
//// 2. With fewer than 12 kept, the request is admitted and its
////    time is kept. Otherwise it is refused and nothing is kept, so a refused
////    request never extends the wait.
//// 3. A book holds at most 1,024 readers. A new reader that does not
////    fit makes room first by forgetting readers whose window has ended, and
////    then, if the book is still full, the reader whose newest admitted
////    request is the oldest (`forget_one`). A reader already in the book is
////    never refused for lack of room.
////
//// ## What the bound protects
////
//// The reader is named by the authenticated credential, so a request cannot
//// invent readers. The bound is still kept, because credentials are minted
//// over the daemon's life (logins, claims) and the book must not grow with
//// them. Each reader costs at most 12 integers.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list

/// The most requests one reader may make in one window.
pub const reads_per_window = 12

/// The length of the window, in milliseconds.
pub const window_ms = 4000

/// The most readers a book remembers.
pub const readers_most = 1024

/// What the allowance says to one request.
pub type Verdict {
  /// The request may go on, and its place is taken.
  Admitted

  /// The reader has used the window's places. Nothing was taken.
  Refused
}

/// The readers' recent requests. Opaque, so the one rule above is the only way
/// to change it.
pub opaque type Book {
  Book(readers: Dict(String, List(Int)))
}

/// A book that remembers nobody.
///
/// ## Examples
///
/// ```gleam
/// assert insight_allowance.size(insight_allowance.new()) == 0
/// ```
pub fn new() -> Book {
  Book(readers: dict.new())
}

/// How many readers the book remembers.
///
/// ## Examples
///
/// ```gleam
/// assert insight_allowance.size(insight_allowance.new()) == 0
/// ```
pub fn size(book: Book) -> Int {
  dict.size(book.readers)
}

/// Asks for one place for `reader` at `now_ms`, and answers the book to keep.
/// The 12th request in a window is admitted and the 13th is refused. A request
/// made `window_ms` after an admitted one no longer counts it, so the window
/// slides with the clock. A time in the future of `now_ms` (the clock went
/// back) is dropped rather than held for as long as the jump.
///
/// ## Examples
///
/// ```gleam
/// let #(_, verdict) = insight_allowance.admit(insight_allowance.new(), "a", 0)
/// assert verdict == insight_allowance.Admitted
/// ```
pub fn admit(book: Book, reader: String, now_ms: Int) -> #(Book, Verdict) {
  // A reader the book does not hold has no recent requests.
  let kept = case dict.get(book.readers, reader) {
    Ok(times) -> recent(times, now_ms)
    Error(Nil) -> []
  }

  // A reader with a place left past the twelfth is admitted. One over its
  // places is refused, and its kept times are the ones that still count, so the
  // entry shrinks as the window slides.
  case list.drop(kept, reads_per_window - 1) {
    [] -> #(remember(book, reader, [now_ms, ..kept]), Admitted)
    [_, ..] -> #(remember(book, reader, kept), Refused)
  }
}

/// Stores `times` for `reader`, making room first when the reader is new and
/// the book is full.
fn remember(book: Book, reader: String, times: List(Int)) -> Book {
  let known = dict.has_key(book.readers, reader)

  // A reader already held, or a book with a place free, needs no room. Only a
  // new reader at the bound makes the book forget one.
  let room = case known || dict.size(book.readers) < readers_most {
    True -> book
    False -> make_room(book, newest_of(times))
  }

  Book(readers: dict.insert(room.readers, reader, times))
}

/// Frees one place: readers whose window has ended go first, and when none has
/// ended the reader whose newest request is the oldest goes.
fn make_room(book: Book, now_ms: Int) -> Book {
  let live =
    dict.filter(book.readers, fn(_, times) { recent(times, now_ms) != [] })

  // Dropping the readers whose window ended is enough when it frees a place.
  // When every reader is live, the one idle longest is forgotten instead.
  case dict.size(live) < readers_most {
    True -> Book(readers: live)
    False -> forget_one(Book(readers: live))
  }
}

/// Forgets the reader whose newest admitted request is the oldest.
fn forget_one(book: Book) -> Book {
  let oldest =
    dict.to_list(book.readers)
    |> list.sort(fn(a, b) { int.compare(newest_of(a.1), newest_of(b.1)) })

  // The list is ordered by each reader's newest request, oldest first.
  case oldest {
    [#(reader, _), ..] -> Book(readers: dict.delete(book.readers, reader))
    [] -> book
  }
}

/// The times that still count at `now_ms`: those less than a window old and
/// not in the future.
fn recent(times: List(Int), now_ms: Int) -> List(Int) {
  list.filter(times, fn(at) { at <= now_ms && now_ms - at < window_ms })
}

/// The newest of some times, or 0 for none.
fn newest_of(times: List(Int)) -> Int {
  list.fold(times, 0, fn(newest, at) {
    case at > newest {
      True -> at
      False -> newest
    }
  })
}
