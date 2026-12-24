//// The one-call-at-a-time investigation hint: after a run has asked for
//// several searches, or made a longer unbroken run of searches and file
//// reads, one call at a time, the next settled result carries one line naming
//// `code_mode` and `cap/lsp`.
////
//// ## Flow
////
//// `line_for` asks `probe_of` what the call is, then counts: `count_searches`
//// over the whole window, and `unbroken_run` back to the last call that did
//// something else. `shell_probe` classifies a shell command by blanking its
//// quotes (`blank_quotes`) and judging each stage of the pipe that is left.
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
//// Two kinds of call, with a threshold each. A **search** is the `grep` tool,
//// or a `bash` that runs `rg`, `grep`, `find` or a read-only `git` or `gh`
//// verb. Three of them anywhere in the window are a batch, because nothing
//// but the answer was wanted from any of them.
////
//// A **read** is `fs_read` of a workspace path, or a `bash` that only prints
//// (`cat`, `ls`, `head`, `sed -n`). A read is weaker evidence: `fs_read` is
//// where an edit's anchors come from, so a session that reads and edits in
//// turn is working as intended. Reads therefore count only in an unbroken
//// run, and five calls long: an edit, a build or a `code_mode` program ends
//// the run, and so does a new message from the user.
////
//// A pipe whose later stages only filter (`rg -n foo src | head`) is still
//// the search it starts with. A build, a redirect to a file, a mutation and a
//// script of several commands are none of these and never carry the hint,
//// which is what keeps it off a session that is actually doing work. The
//// decision is a pure function of the call and the newest messages, so every
//// rule here is asserted without a session.

import core/json
import core/message.{
  type AgentMessage, type ToolCall, AssistantMessage, AssistantToolCall,
  ToolResultImage, ToolResultMessage, ToolResultText, UserMessage,
}
import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The text every hint carries, which is also what the guard looks for in
/// the branch to know it has already spoken in this window.
pub const marker = "loom code-mode hint:"

/// What a call asks of the workspace, as far as the hint is concerned.
pub type Probe {
  /// Looks something up: a text search, a file search, or a read-only `git`
  /// or `gh` query.
  Search

  /// Prints a file or a directory, which may be the first half of an edit.
  Read

  /// Anything else: a build, an edit, a mutation, a script, `code_mode`.
  Work
}

/// How many searches make a batch. Three: one lookup is an answer, two
/// is a second look, and a third is a pattern the model would have written
/// as one program had it looked at the run instead of the call.
pub const after = 3

/// How many searches and reads in an unbroken run make a batch. Five, because
/// an edit that touches a few files opens with that many reads for its anchors
/// and is not an investigation.
pub const run_after = 5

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

  // Only a probe carries the line: telling the `code_mode` program that
  // follows a batch of searches to use `code_mode` would be absurd. The hint is
  // also said once, so a line already in the window, or taken by another call
  // of this batch, leaves nothing to say.
  let probe = probe_of(call)
  use <- bool.guard(
    probe == Work || already_pending || already_said(recent),
    "",
  )

  // A read never completes a batch of searches by itself. The two counts are
  // separate so that a file opened between edits stays quiet.
  let searches = case probe {
    Search -> count_searches(call, recent)
    Read | Work -> 0
  }

  // Either count makes a batch. The run is counted for a search too, so that a
  // search which ends a run of reads carries the line.
  case searches >= after || unbroken_run(call, recent) >= run_after {
    True -> hint
    False -> ""
  }
}

const hint =
  "loom code-mode hint: your last several calls were single read-only searches or file reads, one at a time. Those belong in one code_mode program, which runs them together and keeps each probe's own failure (`cap/search`, `cap/fs`, `cap/git`, `cap/proc`); where a language server is configured, a question about a symbol - its definition, references, callers or diagnostics - is one `cap/lsp` call, which answers from the server rather than from a grep. `fs_read` is still right for a file you are about to edit, because its anchors are what `fs_edit` needs."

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

/// Counts the searches among the recent messages, plus `call` itself, which
/// its caller has already found to be one. Results decide nothing here: a
/// search that failed was still a search the model sent on its own.
fn count_searches(call: ToolCall, messages: List(AgentMessage)) -> Int {
  let earlier =
    messages
    |> list.flat_map(calls_of)
    |> list.count(fn(made) { made.id != call.id && probe_of(made) == Search })

  earlier + 1
}

/// Counts the probes since the last call that was something else, plus `call`
/// itself. A message from the user ends the run too, because reads for a new
/// question do not continue the ones made for the last.
fn unbroken_run(call: ToolCall, newest_first: List(AgentMessage)) -> Int {
  newest_first
  |> list.take_while(fn(message) {
    case message {
      UserMessage(..) -> False
      _ -> True
    }
  })
  |> list.flat_map(fn(message) { list.reverse(calls_of(message)) })
  |> list.filter(fn(made) { made.id != call.id })
  |> list.take_while(fn(made) { probe_of(made) != Work })
  |> list.length
  |> int.add(1)
}

/// The tool calls one message made, in the order the model wrote them.
fn calls_of(message: AgentMessage) -> List(ToolCall) {
  case message {
    AssistantMessage(content:, ..) ->
      list.filter_map(content, fn(block) {
        case block {
          AssistantToolCall(call:) -> Ok(call)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}

/// What `call` is to the hint. `fs_read` of a `cap://` page or any other
/// scheme is `Work`: reading a capability's page is how a `code_mode` program
/// begins, and the hint must not interrupt the thing it asks for.
///
/// ## Examples
///
/// ```gleam
/// // shell_nudge.probe_of(bash_call("rg -n foo src | head")) == Search
/// // shell_nudge.probe_of(bash_call("cat README.md")) == Read
/// // shell_nudge.probe_of(bash_call("make check | tail")) == Work
/// ```
///
pub fn probe_of(call: ToolCall) -> Probe {
  case call.name {
    "grep" -> Search
    "fs_read" ->
      case string_argument(call.arguments, "path") {
        Ok(path) ->
          case string.contains(path, "://") {
            True -> Work
            False -> Read
          }
        Error(Nil) -> Work
      }
    "bash" ->
      string_argument(call.arguments, "command")
      |> result.map(shell_probe)
      |> result.unwrap(Work)
    _ -> Work
  }
}

/// A string argument of a call, by name.
fn string_argument(
  arguments: json.JsonValue,
  name: String,
) -> Result(String, Nil) {
  case arguments {
    json.Object(fields:) ->
      case list.key_find(fields, name) {
        Ok(json.String(text)) -> Ok(text)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Classifies a shell command by its first stage, provided every later stage
/// of the pipe only filters.
///
/// Quoted text is blanked first, so the alternation in `rg "a|b"` is not read
/// as a pipe. What is left is refused on any character that composes commands
/// or writes a file. This is advice and not a permission check: a command it
/// misjudges costs one sentence, never authority.
fn shell_probe(command: String) -> Probe {
  let plain =
    blank_quotes(string.to_graphemes(string.trim(command)), Bare, "")
    |> string.replace("2>/dev/null", "")
    |> string.replace("2>&1", "")

  // Everything here either starts a second command or writes somewhere. `||`
  // is caught below, where it leaves an empty stage.
  use <- bool.guard(
    list.any([">", "<", ";", "&", "\n", "`", "$("], string.contains(plain, _)),
    Work,
  )

  let stages =
    string.split(plain, on: "|")
    |> list.map(fn(stage) {
      list.filter(string.split(stage, on: " "), fn(word) { word != "" })
    })

  // The first stage says what was asked for; the rest may only narrow it.
  case stages {
    [first, ..rest] ->
      case list.all(rest, only_filters) {
        True -> command_probe(first)
        False -> Work
      }
    [] -> Work
  }
}

/// Where a scan of a shell command stands.
type Quoting {
  /// Outside quotes, where metacharacters mean something.
  Bare

  /// Inside single quotes, where nothing does.
  Single

  /// Inside double quotes, where a substitution still runs.
  Double
}

/// Replaces quoted text with one `q` per character, so that words and stages
/// can be split on what the shell itself would split on. A backtick or `$`
/// survives double quotes, because a substitution there runs a command.
fn blank_quotes(
  graphemes: List(String),
  quoting: Quoting,
  done: String,
) -> String {
  case graphemes, quoting {
    [], _ -> done

    // An escaped character is itself and never a delimiter, except in single
    // quotes, where a backslash is ordinary.
    ["\\", _, ..rest], Bare | ["\\", _, ..rest], Double ->
      blank_quotes(rest, quoting, done <> "q")

    ["'", ..rest], Bare -> blank_quotes(rest, Single, done)
    ["'", ..rest], Single -> blank_quotes(rest, Bare, done)
    ["\"", ..rest], Bare -> blank_quotes(rest, Double, done)
    ["\"", ..rest], Double -> blank_quotes(rest, Bare, done)

    ["`", ..rest], Double -> blank_quotes(rest, Double, done <> "`")
    ["$", "(", ..rest], Double -> blank_quotes(rest, Double, done <> "$(")

    [grapheme, ..rest], Bare -> blank_quotes(rest, Bare, done <> grapheme)
    [_, ..rest], Single | [_, ..rest], Double ->
      blank_quotes(rest, quoting, done <> "q")
  }
}

/// What one command, already split into words, asks for.
fn command_probe(words: List(String)) -> Probe {
  case words {
    ["rg", ..] | ["grep", ..] -> Search
    ["find", ..arguments] ->
      case list.any(arguments, list.contains(find_actions, _)) {
        True -> Work
        False -> Search
      }
    ["git", ..rest] ->
      case git_is_read_only(rest) {
        True -> Search
        False -> Work
      }
    ["gh", ..rest] ->
      case gh_is_read_only(rest) {
        True -> Search
        False -> Work
      }

    // `sed` prints with `-n` and rewrites its file with `-i`.
    ["sed", "-n", ..rest] ->
      case list.any(rest, string.starts_with(_, "-i")) {
        True -> Work
        False -> Read
      }
    [program, ..] ->
      case list.contains(printers, program) {
        True -> Read
        False -> Work
      }
    [] -> Work
  }
}

/// Whether one stage of a pipe does nothing but narrow or count what reaches
/// it. An empty stage is what `||` leaves behind, and is refused.
fn only_filters(words: List(String)) -> Bool {
  case words {
    ["sed", "-n", ..] -> True
    [program, ..] -> list.contains(filters, program)
    [] -> False
  }
}

// The programs that print a file or a directory and do nothing else.
const printers = ["cat", "head", "tail", "ls", "wc", "stat", "file", "tree"]

// The programs that narrow a stream. `sort` is here although `-o` writes a
// file, because nobody ends an investigation with it. `awk`, `xargs` and
// `python` are absent: each can run a program of its own.
const filters = [
  "head", "tail", "wc", "sort", "uniq", "cut", "tr", "grep", "rg", "jq", "cat",
]

// The `find` expressions that act on what they match.
const find_actions = [
  "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf", "-fls",
]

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
