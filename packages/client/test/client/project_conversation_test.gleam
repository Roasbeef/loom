//// Pages of a project's conversation: what an entry says of a post, which
//// changes of a ticket are entries, and that the pages of a long one hold every
//// entry once and fit a reply frame.

import client/project_conversation.{type Said, Changed, Replied, Wrote}
import core/json.{type JsonValue}
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import project/engine
import project/event.{type Event}
import project/model
import project/queue
import project/state.{type State}

fn config() -> state.Config {
  state.Config(
    project: model.ProjectId("p1"),
    workspace: "/work/repo",
    max_workers: 2,
    queue_limit: 100,
    attention_limit: 5,
    policy_version: "v1",
  )
}

fn arrived(id: String, thread: String, sender: model.Sender) -> Event {
  event.TriggerArrived(
    model.Trigger(
      id: model.TriggerId(id),
      source: model.SourceId("composer"),
      thread: model.ThreadId(thread),
      actor: model.ActorId("someone"),
      inputs: model.Inputs(sender, model.Addressed, None, model.AnswersWithheld),
      generation: 0,
      at_ms: 5,
    ),
    model.ActorId("loom"),
  )
}

fn accepted(id: String) -> Event {
  event.Routed(
    model.Routing(
      trigger: model.TriggerId(id),
      kind: model.Accept(model.title("work on " <> id)),
      holds: [],
      related: [],
      prior_hand_back: None,
      agent: None,
    ),
    None,
  )
}

fn ran(events: List(Event)) -> State {
  let assert Ok(current) = engine.replay(config(), events)
    as "the engine takes the events"
  current
}

// Every page of a conversation, newest page first, by following `next`.
fn pages(
  current: State,
  said: List(Said),
  lines: dict.Dict(String, Int),
  text: String,
  before: Option(Int),
) -> List(List(JsonValue)) {
  let page =
    project_conversation.page(
      current,
      said,
      dict.get(lines, _),
      fn(_) { text },
      fn(_) { [] },
      before,
    )
  case page.next {
    None -> [page.entries]
    Some(_) -> [page.entries, ..pages(current, said, lines, text, page.next)]
  }
}

fn field(entry: JsonValue, key: String) -> JsonValue {
  let assert json.Object(fields) = entry as "an entry is an object"
  let assert Ok(found) = list.key_find(fields, key) as "the entry has the field"
  found
}

fn seqs(entries: List(JsonValue)) -> List(Int) {
  list.map(entries, fn(entry) {
    let assert json.Int(seq) = field(entry, "seq") as "the line is a number"
    seq
  })
}

fn numbers(last: Int) -> List(Int) {
  int.range(from: last, to: 0, with: [], run: fn(all, n) { [n, ..all] })
}

pub fn the_pages_hold_every_entry_once_and_fit_a_frame_test() {
  // A hundred and thirty posts, every third one replied to, at two texts: a
  // short one, where the count ends a page, and one of a thousand line breaks,
  // where the bytes do.
  let ids = list.map(numbers(130), fn(n) { "r-" <> int.to_string(n) })
  let current = ran(list.map(ids, fn(id) { arrived(id, id, model.Owner) }))
  let lines =
    list.index_map(ids, fn(id, index) { #(id, index * 2 + 1) })
    |> dict.from_list
  let said =
    list.index_map(ids, fn(id, index) { #(id, index) })
    |> list.filter(fn(pair) { pair.1 % 3 == 0 })
    |> list.map(fn(pair) {
      Replied(pair.1 * 2 + 2, 5, pair.0, "ok", event.Tells)
    })
  let expected =
    list.append(dict.values(lines), list.map(said, fn(each) { each.seq }))
    |> list.sort(int.compare)

  list.each(["short", string.repeat("a\n", 1000)], fn(text) {
    let read = pages(current, said, lines, text, None)
    assert list.length(read) > 3
    assert read |> list.reverse |> list.flatten |> seqs == expected
    list.each(read, fn(entries) {
      assert list.length(entries) <= project_conversation.page_entries
      assert string.byte_size(json.to_string(json.Array(entries)))
        <= project_conversation.page_bytes + 2
    })
  })
}

// The longest post the daemon takes is 32,768 bytes, and a control character
// encodes to six. It is cut and says so, and the page is still one frame.
pub fn a_post_too_long_for_a_page_is_cut_and_says_so_test() {
  let current = ran([arrived("r-1", "r-1", model.Owner)])
  let lines = dict.from_list([#("r-1", 1)])
  let read = fn(text) {
    let assert [[entry]] = pages(current, [], lines, text, None)
      as "one page holds the post"
    entry
  }
  let whole = string.repeat("a", 32_768)
  assert field(read(whole), "text") == json.String(whole)
  assert field(read(whole), "truncated") == json.Bool(False)

  let cut = read(string.repeat("\u{0001}", 32_768))
  assert field(cut, "truncated") == json.Bool(True)
  assert string.byte_size(json.to_string(cut))
    <= project_conversation.page_bytes
}

// A person's message from elsewhere, and the owner's turn in a worker's own
// session, are not posts to the project.
pub fn only_the_owners_posts_to_the_project_are_posts_test() {
  let current =
    ran([
      arrived("r-1", "r-1", model.Owner),
      arrived("gh-1", "gh-1", model.Person),
      arrived("h-1", "r-1", model.Owner),
    ])
  let lines = dict.from_list([#("r-1", 1), #("gh-1", 2), #("h-1", 3)])
  assert pages(current, [], lines, "", None) |> list.flatten |> seqs == [1]
  assert project_conversation.reply(current, 4, 0, "r-1", "answer", "yes")
    == [Replied(4, 0, "r-1", "yes", event.Tells)]
  assert project_conversation.reply(current, 4, 0, "gh-1", "answer", "yes")
    == []
}

pub fn a_post_says_what_became_of_it_test() {
  let start = arrived("r-1", "r-1", model.Owner)
  let outcome = fn(events) {
    let assert [[entry]] =
      pages(ran([start, ..events]), [], dict.from_list([#("r-1", 1)]), "", None)
      as "one page holds the post"
    #(field(entry, "outcome"), field(entry, "ticket"))
  }
  let id = model.TriggerId("r-1")
  assert outcome([]) == #(json.String("waiting"), json.Null)
  assert outcome([event.RoutedAnswer(id)])
    == #(json.String("answered"), json.Null)
  assert outcome([event.RoutedIgnore(id, None)])
    == #(json.String("ignored"), json.Null)
  assert outcome([accepted("r-1")])
    == #(json.String("ticket"), json.String("t-r-1"))
}

// The router leaves a post it asked about undecided. The owner reads the question
// and not that nobody could decide. Another reply explains nothing about it.
pub fn an_undecided_post_the_router_asked_about_says_so_test() {
  let offered =
    list.repeat(event.RouterTurnEnded, queue.max_offers)
    |> list.prepend(arrived("r-1", "r-1", model.Owner))
    |> list.prepend(event.RouterHears)
  let undecided = ran(offered)
  let outcome = fn(said) {
    let assert [[entry, ..]] =
      pages(undecided, said, dict.from_list([#("r-1", 1)]), "fix it", None)
      as "one page holds the post"
    field(entry, "outcome")
  }
  let reply = fn(trigger, purpose) {
    project_conversation.reply(undecided, 4, 0, trigger, purpose, "Which one?")
  }
  assert outcome([]) == json.String("unrouted")
  assert outcome(reply("r-1", "acknowledge")) == json.String("unrouted")
  assert outcome(reply("r-1", "clarify")) == json.String("asked")

  // A question about another post says nothing about this one.
  assert outcome([Replied(4, 0, "r-2", "Which one?", event.Asks)])
    == json.String("unrouted")
}

// Work that goes on is no entry. A question, an end and nothing else are.
pub fn a_ticket_is_an_entry_when_it_needs_a_person_or_ends_test() {
  let ticket = model.TicketId("t-r-1")
  let working = [
    arrived("r-1", "r-1", model.Owner),
    accepted("r-1"),
    event.SessionBound(ticket, 1, model.SessionId("s1")),
    event.AssignmentLive(ticket, 1),
  ]
  let asked =
    list.append(working, [
      event.Reported(ticket, 1, model.Waiting(model.Asking(7)), model.NoHead),
    ])
  let ended =
    list.append(asked, [
      event.PersonStopped(ticket, model.PrincipalId("owner")),
    ])
  let between = fn(before, after) {
    project_conversation.changes(ran(before), ran(after), 9, 30)
  }
  assert between([], working) == []
  assert between(working, asked) == [Changed(9, 30, "t-r-1", "person/answer")]
  assert between(asked, asked) == []
  let assert [Changed(stage: "ended/" <> _, ..)] = between(asked, ended)
    as "the end is an entry"
}

fn wrote(seq: Int, intent: event.Intent) -> Said {
  let id = "say-" <> int.to_string(seq)
  Wrote(seq, 5, id, "Ship it?", Some("t-r-1"), intent, ["Yes", "No"], None)
}

// A question is open until the owner posts, and it says which ticket it is about.
pub fn a_message_of_the_routers_says_whether_it_waits_for_an_answer_test() {
  let asked =
    ran([
      event.RouterHears,
      arrived("r-1", "r-1", model.Owner),
      accepted("r-1"),
      event.RouterSaid(event.Note(model.TriggerId("say-4"), 5), event.Asks),
    ])
  let read = fn(current) {
    let assert [[_, entry]] =
      pages(
        current,
        [wrote(4, event.Asks)],
        dict.from_list([#("r-1", 1)]),
        "a post",
        None,
      )
      as "one page holds the post and the question"
    entry
  }
  let entry = read(asked)
  assert field(entry, "kind") == json.String("message")
  assert field(entry, "open") == json.Bool(True)
  assert field(entry, "title") == json.String("work on r-1")
  assert field(entry, "options")
    == json.Array([json.String("Yes"), json.String("No")])

  let assert Ok(#(answered, _)) =
    engine.apply(asked, arrived("r-2", "r-2", model.Owner))
    as "the owner posts"
  assert field(read(answered), "open") == json.Bool(False)
  assert field(read(answered), "asks") == json.Bool(True)
}

// A message belongs to no post and no ticket, so the newest hundred stay.
pub fn the_newest_messages_outlive_a_compaction_test() {
  let said = list.map(numbers(101), wrote(_, event.Tells))
  assert project_conversation.kept(said, ran([]))
    == list.map(list.drop(numbers(101), 1), wrote(_, event.Tells))
}
