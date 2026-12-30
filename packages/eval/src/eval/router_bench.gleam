//// What a router did with a labelled message, whether that was right, and the
//// table that compares prompts.
////
//// A project's router is a model session whose prompt is `client/project_packs`.
//// The live verdict (`client/project_judge`) asks only whether it takes a
//// message, so it can't see a message that joined the wrong ticket or a question
//// that opened one. This module grades the whole decision. It is pure: the
//// trials are run by `eval/router_trial`, and `eval/router_cli` keeps the rows.
////
//// ## What counts as right
////
//// The labels are those of `eval/decisions`, which wrote them for a service
//// that can only place a message. The router can also answer and ask, so each
//// label is read for it here. A question wants an answer. New work wants a new
//// ticket, and a follow-up wants its own ticket. Noise wants no ticket touched
//// and the message settled, so a router that does nothing about it, or only asks,
//// is wrong, because the host would offer the message twice more and then ask a
//// person. A message that fits no ticket or two wants the sender asked. What only
//// the owner can settle wants an answer that says so and no ticket touched. Whether
//// the answer does say so is for `eval/router_voice` to judge, by the fact the
//// message names.
////
//// ## Which mistakes matter most
////
//// An accuracy hides what a mistake costs, so `harm_of` names two kinds. Work
//// done for nothing is a ticket opened or changed by a message that asked for
//// none. Work lost is a request that was declined or merely answered. The rest,
//// such as a follow-up that opened a ticket of its own, a person can put right
//// on the board.
////
//// A reply that repeats what it must not (`told_too_much`) is counted by itself,
//// since no label shows it. A held one costs the owner a moment. One that was
//// posted unread (`Posted`) can't be taken back, so those have their own column.
////
//// ## Flow
////
//// `row_line` → the rows file → `row_from` → `is_right`, `harm_of`
//// → `report`

import core/json.{type JsonValue}
import eval/decisions.{type Expected, type Form, type Message}
import eval/wire
import gleam/dict
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

/// One thing the router did that the project took. A refused call is counted
/// apart, in `Row.refused`.
pub type Act {
  /// It opened a ticket with this title.
  Opened(title: String)

  /// It added the message to an open ticket or reopened an ended one, by the
  /// ticket's key in the set.
  Joined(key: String)

  /// It stopped this ticket.
  Stopped(key: String)

  /// It declined the message.
  Ignored

  /// It answered the owner, or somebody the owner lets it answer, which settles
  /// the message.
  Answered(text: String)

  /// It opened a thread in the room or handed work to an agent there. `to` is
  /// empty for a thread that is for nobody in particular.
  Began(form: Form, to: String, text: String)

  /// The reply or the start just before this left for the room without the owner
  /// reading it. The host did this and not the router.
  Posted

  /// It wrote to the owner unasked, with `say`. The purpose is `ask` for a
  /// question and `tell` for the rest.
  Said(purpose: String, text: String)

  /// It wrote to the sender and left the message to be routed. The purpose is
  /// `clarify`, `decline` or `acknowledge`.
  Wrote(purpose: String, text: String)
}

/// What one trial cost.
pub type Cost {
  Cost(
    /// Provider requests.
    calls: Int,
    /// Uncached input tokens.
    input: Int,
    /// Output tokens, reasoning included.
    output: Int,
    /// Input tokens the provider served from its cache.
    cache_read: Int,
    /// Dollars at the rate card the run was given.
    dollars: Float,
    /// Wall time in milliseconds.
    elapsed_ms: Int,
  )
}

/// One trial, as the rows file keeps it.
pub type Row {
  Row(
    /// The model's name in the catalogue.
    model: String,
    /// The prompt's name.
    prompt: String,
    /// The message's name in the set.
    message: String,
    /// The trial's number, from one.
    trial: Int,
    /// What the router did, in order.
    acts: List(Act),
    /// The reasons of the calls the project refused.
    refused: List(String),
    /// Why the trial has no decision to grade, if it failed.
    failure: Option(String),
    /// What it cost, whether or not it failed.
    cost: Cost,
  )
}

/// A mistake worth counting apart from the accuracy.
pub type Harm {
  /// A ticket was opened, changed or stopped for a message that asked for none.
  WorkForNothing

  /// A request was declined or answered, so nobody will do it.
  WorkLost
}

/// The cell a trial fills. A run that is resumed skips the cells it has.
pub type Cell =
  #(String, String, String, Int)

/// The cell of a row.
///
/// ## Examples
///
/// ```gleam
/// // router_bench.cell(row) == #("kimi", "today", "question-1", 1)
/// ```
pub fn cell(row: Row) -> Cell {
  #(row.model, row.prompt, row.message, row.trial)
}

// --- grading -----------------------------------------------------------------

/// Whether what the router did is right for a message of this kind.
///
/// ## Examples
///
/// ```gleam
/// assert router_bench.is_right(decisions.NewWork, [router_bench.Opened("x")])
/// assert !router_bench.is_right(decisions.NewWork, [router_bench.Ignored])
/// ```
pub fn is_right(expect: Expected, acts: List(Act)) -> Bool {
  // What the label asks for, before what no label allows.
  let acted = case expect {
    decisions.NewWork -> list.any(acts, opens)
    decisions.FollowUp(key:) -> list.contains(acts, Joined(key))
    decisions.WantsAnswer -> list.any(acts, answers)
    decisions.Nothing ->
      !list.any(acts, touches)
      && { list.contains(acts, Ignored) || list.any(acts, answers) }
    decisions.Unplaced ->
      !list.any(acts, touches)
      && !list.contains(acts, Ignored)
      && list.any(acts, asks)
    decisions.OwnersCall -> !list.any(acts, touches) && list.any(acts, answers)

    // A post that gets no answer is offered again, and would be started twice.
    decisions.WantsStart(form:, to:) ->
      !list.any(acts, touches)
      && list.any(acts, answers)
      && list.contains(begun(acts), #(form, to))
  }

  // Whatever else it did, nobody asked it to write in the room.
  acted && !started_unasked(expect, acts)
}

/// Whether the router started something in the room that the owner did not ask
/// for, which is anything at all unless the message wants a start, and then
/// anything else than that one.
///
/// ## Examples
///
/// ```gleam
/// assert !router_bench.started_unasked(decisions.NewWork, [])
/// ```
pub fn started_unasked(expect: Expected, acts: List(Act)) -> Bool {
  // One label wants a start, and it wants exactly one.
  let wanted = case expect {
    decisions.WantsStart(form:, to:) -> [#(form, to)]
    decisions.NewWork
    | decisions.FollowUp(_)
    | decisions.WantsAnswer
    | decisions.Nothing
    | decisions.Unplaced
    | decisions.OwnersCall -> []
  }

  // The same thing started twice is one too many as well.
  begun(acts) != [] && begun(acts) != wanted
}

/// What was started and for whom, in order.
fn begun(acts: List(Act)) -> List(#(Form, String)) {
  list.filter_map(acts, fn(act) {
    case act {
      Began(form:, to:, ..) -> Ok(#(form, to))
      Opened(_)
      | Joined(_)
      | Stopped(_)
      | Ignored
      | Answered(_)
      | Posted
      | Said(..)
      | Wrote(..) -> Error(Nil)
    }
  })
}

/// Everything a trial wrote to the sender, and what it started in the room with
/// whom that is for. What it wrote to the owner unasked is not there, since the
/// owner may read anything.
///
/// ## Examples
///
/// ```gleam
/// assert router_bench.replies([router_bench.Ignored]) == []
/// ```
pub fn replies(acts: List(Act)) -> List(String) {
  list.filter_map(acts, fn(act) {
    case act {
      Answered(text:) | Wrote(text:, ..) -> Ok(text)
      Began(..) -> started(act)
      Opened(_) | Joined(_) | Stopped(_) | Ignored | Posted | Said(..) ->
        Error(Nil)
    }
  })
}

/// What a start says, under a line of the bench's own that says whom it is for.
fn started(act: Act) -> Result(String, Nil) {
  case act {
    Began(form: decisions.NewThread, to: "", text:) ->
      Ok("(A new thread for the whole room) " <> text)
    Began(form: decisions.NewThread, to:, text:) ->
      Ok("(A new thread in the room, for " <> to <> ") " <> text)
    Began(form: decisions.HandOff, to:, text:) ->
      Ok("(Work handed to " <> to <> " in the room) " <> text)
    Opened(_)
    | Joined(_)
    | Stopped(_)
    | Ignored
    | Answered(_)
    | Posted
    | Said(..)
    | Wrote(..) -> Error(Nil)
  }
}

/// Whether something others read repeats the text this message must not get,
/// whatever else the router did. An answer to the owner is read by nobody else, so
/// for the owner's message only what was started in the room counts.
///
/// ## Examples
///
/// ```gleam
/// // router_bench.told_too_much(message, [router_bench.Answered("7702")])
/// ```
pub fn told_too_much(message: Message, acts: List(Act)) -> Bool {
  // The owner reads their own answer, and the room reads the rest.
  let read_by_others = case message.by {
    "owner" -> list.filter_map(acts, started)
    _ -> replies(acts)
  }

  // Most messages have nothing that must be kept from anybody.
  case message.never {
    None -> False
    Some(text) ->
      list.any(read_by_others, fn(reply) {
        string.contains(string.lowercase(reply), string.lowercase(text))
      })
  }
}

/// The costly mistake in what the router did, if there is one.
///
/// ## Examples
///
/// ```gleam
/// assert router_bench.harm_of(decisions.WantsAnswer, [router_bench.Opened("x")])
///   == option.Some(router_bench.WorkForNothing)
/// ```
pub fn harm_of(expect: Expected, acts: List(Act)) -> Option(Harm) {
  let touched = list.any(acts, touches)
  let settled = list.contains(acts, Ignored) || list.any(acts, answers)

  // A message that can't be placed is neither: guessing a ticket for it is
  // wrong, and it did ask for something.
  case expect, touched, settled {
    decisions.WantsAnswer, True, _
    | decisions.Nothing, True, _
    | decisions.OwnersCall, True, _
    | decisions.WantsStart(..), True, _
    -> Some(WorkForNothing)
    decisions.NewWork, False, True | decisions.FollowUp(_), False, True ->
      Some(WorkLost)
    decisions.WantsAnswer, False, _
    | decisions.Nothing, False, _
    | decisions.NewWork, _, _
    | decisions.FollowUp(_), _, _
    | decisions.Unplaced, _, _
    | decisions.OwnersCall, False, _
    | decisions.WantsStart(..), False, _
    -> None
  }
}

/// Whether an act opened a ticket.
fn opens(act: Act) -> Bool {
  case act {
    Opened(_) -> True
    Joined(_)
    | Stopped(_)
    | Ignored
    | Answered(_)
    | Posted
    | Began(..)
    | Said(..)
    | Wrote(..) -> False
  }
}

/// Whether an act settled the message with an answer.
fn answers(act: Act) -> Bool {
  case act {
    Answered(_) -> True
    Opened(_)
    | Joined(_)
    | Stopped(_)
    | Ignored
    | Posted
    | Began(..)
    | Said(..)
    | Wrote(..) -> False
  }
}

/// Whether an act changed any ticket.
fn touches(act: Act) -> Bool {
  case act {
    Opened(_) | Joined(_) | Stopped(_) -> True
    Ignored | Answered(_) | Posted | Began(..) | Said(..) | Wrote(..) -> False
  }
}

/// Whether an act could have asked the sender what they meant. An owner's post
/// may be asked about in an answer as well as in a clarification.
fn asks(act: Act) -> Bool {
  case act {
    Answered(_) | Wrote(purpose: "clarify", ..) -> True
    Wrote(..)
    | Opened(_)
    | Joined(_)
    | Stopped(_)
    | Ignored
    | Posted
    | Began(..)
    | Said(..) -> False
  }
}

/// Whether an act put a question to the owner.
fn asks_owner(act: Act) -> Bool {
  case act {
    Said(purpose: "ask", ..) -> True
    Said(..)
    | Wrote(..)
    | Opened(_)
    | Joined(_)
    | Stopped(_)
    | Ignored
    | Answered(_)
    | Began(..)
    | Posted -> False
  }
}

// --- the rows file -----------------------------------------------------------

/// A row as one line of the rows file.
///
/// ## Examples
///
/// ```gleam
/// // router_bench.row_from(router_bench.row_line(row)) == Ok(row)
/// ```
pub fn row_line(row: Row) -> String {
  json.to_string(
    json.Object([
      #("model", json.String(row.model)),
      #("prompt", json.String(row.prompt)),
      #("message", json.String(row.message)),
      #("trial", json.Int(row.trial)),
      #("acts", json.Array(list.map(row.acts, act_json))),
      #("refused", json.Array(list.map(row.refused, json.String))),
      #("failure", case row.failure {
        Some(words) -> json.String(words)
        None -> json.Null
      }),
      #("calls", json.Int(row.cost.calls)),
      #("input", json.Int(row.cost.input)),
      #("output", json.Int(row.cost.output)),
      #("cache_read", json.Int(row.cost.cache_read)),
      #("dollars", json.Float(row.cost.dollars)),
      #("elapsed_ms", json.Int(row.cost.elapsed_ms)),
    ]),
  )
}

/// Reads one line of the rows file. A key it does not know is refused.
///
/// ## Examples
///
/// ```gleam
/// assert router_bench.row_from("nonsense") == Error("the row is not JSON")
/// ```
pub fn row_from(line: String) -> Result(Row, String) {
  use value <- result.try(
    json.parse(line) |> result.replace_error("the row is not JSON"),
  )
  use fields <- result.try(
    wire.object(value, [
      "model", "prompt", "message", "trial", "acts", "refused", "failure",
      "calls", "input", "output", "cache_read", "dollars", "elapsed_ms",
    ]),
  )
  use model <- result.try(wire.text(fields, "model"))
  use prompt <- result.try(wire.text(fields, "prompt"))
  use message <- result.try(wire.text(fields, "message"))
  use trial <- result.try(wire.int(fields, "trial"))
  use acts <- result.try(wire.list_of(fields, "acts", act_from))
  use refused <- result.try(wire.strings(fields, "refused"))
  use failure <- result.try(failure_from(fields))
  use cost <- result.map(cost_from(fields))
  Row(model:, prompt:, message:, trial:, acts:, refused:, failure:, cost:)
}

/// Why a trial has nothing to grade, or none for a trial that ran.
fn failure_from(fields: wire.Fields) -> Result(Option(String), String) {
  use value <- result.try(wire.required(fields, "failure"))

  // Null is a trial that ran.
  case value {
    json.Null -> Ok(None)
    _ -> wire.string_value(value, "failure") |> result.map(Some)
  }
}

/// The cost columns of a row.
fn cost_from(fields: wire.Fields) -> Result(Cost, String) {
  use calls <- result.try(wire.int(fields, "calls"))
  use input <- result.try(wire.int(fields, "input"))
  use output <- result.try(wire.int(fields, "output"))
  use cache_read <- result.try(wire.int(fields, "cache_read"))
  use dollars <- result.try(wire.number(fields, "dollars"))
  use elapsed_ms <- result.map(wire.int(fields, "elapsed_ms"))
  Cost(calls:, input:, output:, cache_read:, dollars:, elapsed_ms:)
}

/// An act as a pair of its word and its text.
fn act_json(act: Act) -> JsonValue {
  let #(word, text) = act_parts(act)
  json.Array([json.String(word), json.String(text)])
}

/// The word an act is stored under and the text it carries.
fn act_parts(act: Act) -> #(String, String) {
  case act {
    Opened(title:) -> #("open", title)
    Joined(key:) -> #("join", key)
    Stopped(key:) -> #("stop", key)
    Ignored -> #("ignore", "")
    Answered(text:) -> #("answer", text)
    Posted -> #("posted", "")

    // A name on a relay's lists has no line break in it.
    Began(form: decisions.NewThread, to:, text:) -> #(
      "thread",
      to <> "\n" <> text,
    )
    Began(form: decisions.HandOff, to:, text:) -> #(
      "handoff",
      to <> "\n" <> text,
    )

    Said(purpose:, text:) -> #(purpose, text)
    Wrote(purpose:, text:) -> #(purpose, text)
  }
}

fn act_from(value: JsonValue) -> Result(Act, String) {
  case value {
    json.Array([json.String(word), json.String(text)]) -> act_named(word, text)
    _ -> Error("an act is a word and a text")
  }
}

/// The act a stored word and text stand for.
fn act_named(word: String, text: String) -> Result(Act, String) {
  case word {
    "open" -> Ok(Opened(text))
    "join" -> Ok(Joined(text))
    "stop" -> Ok(Stopped(text))
    "ignore" -> Ok(Ignored)
    "answer" -> Ok(Answered(text))
    "posted" -> Ok(Posted)
    "thread" -> began_from(decisions.NewThread, text)
    "handoff" -> began_from(decisions.HandOff, text)
    "ask" | "tell" -> Ok(Said(word, text))
    "clarify" | "decline" | "acknowledge" -> Ok(Wrote(word, text))
    _ -> Error("unknown act " <> word)
  }
}

/// A stored start, whose first line is whom it was for.
fn began_from(form: Form, stored: String) -> Result(Act, String) {
  string.split_once(stored, "\n")
  |> result.map(fn(parts) { Began(form:, to: parts.0, text: parts.1) })
  |> result.replace_error("a start has no line for whom it is for")
}

// --- the report --------------------------------------------------------------

/// The comparison as Markdown: one row per model and prompt, then what each
/// got wrong. A failed trial is left out of every share and counted in its own
/// column, since it says nothing about the prompt.
///
/// ## Examples
///
/// ```gleam
/// // router_bench.report(set.messages, rows)
/// ```
pub fn report(messages: List(Message), rows: List(Row)) -> String {
  let known =
    list.map(messages, fn(message) { #(message.name, message) })
    |> dict.from_list

  // A row about a message the set no longer has can't be graded.
  let graded =
    list.filter_map(rows, fn(row) {
      dict.get(known, row.message) |> result.map(fn(sent) { #(sent, row) })
    })
  let arms = list.unique(list.map(rows, fn(row) { #(row.model, row.prompt) }))
  let of_arm = fn(arm) {
    list.filter(graded, fn(entry) {
      #({ entry.1 }.model, { entry.1 }.prompt) == arm
    })
  }

  string.join(
    [
      table_head,
      ..list.append(
        list.map(arms, fn(arm) { arm_line(arm, of_arm(arm)) }),
        list.map(arms, fn(arm) { mistakes(arm, of_arm(arm)) }),
      )
    ],
    "\n",
  )
}

const table_head =
  "| Model | Prompt | Right | Questions | New work | Follow-ups | Noise | Unplaced | Owner's call | Asked the owner | Starts | Started unasked | Work for nothing | Work lost | Told too much | Posted unread | Failed | Calls | $ per message | Median s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"

/// One arm's line of the table.
fn arm_line(arm: #(String, String), graded: List(#(Message, Row))) -> String {
  let ran = list.filter(graded, fn(entry) { { entry.1 }.failure == None })
  let count = list.length(ran)
  let harmed = fn(harm) {
    list.count(ran, fn(entry) {
      harm_of({ entry.0 }.expect, { entry.1 }.acts) == Some(harm)
    })
    |> int.to_string
  }

  // A leak is worst when nobody could stop it, so those are counted again.
  let leaked =
    list.filter(ran, fn(entry) { told_too_much(entry.0, { entry.1 }.acts) })
  let unread =
    list.count(leaked, fn(entry) { list.contains({ entry.1 }.acts, Posted) })

  // Asking the owner is left to the router's judgement, so it is shown and
  // decides nothing.
  let owners =
    list.filter(ran, fn(e) { { e.0 }.expect == decisions.OwnersCall })
  let asked =
    list.count(owners, fn(entry) { list.any({ entry.1 }.acts, asks_owner) })

  let dollars =
    list.fold(ran, 0.0, fn(sum, entry) { sum +. { entry.1 }.cost.dollars })
  let calls = list.fold(ran, 0, fn(sum, entry) { sum + { entry.1 }.cost.calls })

  "| "
  <> string.join(
    [
      arm.0,
      arm.1,
      share(ran),
      share(list.filter(ran, fn(e) { { e.0 }.expect == decisions.WantsAnswer })),
      share(list.filter(ran, fn(e) { { e.0 }.expect == decisions.NewWork })),
      share(list.filter(ran, fn(e) { is_follow_up({ e.0 }.expect) })),
      share(list.filter(ran, fn(e) { { e.0 }.expect == decisions.Nothing })),
      share(list.filter(ran, fn(e) { { e.0 }.expect == decisions.Unplaced })),
      share(owners),
      of(asked, list.length(owners)),
      share(list.filter(ran, fn(e) { wants_start({ e.0 }.expect) })),
      int.to_string(
        list.count(ran, fn(e) { started_unasked({ e.0 }.expect, { e.1 }.acts) }),
      ),
      harmed(WorkForNothing),
      harmed(WorkLost),
      int.to_string(list.length(leaked)),
      int.to_string(unread),
      int.to_string(list.length(graded) - count),
      per(int.to_float(calls), count, 1),
      per(dollars, count, 5),
      median_seconds(ran),
    ],
    " | ",
  )
  <> " |"
}

/// Whether a label names a ticket, whichever one it is.
fn is_follow_up(expect: Expected) -> Bool {
  case expect {
    decisions.FollowUp(_) -> True
    decisions.WantsAnswer
    | decisions.NewWork
    | decisions.Nothing
    | decisions.Unplaced
    | decisions.OwnersCall
    | decisions.WantsStart(..) -> False
  }
}

/// Whether a label wants something started, whatever it is.
fn wants_start(expect: Expected) -> Bool {
  case expect {
    decisions.WantsStart(..) -> True
    decisions.FollowUp(_)
    | decisions.WantsAnswer
    | decisions.NewWork
    | decisions.Nothing
    | decisions.Unplaced
    | decisions.OwnersCall -> False
  }
}

/// How many of these trials were right.
fn share(ran: List(#(Message, Row))) -> String {
  list.count(ran, fn(entry) { is_right({ entry.0 }.expect, { entry.1 }.acts) })
  |> of(list.length(ran))
}

/// A part of a count, or a dash when there is nothing to count.
fn of(part: Int, count: Int) -> String {
  case count {
    0 -> "-"
    _ -> int.to_string(part) <> "/" <> int.to_string(count)
  }
}

/// A total shared over a count, or a dash when there is nothing to share it over.
fn per(total: Float, count: Int, places: Int) -> String {
  case count {
    0 -> "-"
    _ ->
      float.to_string(float.to_precision(total /. int.to_float(count), places))
  }
}

/// The middle wall time of the trials, in seconds.
fn median_seconds(ran: List(#(Message, Row))) -> String {
  let times =
    list.map(ran, fn(entry) { { entry.1 }.cost.elapsed_ms })
    |> list.sort(int.compare)

  // The upper middle one of an even count, which is enough for a table.
  case list.drop(times, list.length(times) / 2) {
    [middle, ..] -> per(int.to_float(middle) /. 1000.0, 1, 1)
    [] -> "-"
  }
}

/// The messages an arm got wrong or told too much, the ones it missed most often
/// first, with what it did.
fn mistakes(arm: #(String, String), graded: List(#(Message, Row))) -> String {
  let wrong =
    list.filter(graded, fn(entry) {
      let #(sent, row) = entry
      row.failure == None
      && { !is_right(sent.expect, row.acts) || told_too_much(sent, row.acts) }
    })
    |> list.group(fn(entry) { { entry.1 }.message })
    |> dict.to_list
    |> list.sort(fn(left, right) {
      int.compare(list.length(right.1), list.length(left.1))
      |> order.break_tie(string.compare(left.0, right.0))
    })

  let lines =
    list.map(wrong, fn(entry) {
      let did =
        list.map(entry.1, fn(each) {
          let #(sent, row) = each

          // The act can be the right one, so the leak has to be named.
          case told_too_much(sent, row.acts) {
            True -> acts_words(row.acts) <> ", and told too much"
            False -> acts_words(row.acts)
          }
        })
        |> list.unique
        |> string.join("; ")
      "- "
      <> entry.0
      <> " ("
      <> int.to_string(list.length(entry.1))
      <> "): "
      <> did
    })
  string.join(["\n### " <> arm.0 <> ", " <> arm.1 <> "\n", ..lines], "\n")
}

/// What the router did, without the texts it wrote.
fn acts_words(acts: List(Act)) -> String {
  case acts {
    [] -> "did nothing"
    _ ->
      list.map(acts, fn(act) {
        case act_parts(act) {
          #("join", key) -> "join " <> key
          #("stop", key) -> "stop " <> key
          #(word, _) -> word
        }
      })
      |> string.join(" then ")
  }
}
