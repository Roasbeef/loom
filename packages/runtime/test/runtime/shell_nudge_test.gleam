//// The investigation hint: what counts as a search or a read, when a run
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
import runtime/shell_nudge.{Read, Search, Work}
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

fn read(id: String) -> ToolCall {
  call(id, "fs_read", json.Object([#("path", json.String("src/a.gleam"))]))
}

fn edit(id: String) -> ToolCall {
  call(id, "fs_edit", json.Object([#("path", json.String("src/a.gleam"))]))
}

fn probe(command: String) -> shell_nudge.Probe {
  shell_nudge.probe_of(bash("b", command))
}

// --- what counts ------------------------------------------------------------

pub fn a_search_is_grep_or_one_read_only_query_test() {
  assert shell_nudge.probe_of(grep("g")) == Search
  list.each(
    [
      "git log --oneline -5", "git -C ../repo status", "gh pr view 4912",
      "gh api repos/o/r/commits", "  rg -l SERAPH_USERS .", "grep -rn foo src",
      "find . -name '*.gleam'",
    ],
    fn(command) {
      assert probe(command) == Search as command
    },
  )
}

pub fn a_read_is_fs_read_or_a_command_that_only_prints_test() {
  assert shell_nudge.probe_of(read("r")) == Read
  list.each(
    ["cat README.md", "ls -la src", "head -50 a.txt", "sed -n '1,80p' a.txt"],
    fn(command) {
      assert probe(command) == Read as command
    },
  )
}

pub fn a_pipe_that_only_filters_is_what_it_starts_with_test() {
  assert probe("git log | head -5") == Search
  assert probe("rg -n foo src 2>/dev/null | sort | uniq -c") == Search
  assert probe("cat a.txt | grep foo") == Read
  assert probe("rg foo | xargs rm") == Work
  assert probe("cat a.py | python3") == Work
  assert probe("make check | tail") == Work
  assert probe("rg foo || make") == Work
}

// The shell does not see a metacharacter inside quotes, and neither does the
// classifier; a substitution inside double quotes still runs a command.
pub fn quoted_text_is_not_read_as_shell_syntax_test() {
  assert probe("rg \"foo|bar\" src") == Search
  assert probe("rg 'a -> b; c' src") == Search
  assert probe("rg foo\\|bar src") == Search
  assert probe("rg \"$(make list)\" src") == Work
  assert probe("rg \"`make list`\" src") == Work
  assert probe("rg '$(literal)' src") == Search
}

pub fn a_build_a_script_and_a_mutation_are_work_test() {
  list.each(
    [
      "", "make check", "gleam test", "gh pr list > out.txt",
      "cd ../repo && git status", "git status\nmake test", "git status & make",
      "find . -name x -delete", "sed -i s/a/b/ a.txt", "sed -n -i p a.txt",
      "git add .", "git commit -m x", "git -C ../repo commit -m x", "git push",
      "git worktree add ../x -b y", "gh pr create --fill", "gh pr merge 1",
      "gh api -X POST /repos",
      // The verbs that write with a flag are out of the table entirely.
      "git branch", "git branch -D x", "git tag v1", "git reflog expire --all",
    ],
    fn(command) {
      assert probe(command) == Work as command
    },
  )
}

// Reading a capability's page is how a code_mode program begins.
pub fn other_tools_and_capability_pages_are_work_test() {
  let page =
    call("c", "fs_read", json.Object([#("path", json.String("cap://search"))]))
  assert shell_nudge.probe_of(page) == Work
  assert shell_nudge.probe_of(edit("c")) == Work
  assert shell_nudge.probe_of(call("c", "code_mode", json.Object([]))) == Work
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

/// A history, newest first, of one settled turn per call.
fn settled(calls: List(ToolCall)) -> List(AgentMessage) {
  list.flat_map(list.reverse(calls), fn(made) {
    [result(made.id, "ok"), turn([made])]
  })
}

pub fn a_fifth_probe_in_an_unbroken_run_says_it_test() {
  let four = [read("1"), bash("2", "ls src"), grep("3"), read("4")]
  assert shell_nudge.line(read("5"), settled(list.drop(four, 1))) == ""
  assert shell_nudge.line(read("5"), settled(four)) != ""
}

// Reading a file and then editing it is the work itself, however many files
// it goes on for.
pub fn an_edit_between_reads_ends_the_run_test() {
  let history =
    settled([
      read("1"),
      read("2"),
      read("3"),
      edit("4"),
      read("5"),
      read("6"),
      edit("7"),
    ])
  assert shell_nudge.line(read("8"), history) == ""
}

pub fn a_new_user_message_ends_the_run_test() {
  let four = settled([read("1"), read("2"), read("3"), read("4")])
  assert shell_nudge.line(read("5"), [fake.user("and this?"), ..four]) == ""
}

// Two searches and a read are three probes and neither kind of batch.
pub fn a_read_does_not_complete_a_batch_of_searches_test() {
  let history = settled([grep("1"), grep("2"), grep("3")])
  assert shell_nudge.line(read("4"), history) == ""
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
