//// The shell-only investigation hint: after a run has asked for several
//// read-only lookups through `bash` or `grep` one at a time, the next
//// settled result carries one line naming `code_mode` and `cap/lsp`.
////
//// # Why the harness says it and not the tool description
////
//// The prompt already says a batch of reads belongs in one program, and the
//// `bash` and `grep` descriptions carry their own code-mode cue. What a
//// session that is actually working does not see is the shape of its own last
//// few turns: four `rg` calls and two `gh` calls in a row read as six calls,
//// each an obviously correct next step, and whether that counts as a batch is
//// a judgement about the whole run that no single call can make. The harness
//// can count, so it does.
////
//// # Where the line lands, and how often
////
//// The hint is appended to the next *settled tool result*: one text block
//// with the tool's own output, so the result's shape does not change. No
//// second model and no strand is involved, which is what makes this
//// affordable on every settlement. The result is in the branch, so the next
//// clearance finds the marker text there and stays silent: a hint is said
//// once per bounded window, never once per call. A session that keeps the
//// habit long enough for the marker to age out of the window is told again.
////
//// # What is not exact
////
//// The branch is the record for repeating the hint, but the decision is taken
//// when the call is cleared, not when it settles, and two things follow that
//// the branch alone cannot say. A call that settles from an *orphan recovery*
//// carries whatever its live effect held, which after a restart is nothing —
//// so a recovered call can settle without a hint it would have got. And a
//// *replayed* call is decided against a branch that has grown since the first
//// attempt, so it can see a hint where the first saw none. Both are rare,
//// neither misleads the model, and neither is worth a durable cell: the hint
//// is an aside beside the result, not part of the result.
////
//// # What counts
////
//// Only a tool call that is plainly a read-only lookup: the `grep` tool, or
//// `bash` whose command starts with `git`, `gh` or `rg`. A build, a test run,
//// an edit-then-test loop and anything with a pipe or a redirect is *not* a
//// lookup and never counts, which is what keeps the hint off a session that
//// is actually doing work. The decision is a pure function of the call and
//// the newest messages, so every rule here is asserted without a session.

import core/json
import core/message.{
  type AgentMessage, type ToolCall, AssistantMessage, AssistantToolCall,
  ToolResultImage, ToolResultMessage, ToolResultText,
}
import gleam/list
import gleam/string

/// The text every hint carries, which is also what the guard looks for in
/// the branch to know it has already spoken in this window.
pub const marker = "loom code-mode hint:"

/// How many lookup calls make a batch. Three: one lookup is an answer, two
/// is a second look, and a third is a pattern the model would have written
/// as one program had it looked at the run instead of the call.
pub const after = 3

/// How many of the branch's newest messages the guard counts over. The same
/// bound `runtime/repeat_guard` reads, and for the same reason: a long
/// session must cost the same per settlement as a short one.
pub const window = 64

/// The hint for `call` given the branch's messages newest first, or `""`
/// when nothing is due.
///
/// ## Examples
///
/// ```gleam
/// assert shell_nudge.line(search_call, []) == ""
/// ```
///
pub fn line(call: ToolCall, newest_first: List(AgentMessage)) -> String {
  line_for(call, newest_first, already_pending: False)
}

/// As `line`, plus the one thing a branch cannot say: whether another call
/// already dispatched in this batch is carrying the same line.
///
/// Two concurrent lookups cleared in one pass both read the same branch —
/// neither has settled, so neither has a result in it — and both would carry
/// the line. `already_pending` is the caller's answer, from the live effects
/// it holds; the hint is spent on the first and the second gets nothing.
///
/// ## Examples
///
/// ```gleam
/// // shell_nudge.line_for(call, messages, already_pending: True) == ""
/// ```
///
pub fn line_for(
  call: ToolCall,
  newest_first: List(AgentMessage),
  already_pending already_pending: Bool,
) -> String {
  let recent = list.take(newest_first, window)

  // The hint is already in the branch in this window, or another call of
  // this batch already took it: say it once.
  case already_pending || already_said(recent) {
    True -> ""
    False ->
      case count_lookups(call, recent) >= after {
        True -> hint
        False -> ""
      }
  }
}

const hint =
  "loom code-mode hint: several of your last calls were single read-only lookups through bash or grep. Those belong in one code_mode program, which runs them together and keeps each probe's own failure (`cap/git`, `cap/proc`, `cap/search`); where a language server is configured, a question about a symbol - its definition, references, callers or diagnostics - is one `cap/lsp` call, which answers from the server rather than from a grep."

// The branch says it already, in a settled result, wherever the model is
// looking. Only the one line is searched for, which is the marker itself.
fn already_said(messages: List(AgentMessage)) -> Bool {
  list.any(messages, fn(message) {
    case message {
      ToolResultMessage(content:, ..) ->
        list.any(content, fn(block) {
          case block {
            ToolResultText(text:, ..) -> string.contains(text, marker)
            ToolResultImage(..) -> False
          }
        })
      _ -> False
    }
  })
}

// Counts the lookup calls among the recent messages, plus `call` itself.
// Results decide nothing here — a lookup that failed was still a lookup the
// model sent one call at a time.
fn count_lookups(call: ToolCall, messages: List(AgentMessage)) -> Int {
  let counted =
    list.fold(messages, 0, fn(total, message) {
      case message {
        AssistantMessage(content:, ..) ->
          total
          + list.fold(content, 0, fn(inner, block) {
            case block {
              AssistantToolCall(call: made) ->
                case made.id == call.id, is_lookup(made) {
                  True, _ -> inner
                  False, True -> inner + 1
                  False, False -> inner
                }
              _ -> inner
            }
          })
        _ -> total
      }
    })
  case is_lookup(call) {
    True -> counted + 1
    False -> counted
  }
}

/// Whether this call is a single read-only lookup: the `grep` tool, or
/// `bash` running exactly one `git`, `gh` or `rg` command.
///
/// ## Examples
///
/// ```gleam
/// // shell_nudge.is_lookup(bash_call("rg -n foo src")) == True
/// // shell_nudge.is_lookup(bash_call("make check | tail")) == False
/// ```
///
pub fn is_lookup(call: ToolCall) -> Bool {
  case call.name {
    "grep" -> True
    "bash" ->
      case bash_command(call.arguments) {
        Ok(command) -> is_lookup_command(command)
        Error(_) -> False
      }
    _ -> False
  }
}

fn bash_command(arguments: json.JsonValue) -> Result(String, Nil) {
  case arguments {
    json.Object(fields:) ->
      case list.key_find(fields, "command") {
        Ok(json.String(text)) -> Ok(text)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

// A command with a pipeline or a redirect is a shell composition, not a
// lookup, and the cue for those is the `bash` description's own.
fn is_lookup_command(command: String) -> Bool {
  let trimmed = string.trim(command)
  case
    string.contains(trimmed, "|")
    || string.contains(trimmed, ">")
    || string.contains(trimmed, ";")
    || string.contains(trimmed, "&&")
  {
    True -> False
    False ->
      case string.split(trimmed, on: " ") |> first_word {
        "git" | "gh" | "rg" -> True
        _ -> False
      }
  }
}

fn first_word(words: List(String)) -> String {
  case words {
    [] -> ""
    [first, ..rest] ->
      case first {
        "" -> first_word(rest)
        _ -> first
      }
  }
}

/// The one line the model reads.
pub fn text() -> String {
  hint
}
