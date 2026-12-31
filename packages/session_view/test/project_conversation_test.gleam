//// A project's conversation as a client holds it (protocol-change/139): the pages
//// decode totally, and joining them never leaves a hole or a doubled entry.

import core/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/project_board
import session_view/project_conversation as conversation
import session_view/project_reactions

fn answer(seq: Int) -> conversation.Entry {
  conversation.Answer(
    seq:,
    at_ms: None,
    trigger: "t",
    text: "answer",
    extent: conversation.Whole,
    marks: [],
  )
}

fn page(seqs: List(Int), earlier: Option(Int)) -> conversation.Conversation {
  conversation.Conversation(entries: list.map(seqs, answer), earlier:)
}

fn seqs(held: conversation.Conversation) -> List(Int) {
  list.map(held.entries, fn(each) { each.seq })
}

pub fn the_three_kinds_of_entry_decode_test() {
  let document =
    json.Object([
      #("next", json.Int(3)),
      #(
        "entries",
        json.Array([
          json.Object([
            #("seq", json.Int(3)),
            #("at_ms", json.Int(1000)),
            #("kind", json.String("post")),
            #("trigger", json.String("r-3")),
            #("text", json.String("fix\u{1b}[2J the sweep\nplease")),
            #("truncated", json.Bool(True)),
            #("outcome", json.String("ticket")),
            #("ticket", json.String("t-r-3")),
          ]),
          json.Object([
            #("seq", json.Int(4)),
            #("kind", json.String("answer")),
            #("trigger", json.String("r-3")),
            #("text", json.String("on it")),
          ]),
          json.Object([
            #("seq", json.Int(5)),
            #("kind", json.String("ticket")),
            #("ticket", json.String("t-r-3")),
            #("title", json.String("Fix the sweep")),
            #("change", json.String("needs_person")),
            #("stage", json.String("person/review")),
          ]),
          json.Object([#("seq", json.Int(6)), #("kind", json.String("new"))]),
          json.Object([#("kind", json.String("post"))]),
        ]),
      ),
    ])

  let assert Ok(conversation.Conversation(
    entries: [post, reply, change],
    earlier: Some(3),
  )) = conversation.decode(document)
    as "a kind from a newer daemon and an entry with no line are left out"

  let assert conversation.Post(
    text:,
    extent: conversation.Cut,
    outcome: conversation.Ticketed,
    ticket: Some("t-r-3"),
    at_ms: Some(1000),
    ..,
  ) = post
    as "the post carries what became of it"

  // The text keeps its lines and loses what could move the cursor.
  assert string.contains(text, "\nplease")
  assert !string.contains(text, "\u{1b}")

  let assert conversation.Answer(
    text: "on it",
    extent: conversation.Whole,
    at_ms: None,
    ..,
  ) = reply
    as "an answer with no time is still an answer"
  let assert conversation.Ticket(
    change: conversation.NeedsPerson,
    stage: project_board.PersonReview,
    title: "Fix the sweep",
    ..,
  ) = change
    as "the change names the stage"
}

pub fn a_body_that_is_not_a_conversation_is_refused_test() {
  assert conversation.decode(json.Null)
    == Error("the conversation was not an object")
  assert conversation.decode(json.Object([]))
    == Error("the conversation had no entries")
}

pub fn a_fresh_page_replaces_what_it_covers_and_keeps_what_is_above_test() {
  // The person had scrolled up to line 1, and the newest page starts at 5.
  let held = page([1, 3, 5, 6], None)
  let joined = conversation.refreshed(held, page([5, 6, 7], Some(5)))

  assert seqs(joined) == [1, 3, 5, 6, 7]
  assert joined.earlier == None
}

// Nothing held is in the page, so what arrived between the two is unknown.
pub fn a_page_that_does_not_reach_what_is_held_starts_over_test() {
  let fresh = page([20, 21], Some(20))
  assert conversation.refreshed(page([1, 3], None), fresh) == fresh
}

pub fn a_page_with_the_start_of_the_conversation_is_all_of_it_test() {
  let fresh = page([1, 3], None)
  assert conversation.refreshed(page([1], None), fresh) == fresh
}

pub fn an_older_page_goes_above_and_a_late_one_is_dropped_test() {
  let held = page([5, 6], Some(5))
  let older = page([1, 3], None)

  assert seqs(conversation.extended(held, 5, older)) == [1, 3, 5, 6]
  assert conversation.extended(held, 5, older).earlier == None

  // This page was asked for before the conversation was read afresh.
  assert conversation.extended(held, 4, older) == held
}

pub fn the_outcomes_and_changes_have_words_test() {
  let words = fn(outcome) { conversation.outcome_words(outcome, Some("t-1")) }
  assert words(conversation.Answered) == None
  assert words(conversation.Stopped) == Some("stopped t-1")
  assert words(conversation.Asked) == Some("the router asked you about this")
  assert words(conversation.UnknownOutcome("merged")) == Some("merged")
  assert conversation.outcome_words(conversation.Ticketed, None)
    == Some("work on a ticket")
  assert string.starts_with(
    conversation.change_words(
      conversation.UnknownChange("paused"),
      project_board.PersonReview,
    ),
    "paused: ",
  )
}

pub fn a_message_of_the_routers_decodes_test() {
  let row = fn(open) {
    json.Object([
      #("seq", json.Int(7)),
      #("kind", json.String("message")),
      #("text", json.String("Ship it?")),
      #("title", json.String("Fix the\nsweep")),
      #("asks", json.Bool(True)),
      #("open", json.Bool(open)),
      #("options", json.Array([json.String("Yes"), json.Int(3)])),
    ])
  }
  let document =
    json.Object([#("entries", json.Array([row(True), row(False)]))])
  let assert Ok(conversation.Conversation(entries: [open, answered], ..)) =
    conversation.decode(document)
    as "both messages decode"
  let assert conversation.Message(
    text: "Ship it?",
    want: conversation.AnAnswer,
    options: ["Yes"],
    about: Some(title),
    ..,
  ) = open
    as "an option that is no text is left out"
  assert !string.contains(title, "\n")
  let assert conversation.Message(want: conversation.NoLonger, ..) = answered
    as "the owner has answered this one"
}

pub fn an_entry_carries_its_marks_and_takes_the_owners_press_test() {
  let assert Ok(page) =
    conversation.decode(
      json.Object([
        #(
          "entries",
          json.Array([
            json.Object([
              #("kind", json.String("post")),
              #("seq", json.Int(4)),
              #("text", json.String("go")),
              #(
                "reactions",
                json.Array([
                  json.Object([
                    #("emoji", json.String("👀")),
                    #("by", json.Array([json.String("router")])),
                  ]),
                  json.String("not a mark"),
                ]),
              ),
            ]),
          ]),
        ),
      ]),
    )
  let assert [conversation.Post(marks: held, ..)] = page.entries
  assert held == [project_reactions.Mark("👀", ["router"])]

  let added =
    conversation.reacted(page, 4, "👀", project_reactions.Add)
    |> conversation.reacted(4, "👍", project_reactions.Add)
  let assert [conversation.Post(marks: both, ..)] = added.entries
  assert both
    == [
      project_reactions.Mark("👀", ["router", "owner"]),
      project_reactions.Mark("👍", ["owner"]),
    ]

  let back =
    conversation.reacted(added, 4, "👍", project_reactions.Remove)
    |> conversation.reacted(4, "👀", project_reactions.Remove)
  assert back == page

  // A line the page does not hold changes nothing.
  assert conversation.reacted(page, 9, "👍", project_reactions.Add) == page
  assert project_reactions.reactors(["owner", "router", "t-1", "t-2"], fn(id) {
      case id {
        "t-1" -> Ok("Tidy")
        _ -> Error(Nil)
      }
    })
    == "You, Router, Tidy, a thread"
}

// The heart is two code points, the second a selector that text hygiene removes,
// so a mark is checked and not cleaned.
pub fn a_mark_keeps_the_selector_and_a_word_is_no_mark_test() {
  let row = fn(emoji) {
    json.Object([
      #("emoji", json.String(emoji)),
      #("by", json.Array([json.String("owner")])),
    ])
  }

  assert project_reactions.decode([
      #(
        "reactions",
        json.Array([row("❤️"), row("👨\u{200d}👩"), row("no"), row("\u{202e}")]),
      ),
    ])
    == [
      project_reactions.Mark("❤️", ["owner"]),
      project_reactions.Mark("👨\u{200d}👩", ["owner"]),
    ]
}
