//// `loom project`: what the launcher accepts before it starts any daemon, and
//// what each subcommand prints for the reply it gets. Neither needs a daemon,
//// so both are tested on the parser and on the pure function the runner prints
//// through.

import core/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/project_board as board
import tui
import tui/daemon/protocol

fn reply(fields: List(#(String, String))) -> json.JsonValue {
  json.Object(list.map(fields, fn(each) { #(each.0, json.String(each.1)) }))
}

fn ticket(stage: String, id: String, title: String) -> json.JsonValue {
  reply([#("stage", stage), #("id", id), #("title", title)])
}

pub fn the_three_subcommands_parse_test() {
  assert tui.launch_project(["init"]) == Ok(tui.ProjectInit(None, None, None))
  assert tui.launch_project(["board"]) == Ok(tui.ProjectBoard)
  assert tui.launch_project(["post", "fix the flaky test"])
    == Ok(tui.ProjectPost("fix the flaky test"))
}

pub fn the_flags_every_local_command_takes_are_accepted_test() {
  assert tui.launch_project(["init", "--config", "loom.toml"])
    == Ok(tui.ProjectInit(None, None, None))
  assert tui.launch_project(["post", "fix it", "--config", "loom.toml"])
    == Ok(tui.ProjectPost("fix it"))
}

pub fn a_refusal_carries_the_usage_test() {
  // A post needs its text, a verb must be one of the three, and a flag the
  // launcher does not know is refused with the same usage.
  let assert Error(missing) = tui.launch_project(["post"])
  assert string.contains(missing, "usage: loom project")
  let assert Error(unknown) = tui.launch_project(["frobnicate"])
  assert string.contains(unknown, "usage: loom project")
  let assert Error(bare) = tui.launch_project([])
  assert string.contains(bare, "usage: loom project")
  let assert Error(flag) = tui.launch_project(["init", "--no-such-flag"])
  assert string.contains(flag, "usage: loom project")
}

pub fn init_prints_the_project_and_its_router_test() {
  let created =
    reply([
      #("project", "p-1a2b3c"),
      #("workspace", "/work/repo"),
      #("router_session", "01a1-router"),
    ])
  assert tui.project_reply_text(tui.ProjectInit(None, None, None), created)
    == "project p-1a2b3c ready for /work/repo; router session 01a1-router"
}

pub fn init_takes_a_model_profile_test() {
  assert tui.launch_project(["init", "--model-profile", "codex"])
    == Ok(tui.ProjectInit(None, None, Some("codex")))
  let assert Error(words) =
    tui.launch_project(["init", "--model-profile", "--check", "make"])
  assert string.contains(words, "--model-profile")
}

// The reply names the profile the project is on. When that is not the one asked
// for, the words say so, since the flag would otherwise look as if it worked.
pub fn init_says_which_profile_the_project_is_on_test() {
  let says = fn(wanted, profile) {
    tui.project_reply_text(
      tui.ProjectInit(None, None, wanted),
      json.Object(profile),
    )
  }
  let on = fn(name) { [#("profile", json.String(name))] }

  assert string.ends_with(
    says(Some("codex"), on("codex")),
    "; model profile codex",
  )
  assert string.ends_with(says(None, on("codex")), "; model profile codex")
  assert string.ends_with(
    says(None, [#("profile", json.Null)]),
    "router session ",
  )

  let kept = says(Some("codex"), on("gemini"))
  assert string.contains(kept, "stays on model profile gemini")
  assert string.contains(kept, "/profile codex")
  assert string.contains(
    says(Some("codex"), [#("profile", json.Null)]),
    "stays on the default roles",
  )
  assert string.contains(says(Some("codex"), []), "was ignored")
}

// The daemon answers a directory whose project is archived without starting it.
// `init` then stops before any setting and names the command to run.
pub fn init_over_an_archived_project_names_the_restore_test() {
  let assert Error(words) =
    tui.project_made_active(
      reply([#("project", "p-1a2b3c"), #("state", "archived")]),
    )
  assert string.contains(words, "p-1a2b3c, is archived")
  assert string.contains(words, "has not been started")
  assert string.contains(words, "loom project restore")

  assert tui.project_made_active(reply([#("state", "active")])) == Ok(Nil)

  // A daemon from before the state was sent.
  assert tui.project_made_active(reply([#("project", "p-1a2b3c")])) == Ok(Nil)
}

pub fn restore_parses_and_prints_the_project_test() {
  assert tui.launch_project(["restore"]) == Ok(tui.ProjectRestore)
  assert tui.launch_project(["restore", "--config", "loom.toml"])
    == Ok(tui.ProjectRestore)
  assert tui.project_reply_text(
      tui.ProjectRestore,
      reply([#("id", "p-1a2b3c"), #("workspace", "/work/repo")]),
    )
    == "project p-1a2b3c restored for /work/repo"
}

pub fn post_prints_the_trigger_it_made_test() {
  assert tui.project_reply_text(
      tui.ProjectPost("fix a"),
      json.Object([
        #("trigger", json.String("cli-1")),
        #("repeated", json.Bool(False)),
      ]),
    )
    == "posted cli-1"
}

pub fn board_prints_one_line_a_ticket_in_the_order_it_came_test() {
  let board =
    json.Object([
      #(
        "tickets",
        json.Array([
          ticket("person/answer", "t-a", "fix a"),
          ticket("working", "t-b", "fix b"),
        ]),
      ),
    ])
  assert tui.project_reply_text(tui.ProjectBoard, board)
    == "person/answer  t-a  fix a\nworking  t-b  fix b"
}

pub fn board_flattens_a_title_the_router_wrote_test() {
  // A title is model text. It must not break the line it is printed on.
  let board =
    json.Object([
      #(
        "tickets",
        json.Array([ticket("queued", "t-c", "fix\nthe\u{1b}[31m thing")]),
      ),
    ])
  let printed = tui.project_reply_text(tui.ProjectBoard, board)
  assert !string.contains(printed, "\n")
  assert !string.contains(printed, "\u{1b}")
}

pub fn mode_parses_the_four_modes_and_refuses_any_other_word_test() {
  assert tui.launch_project(["mode", "ci", "off"])
    == Ok(tui.ProjectMode("ci", board.ModeOff))
  assert tui.launch_project(["mode", "ci", "observe", "--config", "loom.toml"])
    == Ok(tui.ProjectMode("ci", board.ModeObserve))
  assert tui.launch_project(["mode", "ci", "auto"])
    == Ok(tui.ProjectMode("ci", board.ModeAuto))
  assert tui.launch_project(["mode", "ci", "limited"])
    == Ok(tui.ProjectMode("ci", board.ModeLimited))

  let assert Error(unknown) = tui.launch_project(["mode", "ci", "on"])
  assert string.contains(unknown, "off, observe, auto or limited")
  let assert Error(missing) = tui.launch_project(["mode", "ci"])
  assert string.contains(missing, "usage: loom project")
}

// A verdict is a replay unless `--live` is on the command line, because a live
// run spends model calls.
pub fn verdict_is_a_replay_unless_live_is_asked_for_test() {
  assert tui.launch_project(["verdict", "ci"])
    == Ok(tui.ProjectVerdict("ci", board.Replay))
  assert tui.launch_project(["verdict", "ci", "--live"])
    == Ok(tui.ProjectVerdict("ci", board.Live))
  assert tui.launch_project(["verdict", "ci", "--config", "x.toml", "--live"])
    == Ok(tui.ProjectVerdict("ci", board.Live))

  let assert Error(missing) = tui.launch_project(["verdict"])
  assert string.contains(missing, "usage: loom project")
}

pub fn mode_and_verdict_print_what_happened_test() {
  assert tui.project_reply_text(
      tui.ProjectMode("ci", board.ModeObserve),
      json.Object([]),
    )
    == "rule ci is now observe"

  let finding = json.Object([#("words", json.String("Replay read 30 labels."))])
  assert tui.project_reply_text(tui.ProjectVerdict("ci", board.Replay), finding)
    == "Replay verdict on ci recorded. Replay read 30 labels."

  // A live run says it started and how to watch it, and is not worded as a
  // finding.
  let started =
    json.Object([
      #("state", json.String("running")),
      #("words", json.String("90 trials started.")),
    ])
  let printed =
    tui.project_reply_text(tui.ProjectVerdict("ci", board.Live), started)
  assert string.contains(printed, "Live verdict on ci running.")
  assert string.contains(printed, "90 trials started.")
  assert string.contains(printed, "loom project board --watch")
}

pub fn an_empty_board_says_so_test() {
  assert tui.project_reply_text(tui.ProjectBoard, json.Object([]))
    == "no tickets"
  assert tui.project_reply_text(
      tui.ProjectBoard,
      json.Object([#("tickets", json.Array([]))]),
    )
    == "no tickets"
}

// --- what a person can do to a ticket --------------------------------------------

pub fn the_ticket_verbs_parse_with_their_ticket_test() {
  assert tui.launch_project(["publish", "t-a"])
    == Ok(tui.ProjectTicket("t-a", tui.Publish))
  assert tui.launch_project(["land", "t-a"])
    == Ok(tui.ProjectTicket("t-a", tui.Land))
  assert tui.launch_project(["retry", "t-a"])
    == Ok(tui.ProjectTicket("t-a", tui.Retry))
  assert tui.launch_project(["recheck", "t-a"])
    == Ok(tui.ProjectTicket("t-a", tui.Recheck))
  assert tui.launch_project(["close", "t-a", "--config", "loom.toml"])
    == Ok(tui.ProjectTicket("t-a", tui.Close))
  assert tui.launch_project(["stop", "t-a"])
    == Ok(tui.ProjectTicket("t-a", tui.Stop))
  assert tui.launch_project(["answer", "t-a", "use sqlite"])
    == Ok(tui.ProjectTicket("t-a", tui.Answer("use sqlite")))
}

pub fn a_ticket_verb_without_its_ticket_is_refused_with_the_usage_test() {
  let assert Error(bare) = tui.launch_project(["publish"])
  assert string.contains(bare, "usage: loom project")
  assert string.contains(bare, "publish|land|retry|recheck|close|stop <ticket>")
  let assert Error(unanswered) = tui.launch_project(["answer", "t-a"])
  assert string.contains(unanswered, "usage: loom project")
}

fn detail_with(check: json.JsonValue) -> Result(board.Detail, String) {
  board.decode_detail(
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(3)),
      #(
        "ticket",
        json.Object([
          #("id", json.String("t-a")),
          #("stage", json.String("person/check")),
          #("check", check),
        ]),
      ),
    ]),
  )
}

fn published() -> json.JsonValue {
  json.Object([
    #("ticket", json.String("t-a")),
    #("commit", json.String("0123456789abcdef")),
  ])
}

// Publishing past a check that did not pass says so, with the check's account
// of itself, and never prints as though the work had been verified.
pub fn publishing_past_a_failed_check_says_so_test() {
  let failed =
    detail_with(
      json.Object([
        #("commit", json.String("0123456789abcdef")),
        #("outcome", json.String("failed")),
        #("cause", json.String("environment")),
      ]),
    )
  let said = tui.publish_text("t-a", published(), failed)
  assert string.starts_with(
    said,
    "published 0123456789ab of t-a past a failed check.",
  )
  assert string.contains(said, "did not cause it")

  let passed =
    detail_with(
      json.Object([
        #("commit", json.String("0123456789abcdef")),
        #("outcome", json.String("passed")),
      ]),
    )
  assert tui.publish_text("t-a", published(), passed)
    == "published 0123456789ab of t-a, whose check passed"
  assert tui.publish_text("t-a", published(), detail_with(json.Null))
    == "published 0123456789ab of t-a without a passing check"
  assert tui.publish_text("t-a", published(), Error("no detail"))
    == "published 0123456789ab of t-a without a passing check"
}

// A landing names the branch, says what the check made of the commit as a
// publish does, and gives the command that shows the work.
pub fn landing_names_the_branch_and_the_check_test() {
  let reply =
    json.Object([
      #("ticket", json.String("t-a")),
      #("branch", json.String("project/t-a")),
      #("commit", json.String("0123456789abcdef")),
    ])
  assert tui.land_text("t-a", reply, detail_with(json.Null))
    == "put 0123456789ab of t-a on your branch project/t-a without a passing check"
    <> "\nsee it with: git log -p HEAD..project/t-a"
}

pub fn the_board_line_carries_the_checks_account_test() {
  let board =
    json.Object([
      #(
        "tickets",
        json.Array([
          json.Object([
            #("stage", json.String("person/check")),
            #("id", json.String("t-a")),
            #("title", json.String("fix a")),
            #(
              "check",
              json.Object([
                #("commit", json.String("0123456789abcdef")),
                #("outcome", json.String("failed")),
                #("handling", json.String("person")),
              ]),
            ),
          ]),
        ]),
      ),
    ])
  assert tui.project_reply_text(tui.ProjectBoard, board)
    == "person/check  t-a  fix a\n  The check failed at 0123456789ab. No worker is handling it."
}

// Every reply a ticket command can draw is one the terminal's decoder knows. A
// reply it did not know came back as "unknown outcome", though the daemon had
// taken the request; the first live run of a re-run found it.
pub fn the_daemons_ticket_replies_all_decode_test() {
  list.each(
    [
      "projects.stop",
      "projects.close",
      "projects.retry",
      "projects.recheck",
      "projects.publish",
      "projects.land",
      "projects.settle_reply",
      "projects.answer",
    ],
    fn(event) {
      let frame =
        json.to_string(
          json.Object([
            #("v", json.Int(2)),
            #("event", json.String(event)),
            #("reply_to", json.Int(7)),
            #("body", json.Object([#("ticket", json.String("t-a"))])),
          ]),
        )
      assert protocol.decode(frame)
        == Ok(protocol.Answer(
          7,
          event,
          protocol.ProjectsReply(json.Object([#("ticket", json.String("t-a"))])),
        ))
    },
  )
}

// `loom project retry setup` names the project's template and not a ticket, so
// the terminal says what it asked for instead of claiming a worker.
pub fn a_retry_of_setup_says_the_setup_runs_again_test() {
  assert tui.retry_text("setup") == "asked for the project's setup to run again"
  assert tui.retry_text("t-a") == "asked for a new worker on t-a"
}
