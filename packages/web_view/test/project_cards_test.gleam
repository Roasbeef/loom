//// What the projects list and the rail say about each project.

import gleam/list
import gleam/option.{None}
import web_view/project_cards
import web_view/projects

fn loaded(id: String, name: String, workspace: String) -> projects.Loaded {
  projects.Loaded(id:, workspace:, name:, router_session: "r", board: None)
}

// A project is called by the owner's name for it, or by its folder when it has
// none, and the list is ordered by what it is called.
pub fn cards_are_named_and_ordered_by_name_test() {
  let cards =
    project_cards.cards([
      loaded("p1", "", "/src/zebra"),
      loaded("p2", "Loom web", "/src/loom"),
      loaded("p3", "", "/src/alpha/"),
    ])

  assert list.map(cards, fn(each) { each.name })
    == ["alpha", "Loom web", "zebra"]
}

// A board that could not be read counts nothing and is kept, so the project does
// not drop off the list.
pub fn an_unread_board_still_makes_a_card_test() {
  let assert [card] = project_cards.cards([loaded("p1", "", "/src/loom")])
    as "one card"

  assert card.needing == 0
  assert card.board == None
}

// What needs the owner leads, then what waits to be read, what runs, and what is
// quiet, whatever the names say.
pub fn the_list_is_ordered_by_need_test() {
  let card = fn(id, standing) {
    let assert [made] = project_cards.cards([loaded(id, id, "/src")])
      as "one card"

    project_cards.Card(..made, standing:)
  }
  let ordered =
    project_cards.by_need([
      card("a", project_cards.Quiet),
      card("b", project_cards.InWork),
      card("c", project_cards.NeedsYou),
      card("d", project_cards.ForReview),
    ])

  assert list.map(ordered, fn(each) { each.id }) == ["c", "d", "b", "a"]
}
