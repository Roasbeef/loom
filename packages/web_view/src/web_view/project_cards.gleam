//// What the projects list and the rail say about each project
//// (protocol-change/106, the addendum on the project-first home).
////
//// The home page opens on an owner's projects, so each project has to say at a
//// glance what waits on the owner. Both places that say it, the list in the
//// centre and the rail beside it, read the same cards, and the project's own
//// page counts with the same functions, so the three never disagree.
////
//// The module is pure. A card is built from the board the page already holds
//// and nothing else is read for it.
////
//// ## Flow
////
//// `cards` → `card` → `needs_you` / `to_review`, and `by_need` orders the list

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/string
import session_view/project_board as board
import session_view/project_routine
import web_view/projects.{type Loaded}

/// One project as the list and the rail draw it.
pub type Card {
  Card(
    /// The project's id.
    id: String,
    /// The owner's name for the project, or its folder's.
    name: String,
    /// The workspace path.
    folder: String,
    /// Tickets that need an answer, and the router's held replies and
    /// proposals.
    needing: Int,
    /// Tickets whose work waits to be read.
    reviewing: Int,
    /// Tickets being worked on.
    working: Int,
    /// Where the project stands, which is what the list is ordered by.
    standing: Standing,
    /// The ticket that best says why: the oldest that needs an answer, else the
    /// oldest to read, else the newest being worked on.
    lead: Option(board.Ticket),
    /// When the newest ticket of the board was opened, or zero.
    latest_ms: Int,
    /// The board the card was counted from, or none when it could not be read.
    board: Option(board.Board),
  )
}

/// Where a project stands, the most pressing first.
pub type Standing {
  /// Something waits for the owner's word.
  NeedsYou

  /// Finished work waits to be read.
  ForReview

  /// Work is running and nothing waits.
  InWork

  /// Nothing waits and nothing runs.
  Quiet

  /// The board could not be read, so the page cannot say.
  Unread
}

/// A card for each project, ordered by name and then by id, so that a project
/// keeps its place while its work moves.
///
/// ## Examples
///
/// ```gleam
/// assert project_cards.cards([]) == []
/// ```
pub fn cards(held: List(Loaded)) -> List(Card) {
  list.map(held, card) |> list.sort(by_name)
}

/// The cards in the order the list of projects draws them: what needs the owner
/// first, then what waits to be read, what is running and what is quiet, and the
/// most recently opened work first within each.
///
/// ## Examples
///
/// ```gleam
/// assert project_cards.by_need([]) == []
/// ```
pub fn by_need(cards: List(Card)) -> List(Card) {
  list.sort(cards, fn(left, right) {
    order.break_tie(
      in: int.compare(rank(left.standing), rank(right.standing)),
      with: order.break_tie(
        in: int.compare(right.latest_ms, left.latest_ms),
        with: by_name(left, right),
      ),
    )
  })
}

/// A standing's place in the list.
fn rank(standing: Standing) -> Int {
  case standing {
    NeedsYou -> 0
    ForReview -> 1
    InWork -> 2
    Quiet -> 3
    Unread -> 4
  }
}

/// One project's card. A board that could not be read counts nothing and is
/// kept as unread, so the list can say so rather than call the project clear.
fn card(loaded: Loaded) -> Card {
  let card =
    Card(
      id: loaded.id,
      name: projects.title(loaded),
      folder: loaded.workspace,
      needing: 0,
      reviewing: 0,
      working: 0,
      standing: Unread,
      lead: None,
      latest_ms: 0,
      board: loaded.board,
    )

  // Only a board that was read has tickets to count.
  case loaded.board {
    Some(found) -> counted(card, found)
    None -> card
  }
}

/// A card filled from its board.
fn counted(card: Card, found: board.Board) -> Card {
  let answering =
    list.filter(board.needing(found), fn(each) { !is_review(each.stage) })
  let reading =
    list.filter(board.needing(found), fn(each) { is_review(each.stage) })
  let running =
    list.filter(found.tickets, fn(each) { each.stage == board.Working })
  let needing = needs_you(found)

  // The most pressing thing on the board is where the project stands.
  let standing = case needing, reading, running {
    0, [], [] -> Quiet
    0, [], _ -> InWork
    0, _, _ -> ForReview
    _, _, _ -> NeedsYou
  }

  // The line under the name speaks of the ticket that standing is about.
  let lead = case standing {
    NeedsYou -> oldest(answering)
    ForReview -> oldest(reading)
    InWork -> newest(running)
    Quiet | Unread -> None
  }

  Card(
    ..card,
    needing:,
    reviewing: list.length(reading),
    working: list.length(running),
    standing:,
    lead:,
    latest_ms: list.fold(found.tickets, 0, fn(most, each) {
      int.max(most, option.unwrap(each.opened_ms, 0))
    }),
  )
}

/// The ticket that has waited longest.
fn oldest(tickets: List(board.Ticket)) -> Option(board.Ticket) {
  list.sort(tickets, by_opened) |> list.first |> option.from_result
}

/// The ticket opened last.
fn newest(tickets: List(board.Ticket)) -> Option(board.Ticket) {
  list.sort(tickets, by_opened) |> list.last |> option.from_result
}

/// Orders tickets by when they were opened, one with no time first.
fn by_opened(left: board.Ticket, right: board.Ticket) -> Order {
  int.compare(
    option.unwrap(left.opened_ms, 0),
    option.unwrap(right.opened_ms, 0),
  )
}

/// Orders cards by name without regard to case, and by id between two of the
/// same name, so the order is total.
fn by_name(left: Card, right: Card) -> Order {
  order.break_tie(
    in: string.compare(
      string.lowercase(left.name),
      string.lowercase(right.name),
    ),
    with: string.compare(left.id, right.id),
  )
}

/// How many things on a board wait for the owner's word: the tickets that need
/// an answer, the router's held replies, its proposals, and the routines that wait
/// or have stopped. A review is counted
/// apart, as the inbox counts it.
///
/// ## Examples
///
/// ```gleam
/// // project_cards.needs_you(board)
/// ```
pub fn needs_you(found: board.Board) -> Int {
  list.length(board.needing(found))
  - to_review(found)
  + list.length(found.held)
  + list.length(found.proposals)
  + list.length(project_routine.waits(found.routines))
}

/// How many tickets on a board wait to be read.
///
/// ## Examples
///
/// ```gleam
/// // project_cards.to_review(board)
/// ```
pub fn to_review(found: board.Board) -> Int {
  list.count(board.needing(found), fn(each) { is_review(each.stage) })
}

/// Whether a stage's next move is for the owner to look at finished work.
///
/// ## Examples
///
/// ```gleam
/// assert project_cards.is_review(board.PersonReview)
/// ```
pub fn is_review(stage: board.Stage) -> Bool {
  case stage {
    board.PersonReview | board.PersonCheck -> True
    board.PersonDelivery
    | board.PersonAnswer
    | board.PersonBlocked
    | board.PersonFailed
    | board.Queued
    | board.Idle
    | board.Working
    | board.Ended(_)
    | board.UnknownStage(_) -> False
  }
}
