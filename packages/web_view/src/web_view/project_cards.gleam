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
//// `cards` → `card` → `needs_you` / `to_review`

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/string
import session_view/project_board as board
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
    /// The tickets that wait on the owner, in reading order.
    waiting: List(board.Ticket),
    /// The board the card was counted from, or none when it could not be read.
    board: Option(board.Board),
  )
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

/// One project's card. A board that could not be read counts nothing and is
/// kept as none, so the list can say so rather than call the project clear.
fn card(loaded: Loaded) -> Card {
  // Only a board that was read has tickets to count.
  let #(needing, reviewing, working, waiting) = case loaded.board {
    Some(found) -> #(
      needs_you(found),
      to_review(found),
      list.count(found.tickets, fn(each) { each.stage == board.Working }),
      board.needing(found),
    )
    None -> #(0, 0, 0, [])
  }

  Card(
    id: loaded.id,
    name: projects.title(loaded),
    folder: loaded.workspace,
    needing:,
    reviewing:,
    working:,
    waiting:,
    board: loaded.board,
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
/// an answer, the router's held replies and its proposals. A review is counted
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
