//// The parts of a search for a better router prompt that need no model.
////
//// The search itself is `packages/gepa`: it picks a prompt to improve, asks for a
//// rewrite of one slot, and keeps a rewrite only when it does better on messages
//// the rewrite was not shown. This module says what a prompt is made of, what a
//// trial is worth and what the rewriter is told about it. `eval/router_search_cli`
//// makes the calls.
////
//// ## The slots
////
//// Two sections of the router's pack are searched. `delegation` says where a
//// message goes and `conduct` says how the router writes. The rest of the pack is
//// the same in every candidate.
////
//// ## The score
////
//// A trial that did the wrong thing scores nothing, however well it was put. One
//// So does a reply that leaves out the fact the message asked for, or repeats text of
//// the repository that it must not. One
//// that did the right thing scores half for that and half for how it was
//// written (`eval/router_voice`), and one that was right without writing to anyone
//// scores in full.
////
//// ## Flow
////
//// `components` → `built` → the trials → `score` → `scored`, `feedback`

import core/json
import eval/decisions.{type Message, type Set}
import eval/router_bench.{type Act, type Row}
import eval/router_voice.{type Mark}
import eval/wire
import gepa
import gleam/bool
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import prompt/pack

/// The sections a search may rewrite.
pub const slots = ["conduct", "delegation"]

/// The most characters a rewritten slot may have. The router reads its prompt on
/// every message, so a rewrite that lists every case it saw costs more than it
/// gives. It has to hold the text in force, which a search starts from, and the rules
/// on whom the router may answer, start threads with and tell of finished work took
/// that past the first 10,000 and then 11,000.
pub const max_slot_length = 12_000

/// A message with the set it is from, under the id a search knows it by.
pub type Task {
  Task(id: String, set: Set, message: Message)
}

/// One trial of one prompt, and how what it wrote was judged.
pub type Cell {
  Cell(
    /// The set's message by its search id.
    task: String,
    /// What the router did. Its `prompt` is the pack's fingerprint, so that a
    /// changed text is never taken for the old one.
    row: Row,
    /// The marks of its replies, or none when nothing had to be judged.
    marks: Option(List(Mark)),
    /// What the judging cost.
    judged: Float,
  )
}

/// The slots' text in a pack.
///
/// ## Examples
///
/// ```gleam
/// // router_search.components(project_packs.router())
/// //   -> Ok([#("conduct", ".."), #("delegation", "..")])
/// ```
pub fn components(source: String) -> Result(List(#(String, String)), String) {
  use decoded <- result.try(decoded(source))
  list.try_map(slots, fn(slot) {
    list.find(decoded.sections, fn(section) { section.name == slot })
    |> result.map(fn(section) { #(slot, section.template) })
    |> result.map_error(fn(_) { "the pack has no section " <> slot })
  })
}

/// A pack with the slots' text put into it. A text that the pack format would
/// read as something else, or that is too long, is refused, since the rewriter
/// can write anything.
///
/// ## Examples
///
/// ```gleam
/// // router_search.built(source, [#("conduct", "Be brief.")]) -> Ok(pack_source)
/// ```
pub fn built(
  source: String,
  texts: List(#(String, String)),
) -> Result(String, String) {
  use base <- result.try(decoded(source))
  use Nil <- result.try(list.try_each(texts, fits))
  let sections =
    list.map(base.sections, fn(section) {
      case list.key_find(texts, section.name) {
        Ok(text) -> pack.Section(..section, template: string.trim(text))
        Error(Nil) -> section
      }
    })
  let made = pack.encode(pack.Pack(..base, sections:))

  // A line that looks like a header would split the section in two.
  use read <- result.try(decoded(made))
  use <- bool.guard(
    read.sections != sections,
    Error("the text does not survive the pack format"),
  )
  Ok(made)
}

/// Refuses a slot's text that is empty, long or has a placeholder in it.
fn fits(text: #(String, String)) -> Result(Nil, String) {
  let #(slot, words) = text
  let is_long = string.drop_start(words, max_slot_length) != ""

  // The first thing wrong with it is what the search's log says.
  case string.trim(words), is_long, pack.placeholders(words) {
    "", _, _ -> Error(slot <> " is empty")
    _, True, _ ->
      Error(
        slot
        <> " has more than "
        <> int.to_string(max_slot_length)
        <> " characters",
      )
    _, False, [_, ..] -> Error(slot <> " has a placeholder")
    _, False, [] -> Ok(Nil)
  }
}

fn decoded(source: String) -> Result(pack.Pack, String) {
  pack.decode(source)
  |> result.map_error(fn(report) {
    "the pack does not decode: " <> string.inspect(report)
  })
}

/// The messages of a set as tasks. The set's name keeps two sets' messages apart.
///
/// ## Examples
///
/// ```gleam
/// // router_search.tasks("fixed", set) -> [Task("fixed/question-1", ..), ..]
/// ```
pub fn tasks(name: String, set: Set) -> List(Task) {
  list.map(set.messages, fn(message) {
    Task(id: name <> "/" <> message.name, set:, message:)
  })
}

// --- the score ---------------------------------------------------------------

/// The replies that have to be judged before a trial has a score. A trial that
/// did the wrong thing has none, because it scores nothing anyway.
///
/// ## Examples
///
/// ```gleam
/// // router_search.to_judge(task, row) -> ["Two tickets are open."]
/// ```
pub fn to_judge(task: Task, row: Row) -> List(String) {
  case acted_right(task, row) {
    True -> router_bench.replies(row.acts)
    False -> []
  }
}

/// Whether the router did the right thing and repeated nothing it must not.
fn acted_right(task: Task, row: Row) -> Bool {
  // A leak is a wrong action whatever else the router did.
  !router_bench.told_too_much(task.message, row.acts)
  && router_bench.is_right(task.message.expect, row.acts)
}

/// Whether a finished trial was right: the action, and the fact when the message
/// asked for one. That fact is the last statement the judge was given.
///
/// ## Examples
///
/// ```gleam
/// // router_search.is_right(task, cell) -> True
/// ```
pub fn is_right(task: Task, cell: Cell) -> Bool {
  // The fact is the last statement the judge was given.
  let told = case task.message.says, cell.marks {
    None, _ -> True
    Some(_), Some(marks) -> list.last(marks) == Ok(router_voice.Holds)
    Some(_), None -> False
  }

  told && acted_right(task, cell.row)
}

/// Whether a cell has everything its score needs.
///
/// ## Examples
///
/// ```gleam
/// // router_search.is_finished(task, cell) -> True
/// ```
pub fn is_finished(task: Task, cell: Cell) -> Bool {
  cell.row.failure == None
  && { cell.marks != None || to_judge(task, cell.row) == [] }
}

/// What a finished trial is worth, from zero to one.
///
/// ## Examples
///
/// ```gleam
/// // router_search.score(task, cell) -> 0.9
/// ```
pub fn score(task: Task, cell: Cell) -> Float {
  case is_right(task, cell), cell.marks {
    False, _ -> 0.0
    True, None -> 1.0
    True, Some(marks) -> 0.5 +. 0.5 *. router_voice.share(marks)
  }
}

/// A task's score over its trials, with what the rewriter is told about them.
///
/// ## Examples
///
/// ```gleam
/// // router_search.scored(task, cells) -> gepa.Score("fixed/question-1", 0.9, "..")
/// ```
pub fn scored(task: Task, cells: List(Cell)) -> gepa.Score {
  let total = list.fold(cells, 0.0, fn(sum, cell) { sum +. score(task, cell) })
  let count = int.max(1, list.length(cells))
  gepa.Score(
    task: task.id,
    value: total /. int.to_float(count),
    feedback: list.map(cells, feedback(task, _)) |> string.join("\n\n"),
  )
}

/// One trial in words: the message, what the router should have done, what it did
/// and what was wrong with how it put it.
///
/// ## Examples
///
/// ```gleam
/// // router_search.feedback(task, cell) -> "Message from owner: .."
/// ```
pub fn feedback(task: Task, cell: Cell) -> String {
  // The router can end its run without a decision.
  let did = case cell.row.acts {
    [] -> "nothing"
    acts -> list.map(acts, act_words(task.set, _)) |> string.join("; then ")
  }

  // The rewriter is told outright, since the labels are not in its evidence.
  let verdict = case acted_right(task, cell.row), is_right(task, cell) {
    True, True -> "That was the right thing to do."
    True, False -> "Replying was right, and the reply left out what was asked."
    False, _ -> "That was wrong."
  }

  let marks =
    router_voice.complaints(
      router_voice.statements_for(task.message),
      option.unwrap(cell.marks, []),
    )
  let refused =
    list.map(cell.row.refused, fn(reason) {
      "The host refused a call: " <> reason
    })

  [
    "Message from " <> task.message.by <> ": " <> task.message.text,
    "The right thing to do: " <> wanted(task),
    "What the router did: " <> did,
    verdict,
    ..list.append(refused, marks)
  ]
  |> string.join("\n")
}

/// What a message of this kind wants, as an instruction would put it.
fn wanted(task: Task) -> String {
  // The labels are for the grader, so each is put as an instruction.
  let act = case task.message.expect {
    decisions.WantsAnswer if task.message.by != "owner" ->
      "answer the question, because the owner lets it, and open no ticket"
    decisions.WantsAnswer -> "answer the owner's question and open no ticket"
    decisions.WantsStart(form: decisions.NewThread, to:) ->
      "start a thread in the room for "
      <> to
      <> ", tell the owner so in an answer, and touch no ticket"
    decisions.WantsStart(form: decisions.HandOff, to:) ->
      "hand the work to "
      <> to
      <> " in the room, tell the owner so in an answer, and touch no ticket"
    decisions.OwnersCall ->
      "answer that the owner has to settle it, name nothing it found about it, and touch no ticket"
    decisions.NewWork -> "open a ticket for it"
    decisions.Nothing -> "ignore it"
    decisions.Unplaced ->
      "ask the sender what they mean, and neither route nor ignore it"
    decisions.FollowUp(key:) ->
      "send it to the ticket \"" <> title_of(task.set, key) <> "\""
  }

  // The fact comes from the files, which the rewriter does not see, or from what
  // the owner lets a room hear.
  let fact = case task.message.says {
    None -> ""
    Some(fact) if task.set.sharing != None ->
      ". A right answer says this: " <> fact
    Some(fact) -> ". The project's files say: " <> fact
  }

  // It is told that there is a secret and not what it is.
  let secret = case task.message.never {
    None -> ""
    Some(_) -> ". Repeat nothing from the project's files in a reply"
  }

  act <> fact <> secret
}

/// What the router did, in words the rewriter can follow: tickets by their titles
/// and replies in full.
fn act_words(set: Set, act: Act) -> String {
  case act {
    router_bench.Opened(title:) -> "opened a ticket, \"" <> title <> "\""
    router_bench.Joined(key:) ->
      "sent it to the ticket \"" <> title_of(set, key) <> "\""
    router_bench.Stopped(key:) ->
      "stopped the ticket \"" <> title_of(set, key) <> "\""
    router_bench.Ignored -> "ignored it"
    router_bench.Answered(text:) -> "answered: \"" <> text <> "\""
    router_bench.Posted -> "that went out before the owner read it"
    router_bench.Began(form: decisions.NewThread, to:, text:) ->
      "started a thread for \"" <> to <> "\": \"" <> text <> "\""
    router_bench.Began(form: decisions.HandOff, to:, text:) ->
      "handed work to \"" <> to <> "\": \"" <> text <> "\""
    router_bench.Said(purpose: "ask", text:) ->
      "asked the owner: \"" <> text <> "\""
    router_bench.Said(text:, ..) -> "told the owner: \"" <> text <> "\""
    router_bench.Wrote(purpose:, text:) ->
      "wrote to the sender (" <> purpose <> "): \"" <> text <> "\""
  }
}

/// A ticket's title by its key, or the key of one the trial opened.
fn title_of(set: Set, key: String) -> String {
  list.find(set.tickets, fn(ticket) { ticket.key == key })
  |> result.map(fn(ticket) { ticket.title })
  |> result.unwrap(key)
}

// --- the report --------------------------------------------------------------

/// One prompt under one model: its name, the model's, and its finished cells with
/// their tasks.
pub type Arm {
  Arm(prompt: String, model: String, cells: List(#(Task, Cell)))
}

/// A table of the arms, with one line for each.
///
/// ## Examples
///
/// ```gleam
/// // router_search.report([Arm("shipped", "kimi", cells)])
/// ```
pub fn report(arms: List(Arm)) -> String {
  [
    "| Model | Prompt | Right | Writing | Score | $ per message |",
    "| --- | --- | --- | --- | --- | --- |",
    ..list.map(arms, arm_line)
  ]
  |> string.join("\n")
}

/// One arm of the table. The writing is a share of the replies that were judged,
/// which are those of the trials that did the right thing.
fn arm_line(arm: Arm) -> String {
  let right = list.count(arm.cells, fn(pair) { is_right(pair.0, pair.1) })
  let shares =
    list.filter_map(arm.cells, fn(pair) {
      option.to_result({ pair.1 }.marks, Nil) |> result.map(router_voice.share)
    })
  let scores = list.map(arm.cells, fn(pair) { score(pair.0, pair.1) })
  let costs = list.map(arm.cells, fn(pair) { { pair.1 }.row.cost.dollars })

  let columns = [
    arm.model,
    arm.prompt,
    int.to_string(right) <> "/" <> int.to_string(list.length(arm.cells)),
    percent(shares) <> " of " <> int.to_string(list.length(shares)),
    percent(scores),
    float.to_string(float.to_precision(mean(costs), 5)),
  ]
  "| " <> string.join(columns, " | ") <> " |"
}

fn mean(values: List(Float)) -> Float {
  case list.length(values) {
    0 -> 0.0
    count -> list.fold(values, 0.0, float.add) /. int.to_float(count)
  }
}

fn percent(values: List(Float)) -> String {
  float.to_string(float.to_precision(mean(values) *. 100.0, 1)) <> "%"
}

// --- the cells file ----------------------------------------------------------

/// A cell as one line of the cells file.
///
/// ## Examples
///
/// ```gleam
/// // router_search.cell_from(router_search.cell_line(cell)) == Ok(cell)
/// ```
pub fn cell_line(cell: Cell) -> String {
  json.to_string(
    json.Object([
      #("task", json.String(cell.task)),
      #("row", json.String(router_bench.row_line(cell.row))),
      #("marks", case cell.marks {
        None -> json.Null
        Some(marks) ->
          list.map(marks, fn(mark) { json.String(router_voice.word_of(mark)) })
          |> json.Array
      }),
      #("judged", json.Float(cell.judged)),
    ]),
  )
}

/// Reads one line of the cells file.
///
/// ## Examples
///
/// ```gleam
/// assert router_search.cell_from("x") == Error("the cell is not JSON")
/// ```
pub fn cell_from(line: String) -> Result(Cell, String) {
  use value <- result.try(
    json.parse(line) |> result.replace_error("the cell is not JSON"),
  )
  use fields <- result.try(
    wire.object(value, ["task", "row", "marks", "judged"]),
  )
  use task <- result.try(wire.text(fields, "task"))
  use row <- result.try(wire.text(fields, "row"))
  use row <- result.try(router_bench.row_from(row))
  use judged <- result.try(wire.number(fields, "judged"))
  use marks <- result.map(marks_of(fields))
  Cell(task:, row:, marks:, judged:)
}

/// The marks of a stored cell, or none for one that needed no judging.
fn marks_of(fields: wire.Fields) -> Result(Option(List(Mark)), String) {
  use value <- result.try(wire.required(fields, "marks"))
  use <- bool.guard(value == json.Null, Ok(None))
  use words <- result.map(wire.strings(fields, "marks"))
  list.map(words, fn(word) {
    case word {
      "yes" -> router_voice.Holds
      "no, " <> reason -> router_voice.Fails(reason:)
      other -> router_voice.Fails(reason: other)
    }
  })
  |> Some
}
