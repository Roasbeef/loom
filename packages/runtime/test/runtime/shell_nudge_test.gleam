//// The shell-only investigation hint: what counts as a lookup, when a run
//// of them becomes a batch worth a word, and that the word is said once per
//// window. The driven half sends three `grep` calls one at a time through a
//// real session and checks the third result carries the line and the fourth
//// does not.

import core/clock
import core/json
import core/message.{
  type AgentMessage, type ToolCall, AssistantMessage, AssistantToolCall,
  ToolCall, ToolResultMessage, ToolResultText,
}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import machine/operation.{ReplaySafe}
import machine/strand.{StrandConfiguration}
import runtime/api
import runtime/shell_nudge
import runtime/supervisor
import session/session
import support/fake
import support/harness
import support/recorder

fn call(id: String, name: String, arguments: json.JsonValue) -> ToolCall {
  ToolCall(id:, name:, arguments:, thought_signature: None, namespace: None)
}

fn bash(id: String, command: String) -> ToolCall {
  call(id, "bash", json.Object([#("command", json.String(command))]))
}

fn grep(id: String) -> ToolCall {
  call(
    id,
    "grep",
    json.Object([
      #("pattern", json.String("SERAPH_USERS")),
      #("path", json.String("charts")),
    ]),
  )
}

fn turn(calls: List(ToolCall)) -> AgentMessage {
  let assert AssistantMessage(..) as base = fake.tool_use("again", [], 1)
  AssistantMessage(
    ..base,
    content: list.map(calls, fn(made) { AssistantToolCall(call: made) }),
  )
}

fn result(id: String, text: String) -> AgentMessage {
  ToolResultMessage(
    tool_call_id: id,
    tool_name: "bash",
    content: [ToolResultText(text: text, text_signature: None)],
    details: None,
    usage: None,
    added_tool_names: None,
    is_error: False,
    timestamp: 0,
  )
}

// --- what counts as a lookup ------------------------------------------------

pub fn grep_and_a_bare_git_gh_or_rg_command_are_lookups_test() {
  assert shell_nudge.is_lookup(grep("g"))
  assert shell_nudge.is_lookup(bash("b1", "git log --oneline -5"))
  assert shell_nudge.is_lookup(bash("b2", "gh pr view 4912"))
  assert shell_nudge.is_lookup(bash("b3", "  rg -l SERAPH_USERS ."))
}

pub fn a_build_a_pipe_and_any_other_command_are_not_lookups_test() {
  assert !shell_nudge.is_lookup(bash("b1", "make check"))
  assert !shell_nudge.is_lookup(bash("b2", "git log | head -5"))
  assert !shell_nudge.is_lookup(bash("b3", "gh pr list > out.txt"))
  assert !shell_nudge.is_lookup(bash("b4", "cd ../repo && git status"))
  assert !shell_nudge.is_lookup(bash("b5", "gleam test"))
  assert !shell_nudge.is_lookup(bash("b6", ""))
  // A second line is a script, not a lookup.
  assert !shell_nudge.is_lookup(bash("b7", "git status\nmake test"))
}

// A mutation stays in the shell: the hint is about reads, and the prompt
// says mutations do not move.
pub fn mutating_git_and_gh_commands_are_not_lookups_test() {
  assert !shell_nudge.is_lookup(bash("m1", "git add ."))
  assert !shell_nudge.is_lookup(bash("m2", "git commit -m x"))
  assert !shell_nudge.is_lookup(bash("m3", "git push"))
  assert !shell_nudge.is_lookup(bash("m4", "gh pr create --fill"))
  assert !shell_nudge.is_lookup(bash("m5", "gh pr merge 1"))
  assert !shell_nudge.is_lookup(bash("m6", "git worktree add ../x -b y"))
  // The verbs that write with a flag are out of the table entirely.
  assert !shell_nudge.is_lookup(bash("m7", "git branch -D x"))
  assert !shell_nudge.is_lookup(bash("m8", "git tag v1"))
  assert !shell_nudge.is_lookup(bash("m9", "git reflog expire --all"))
  assert !shell_nudge.is_lookup(bash("m10", "git branch"))
  // The flags before the subcommand are skipped, so the verb still decides.
  assert shell_nudge.is_lookup(bash("r1", "git -C ../repo status"))
  assert shell_nudge.is_lookup(bash("r2", "git -C ../repo commit -m x"))
    == False
  assert shell_nudge.is_lookup(bash("r3", "gh pr view 4912"))
  assert shell_nudge.is_lookup(bash("r4", "gh api repos/o/r/commits"))
  assert !shell_nudge.is_lookup(bash("r5", "gh api -X POST /repos"))
}

pub fn other_tools_are_never_lookups_test() {
  assert !shell_nudge.is_lookup(call("c", "fs_read", json.Object([])))
  assert !shell_nudge.is_lookup(call("c", "code_mode", json.Object([])))
}

// --- when the hint is said --------------------------------------------------

// The count includes the call being cleared, so a first or second lookup
// in a run says nothing: one is an answer and two is a second look.
pub fn no_fewer_than_three_lookups_says_nothing_test() {
  let current = grep("now")
  assert shell_nudge.line(current, []) == ""
  let one = [result("r1", "one"), turn([grep("c1")])]
  assert shell_nudge.line(current, one) == ""
}

pub fn a_third_lookup_says_it_once_test() {
  let current = grep("now")
  let two =
    list.flatten([
      [result("r2", "two"), turn([grep("c2")])],
      [result("r1", "one"), turn([grep("c1")])],
    ])
  let line = shell_nudge.line(current, two)
  assert string.contains(line, shell_nudge.marker)
  assert string.contains(line, "code_mode")
  assert string.contains(line, "cap/lsp")
}

// The hint belongs to a lookup. A build or a code_mode program after three
// lookups is not told to use code_mode.
pub fn a_non_lookup_call_after_three_lookups_says_nothing_test() {
  let two =
    list.flatten([
      [result("r2", "two"), turn([grep("c2")])],
      [result("r1", "one"), turn([grep("c1")])],
    ])
  assert shell_nudge.line(grep("now"), two) != ""
  assert shell_nudge.line(bash("now", "make check"), two) == ""
  assert shell_nudge.line(call("now", "code_mode", json.Object([])), two) == ""
}

// Once the branch carries the line, the next settlement says nothing — the
// count is still over the threshold and the hint still stays quiet.
// Two concurrent lookups cleared in one pass both read the branch before
// either has a result in it, so the second is told the hint is taken.
pub fn a_hint_already_pending_is_not_said_twice_test() {
  let current = grep("now")
  let two =
    list.flatten([
      [result("r2", "two"), turn([grep("c2")])],
      [result("r1", "one"), turn([grep("c1")])],
    ])
  assert shell_nudge.line_for(current, two, already_pending: True) == ""
  assert shell_nudge.line_for(current, two, already_pending: False) != ""
}

pub fn a_hint_already_in_the_branch_is_not_repeated_test() {
  let current = grep("now")
  let said = result("r0", "ok\n\n" <> shell_nudge.text())
  let history =
    list.flatten([
      [said],
      [result("r2", "two"), turn([grep("c2")])],
      [result("r1", "one"), turn([grep("c1")])],
    ])
  assert shell_nudge.line(current, history) == ""
}

// A build or an edit beside the lookups adds nothing to the count: it is
// not a lookup, and its presence is not what the hint is about.
pub fn a_non_lookup_call_beside_them_is_not_counted_test() {
  let current = grep("now")
  let history =
    list.flatten([
      [result("r2", "two"), turn([bash("m", "make check")])],
      [result("r1", "one"), turn([grep("c1")])],
    ])
  assert shell_nudge.line(current, history) == ""
}

// The assistant turn that made the call being cleared is already in the
// branch. The call itself is skipped by id, so one lookup is one lookup
// and not two: one settled lookup plus the current call is two, and two
// is below the threshold.
pub fn the_call_being_cleared_is_not_counted_twice_test() {
  let current = grep("now")
  let history =
    list.flatten([
      [turn([current])],
      [result("r1", "one"), turn([grep("c1")])],
    ])
  assert shell_nudge.line(current, history) == ""
}

// --- the same thing, driven through a real session --------------------------

// Four `grep` calls, one per turn. The third result carries the line, the
// fourth does not, and the tool's own output is untouched in both.
pub fn the_third_lookup_carries_the_line_and_the_fourth_does_not_test() {
  let rec = recorder.start()
  let assert Ok(sess) =
    session.open_memory(clock.stepping(from: 1_000_000, by: 7))
    as "the memory session must open"
  let eff =
    fake.effects(
      rec,
      clock.stepping(from: 2_000_000, by: 25),
      [#("grep", ReplaySafe)],
      fn(spec) {
        case fake.turn(spec) {
          n if n < 4 ->
            fake.Reply(fake.tool_use(
              "searching",
              [#("c" <> int.to_string(n), "grep")],
              3,
            ))
          _ -> fake.Reply(fake.answer("done", 3))
        }
      },
      fn(_run) {
        fake.ToolReply(
          text: "matching lines as path:line:text",
          is_error: False,
          terminate: False,
        )
      },
    )
  let configuration =
    StrandConfiguration(..harness.configuration(), active_tool_names: [
      "code_mode",
      "bash",
      "grep",
      "fs_read",
    ])
  let options =
    api.Options(
      ..api.default_options(configuration),
      poll_interval_ms: 50,
      idle_poll_interval_ms: 50,
      tolerance: supervisor.Tolerance(intensity: 10_000, period: 10),
    )
  let assert Ok(rt) = api.open(sess, eff, options)
    as "the session tree must boot"
  let assert Ok(op) =
    api.prompt(rt, [fake.user("find where SERAPH_USERS is set")])
    as "the prompt must be accepted"
  let assert Ok(_last) = api.await_result(rt, op, within_ms: 15_000)
    as "the run must end"

  let results =
    harness.final_projection(sess)
    |> list.filter(string.starts_with(_, "tool:"))
  assert list.length(results) == 4
  let assert [first, second, third, fourth] = results
  assert !string.contains(first, shell_nudge.marker)
  assert !string.contains(second, shell_nudge.marker)
  assert string.contains(third, shell_nudge.marker)
  assert !string.contains(fourth, shell_nudge.marker)
  // The tool's own output is still there, before the hint.
  assert string.contains(third, "matching lines as path:line:text")
  // One text block, not two: the fingerprint joins blocks with "|", and
  // the hint was folded into the tool's own block.
  assert !string.contains(third, "|")
  process.kill(rt.tree.supervisor)
}

// Two lookups in one turn past the threshold: both clear in the same pass
// and read the same branch, so only one of them may carry the line.
pub fn two_lookups_in_one_turn_carry_the_line_once_test() {
  let rec = recorder.start()
  let assert Ok(sess) =
    session.open_memory(clock.stepping(from: 1_000_000, by: 7))
    as "the memory session must open"
  let eff =
    fake.effects(
      rec,
      clock.stepping(from: 2_000_000, by: 25),
      [#("grep", ReplaySafe)],
      fn(spec) {
        case fake.turn(spec) {
          // Turn 0: one lookup. Turn 1: two lookups in the same batch.
          n if n == 0 -> fake.Reply(fake.tool_use("first", [#("c0", "grep")], 3))
          n if n == 1 ->
            fake.Reply(fake.tool_use(
              "both",
              [#("c1", "grep"), #("c2", "grep")],
              3,
            ))
          _ -> fake.Reply(fake.answer("done", 3))
        }
      },
      fn(_run) {
        fake.ToolReply(text: "lines", is_error: False, terminate: False)
      },
    )
  let configuration =
    StrandConfiguration(..harness.configuration(), active_tool_names: [
      "code_mode", "bash", "grep", "fs_read",
    ])
  let options =
    api.Options(
      ..api.default_options(configuration),
      poll_interval_ms: 50,
      idle_poll_interval_ms: 50,
      tolerance: supervisor.Tolerance(intensity: 10_000, period: 10),
    )
  let assert Ok(rt) = api.open(sess, eff, options)
    as "the session tree must boot"
  let assert Ok(op) = api.prompt(rt, [fake.user("find it")])
    as "the prompt must be accepted"
  let assert Ok(_last) = api.await_result(rt, op, within_ms: 15_000)
    as "the run must end"
  let marked =
    harness.final_projection(sess)
    |> list.filter(string.contains(_, shell_nudge.marker))
  assert list.length(marked) == 1
  process.kill(rt.tree.supervisor)
}

// A host that does not offer `code_mode` is not told to use it. The same
// four lookups with `code_mode` absent from the active tools say nothing.
pub fn a_host_without_code_mode_is_never_told_to_use_it_test() {
  let rec = recorder.start()
  let assert Ok(sess) =
    session.open_memory(clock.stepping(from: 1_000_000, by: 7))
    as "the memory session must open"
  let eff =
    fake.effects(
      rec,
      clock.stepping(from: 2_000_000, by: 25),
      [#("grep", ReplaySafe)],
      fn(spec) {
        case fake.turn(spec) {
          n if n < 4 ->
            fake.Reply(fake.tool_use(
              "searching",
              [#("c" <> int.to_string(n), "grep")],
              3,
            ))
          _ -> fake.Reply(fake.answer("done", 3))
        }
      },
      fn(_run) {
        fake.ToolReply(text: "lines", is_error: False, terminate: False)
      },
    )
  let configuration =
    StrandConfiguration(..harness.configuration(), active_tool_names: [
      "bash", "grep", "fs_read",
    ])
  let options =
    api.Options(
      ..api.default_options(configuration),
      poll_interval_ms: 50,
      idle_poll_interval_ms: 50,
      tolerance: supervisor.Tolerance(intensity: 10_000, period: 10),
    )
  let assert Ok(rt) = api.open(sess, eff, options)
    as "the session tree must boot"
  let assert Ok(op) = api.prompt(rt, [fake.user("find it")])
    as "the prompt must be accepted"
  let assert Ok(_last) = api.await_result(rt, op, within_ms: 15_000)
    as "the run must end"
  let hinted =
    harness.final_projection(sess)
    |> list.filter(string.contains(_, shell_nudge.marker))
  assert hinted == []
  process.kill(rt.tree.supervisor)
}
