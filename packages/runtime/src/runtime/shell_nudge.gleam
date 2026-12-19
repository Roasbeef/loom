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

  // Only a lookup carries the line. A batch of lookups followed by a build,
  // an edit or a `code_mode` program is a run that has left lookups behind,
  // and telling the `code_mode` program to use `code_mode` would be absurd.
  // The hint is also already in the branch in this window, or another call
  // of this batch already took it: either way it is said once.
  case
    !is_lookup(call),
    already_pending || already_said(recent),
    count_lookups(call, recent) >= after
  {
    True, _, _ | _, True, _ -> ""
    False, False, True -> hint
    False, False, False -> ""
  }
}

const hint =
  "loom code-mode hint: several of your last calls were single read-only lookups through bash or grep. Those belong in one code_mode program, which runs them together and keeps each probe's own failure (`cap/git`, `cap/proc`, `cap/search`); where a language server is configured, a question about a symbol - its definition, references, callers or diagnostics - is one `cap/lsp` call, which answers from the server rather than from a grep."

/// The branch says it already, in a settled result, wherever the model is
/// looking. Only the one line is searched for, which is the marker itself.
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

/// Counts the lookup calls among the recent messages, plus `call` itself.
/// Results decide nothing here — a lookup that failed was still a lookup the
/// model sent one call at a time.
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

  // The call being cleared counts as one more, only when it is itself a
  // lookup.
  case is_lookup(call) {
    True -> counted + 1
    False -> counted
  }
}

/// Whether this call is a single read-only lookup: the `grep` tool, or a
/// `bash` running one `rg`, one read-only `git` subcommand or one read-only
/// `gh` verb.
///
/// A mutation (`git add`, `git commit`, `git push`, `gh pr create`), a
/// pipeline, a redirect or a second line is not a lookup: the hint points
/// at `code_mode` for reads, and the prompt keeps mutations in the shell.
///
/// ## Examples
///
/// ```gleam
/// // shell_nudge.is_lookup(bash_call("rg -n foo src")) == True
/// // shell_nudge.is_lookup(bash_call("git commit -m x")) == False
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

/// The `command` string of a `bash` call, which is the only argument shape
/// a lookup can have.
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

/// A command with a pipeline, a redirect or a second line is a shell
/// composition, not a lookup, and the cue for those is the `bash`
/// description's own.
fn is_lookup_command(command: String) -> Bool {
  let trimmed = string.trim(command)

  // One read-only command, with no shell composition after it.
  case
    string.contains(trimmed, "|")
    || string.contains(trimmed, ">")
    || string.contains(trimmed, ";")
    || string.contains(trimmed, "&&")
    || string.contains(trimmed, "\n")
  {
    True -> False
    False -> {
      let words = list.filter(string.split(trimmed, on: " "), fn(w) { w != "" })

      // `rg` is always a lookup; `git` and `gh` are one only for the
      // read-only verbs below.
      case words {
        ["rg", ..] -> True
        ["git", ..rest] -> git_is_read_only(rest)
        ["gh", ..rest] -> gh_is_read_only(rest)
        _ -> False
      }
    }
  }
}

// The `git` subcommands that only read: a commit, a push or an `add` is an
// edit and stays in the shell, where the prompt puts mutations. The verbs
// after them are skipped, so `git -C ../repo status` reads as `status`.
// Deliberately absent: `branch`, `tag` and `reflog`, which write with a
// flag (`git branch -D`, `git tag v1`, `git reflog expire`) and cannot be
// told apart from their reads without parsing the arguments.
const git_read_only = [
  "status", "diff", "log", "show", "blame", "grep", "ls-files", "ls-tree",
  "rev-parse", "rev-list", "describe", "shortlog", "cat-file", "merge-base",
  "name-rev", "for-each-ref", "show-ref",
]

// `gh` reads are a command group and a verb; `status` and `api` stand
// alone. `gh pr create`, `gh pr merge` and `gh issue create` are absent by
// design — those are writes and stay in the shell.
const gh_read_only = [
  ["pr", "view"],
  ["pr", "list"],
  ["pr", "checks"],
  ["pr", "diff"],
  ["issue", "view"],
  ["issue", "list"],
  ["run", "view"],
  ["run", "list"],
  ["release", "view"],
  ["release", "list"],
  ["repo", "view"],
  ["workflow", "view"],
  ["search", "prs"],
  ["search", "issues"],
  ["search", "repos"],
  ["search", "code"],
  ["status"],
  ["api"],
]

/// Whether the words after `git` name a read-only subcommand. Leading
/// flags are skipped, so `git -C ../repo status` still reads as `status`.
fn git_is_read_only(words: List(String)) -> Bool {
  // An empty command and a leading `-C <dir>` say nothing about the verb.
  case words {
    [] -> False
    ["-C", _dir, ..rest] -> git_is_read_only(rest)
    [verb, ..] -> list.contains(git_read_only, verb)
  }
}

/// Whether the words after `gh` name a read-only verb. `gh api` is
/// read-only only with no flag that writes: a plain GET is the default, and
/// `-X`/`--method` (or a field flag, which implies POST) is an API write.
fn gh_is_read_only(words: List(String)) -> Bool {
  let rest = list.drop_while(words, fn(word) { string.starts_with(word, "-") })

  // `--repo owner/name` and the like take a value; drop that pair before
  // the command group so `gh --repo o/r pr view 1` still reads as `pr view`.
  let rest = case rest {
    [flag, _value, ..tail] if flag == "-R" || flag == "--repo" -> tail
    _ -> rest
  }

  // Only a read-only verb, with no write flag after it.
  case rest {
    [] -> False
    ["api", ..args] ->
      !list.any(args, fn(word) {
        word == "-X"
        || word == "--method"
        || word == "-f"
        || word == "-F"
        || word == "--field"
        || word == "--raw-field"
      })
    _ -> list.any(gh_read_only, fn(pair) { gh_pair_matches(pair, rest) })
  }
}

/// Whether a read-only pair is a prefix of the command's words:
/// `["pr", "view"]` matches `pr view 4912`, and `["status"]` matches
/// `status --short`.
fn gh_pair_matches(pair: List(String), words: List(String)) -> Bool {
  case pair, words {
    [], _ -> True
    _, [] -> False
    [expected, ..p_rest], [word, ..w_rest] ->
      expected == word && gh_pair_matches(p_rest, w_rest)
  }
}

/// The one line the model reads.
pub fn text() -> String {
  hint
}
