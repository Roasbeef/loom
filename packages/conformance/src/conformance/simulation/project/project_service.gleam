//// The scripted Jev of the project simulation.
////
//// It answers the request it is given, as the service does: only the questions
//// the body asks, and only labels the body offers. What it says follows from the
//// message the request is about and from nothing else, never from how many
//// requests came before. A request sent again after a restart therefore gets the
//// same answer, which is what makes a run a function of its seed.
////
//// Most answers are sure. Some sit near a bar, where a rule is most easily
//// wrong.

import conformance/simulation/project/project_script.{
  type Message, FollowUp, Noise, Offside, Question,
}
import conformance/simulation/random
import gleam/bool
import gleam/int
import gleam/list
import gleam/string

/// The model a run's service reports at first.
pub const model = "jev-1.14.0"

/// The model it reports once its alias moved.
pub const newer_model = "jev-1.15.0"

/// The Noul questions a request may ask, in no order that matters.
const nouls = [
  "wants_answer", "asks_for_work", "clear_alone", "continues_listed_ticket",
  "within_note",
]

/// The probabilities near a bar, in basis points.
const doubtful = [
  2900, 3000, 3100, 4500, 4900, 5000, 6000, 6900, 7000, 7900, 8000,
]

/// The body of a valid answer to `body`, which asks about `message`. An
/// incomplete one leaves out the first question.
///
/// ## Examples
///
/// ```gleam
/// // project_service.answer(message, request.body, project_service.model, False)
/// ```
pub fn answer(
  message: Message,
  body: String,
  model: String,
  incomplete: Bool,
) -> String {
  let asked = list.filter(nouls, asks(body, _))
  let answered =
    list.flatten([
      list.map(asked, fn(question) {
        #(question, noul(points(message, question, body)))
      }),
      which_ticket(message, body),
      decline_reason(message, body),
      agent(message, body),
    ])

  // The client must refuse an answer that leaves a question out.
  let kept = case incomplete {
    True -> list.drop(answered, 1)
    False -> answered
  }

  "{\"model\":\""
  <> model
  <> "\",\"answers\":{"
  <> string.join(
    list.map(kept, fn(each) { "\"" <> each.0 <> "\":" <> each.1 }),
    ",",
  )
  <> "},\"usage\":{\"input_tokens\":100,\"output_tokens\":5}}"
}

/// Whether a request asks a question.
///
/// ## Examples
///
/// ```gleam
/// // project_service.asks(request.body, "wants_answer")
/// ```
pub fn asks(body: String, question: String) -> Bool {
  string.contains(body, "\"" <> question <> "\":{")
}

/// The probability, in basis points, the service gives a Noul about a message.
///
/// ## Examples
///
/// ```gleam
/// // project_service.points(question_of_the_owners, "wants_answer", body) >= 3000
/// ```
pub fn points(message: Message, question: String, body: String) -> Int {
  // The truth about a message follows from its meaning.
  let holds = case question, message.meaning {
    "wants_answer", Question -> True
    "wants_answer", _ -> False
    "asks_for_work", Question | "asks_for_work", Noise -> False

    // A follow-up is about its ticket when the request lists it.
    "continues_listed_ticket", FollowUp(of:) ->
      list.any(tickets(body), fn(each) {
        string.contains(each.1, project_script.marker(of))
      })
    "continues_listed_ticket", _ -> False

    // A follow-up may say too little to be seen to belong.
    "within_note", Offside -> False
    "within_note", FollowUp(_) -> message.mood % 2 == 0
    _, _ -> True
  }

  let rng =
    random.from_seed(message.mood * 1000 + string.byte_size(question) * 7)
  let #(unsure, rng) = random.chance(rng, 25)
  use <- bool.lazy_guard(unsure, fn() { random.pick(rng, doubtful, 5000).0 })

  // The rest are as sure as the service gets.
  case holds {
    True -> 9500
    False -> 500
  }
}

fn noul(points: Int) -> String {
  "{\"type\":\"noul\",\"noul\":" <> fraction(points) <> "}"
}

/// Basis points as the decimal the service writes.
fn fraction(points: Int) -> String {
  case points >= 10_000 {
    True -> "1.0"
    False -> "0." <> string.pad_start(int.to_string(points), 4, "0")
  }
}

/// The tickets a request lists: each label with the text it is described by.
///
/// ## Examples
///
/// ```gleam
/// // project_service.tickets(body) == [#("ticket_1", "... m3x please ...")]
/// ```
pub fn tickets(body: String) -> List(#(String, String)) {
  // The state comes before the questions, which repeat every description.
  let state = case string.split_once(body, "\"questions\"") {
    Ok(#(state, _)) -> state
    Error(Nil) -> body
  }

  string.split(state, "\"ticket_")
  |> list.drop(1)
  |> list.filter_map(fn(part) {
    case string.split_once(part, "\":{") {
      Ok(#(number, described)) -> Ok(#("ticket_" <> number, described))
      Error(Nil) -> Error(Nil)
    }
  })
}

/// The ticket the message continues, when the request asks.
fn which_ticket(message: Message, body: String) -> List(#(String, String)) {
  use <- bool.guard(!asks(body, "which_ticket"), [])
  let listed = tickets(body)

  // A follow-up names its ticket when that is listed. Any other message has
  // none to name.
  let named = case message.meaning {
    FollowUp(of:) ->
      list.find(listed, fn(each) {
        string.contains(each.1, project_script.marker(of))
      })
    _ -> list.first(listed)
  }

  let labels = list.map(listed, fn(each) { each.0 })

  // The answer must be one of the labels, whatever the message is about.
  let selected = case named, labels {
    Ok(found), _ -> found.0
    Error(Nil), [first, ..] -> first
    Error(Nil), [] -> ""
  }

  // A ticket is named surely enough to attach, or just short of it.
  let share = case message.mood % 5 {
    0 -> 7900
    _ -> 9400
  }

  [#("which_ticket", choice(selected, labels, share))]
}

/// Why there is nothing to do, when the request asks.
fn decline_reason(message: Message, body: String) -> List(#(String, String)) {
  use <- bool.guard(!asks(body, "decline_reason"), [])

  // The reason follows from the meaning too.
  let selected = case message.meaning {
    Offside -> "off_topic"
    _ -> "nothing_to_do"
  }

  [
    #("decline_reason", choice(selected, ["off_topic", "nothing_to_do"], 9000)),
  ]
}

/// The agent for the message, when the request asks.
fn agent(message: Message, body: String) -> List(#(String, String)) {
  use <- bool.guard(!asks(body, "agent"), [])

  // Either agent will do, so the mood picks one.
  let selected = case message.mood % 2 {
    0 -> "agent_1"
    _ -> "agent_2"
  }

  [#("agent", choice(selected, ["agent_1", "agent_2"], 8000))]
}

/// A Choice that gives one label this share and the first other label the rest.
fn choice(selected: String, labels: List(String), share: Int) -> String {
  let others = list.filter(labels, fn(label) { label != selected })
  let shares =
    list.index_map(others, fn(label, index) {
      case index {
        0 -> #(label, 10_000 - share)
        _ -> #(label, 0)
      }
    })

  // The shares must add up to one.
  let shares = case others {
    [] -> [#(selected, 10_000)]
    [_, ..] -> [#(selected, share), ..shares]
  }

  "{\"type\":\"choice\",\"choice\":\""
  <> selected
  <> "\",\"confidence\":0.9,\"probabilities\":{"
  <> string.join(
    list.map(shares, fn(each) { "\"" <> each.0 <> "\":" <> fraction(each.1) }),
    ",",
  )
  <> "}}"
}
