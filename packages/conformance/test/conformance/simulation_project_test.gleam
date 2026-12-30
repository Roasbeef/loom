//// The project simulation: a Jev pass in the real project actor, by seed
//// (docs/architecture/simulation.md, "The project script").
////
//// The pinned scripts each hold one bug that the simulation has found or that
//// was put back to see it found. They are scripts and not seeds, so a change to
//// the generator leaves them as they are. The sweep then runs a fixed range of
//// seeds, and also fails when a fault or a decision was never reached, because a
//// simulation that stopped exercising something would otherwise go on passing.

import conformance/simulation/project/project_runner
import conformance/simulation/project/project_script.{
  type Script, type Step, Act, Alice, Bob, Closes, Comments, Dies, DiesWithin,
  FollowUp, Hosted, Keeps, Local, Loses, LosesNote, LosesWorker, Message, Noise,
  Offside, Passes, Posts, Question, ReadsOutbox, Relays, Reports, Requeues,
  Restart, Retries, Robot, Routes, RoutesAhead, Rules, RunEnds, Script, Starts,
  Stranger, Weather, Work,
}
import envoy
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// eunit's `{timeout, Seconds, Body}`, which gleeunit scales by ten.
pub type EunitTest {
  Timeout(seconds: Int, body: fn() -> Nil)
}

/// Seeds the fast sweep runs, from 1.
const sweep_seeds = 250

/// Seeds in one soak test, and the seconds one seed may take before its chunk is
/// called hung. A seed takes a fraction of that.
const soak_chunk = 200

const seconds_per_seed = 5

/// Everything a sweep must reach, together with the pinned scripts.
const reached_by_all = [
  "answer/Truth", "answer/NewerModel", "answer/Down", "answer/Refuses",
  "answer/Garbage", "answer/Incomplete", "answer/UnsafeName", "service/Hosted",
  "service/Local", "fallback/no_key", "fallback/unavailable", "fallback/invalid",
  "fallback/refused", "fallback/low_clarity", "fallback/low_probability",
  "fallback/unseen_tickets", "fallback/wants_answer", "decision/new-explicit",
  "decision/new-inferred", "decision/attach-explicit",
  "decision/attach-inferred", "decision/resume-explicit",
  "decision/resume-inferred", "decision/decline", "pass/two-at-once",
  "pass/answered-twice", "pass/given-up", "pin/follows-a-newer-model",
  "killed/during-a-pass", "killed/before-a-pass-commits",
  "killed/between-commits-of-a-pass", "killed/between-agent-and-routing",
  "killed/outside-a-pass", "note/changed-during-a-pass",
  "note/lost-during-a-pass", "router/decides-during-a-pass",
  "ticket/closed-during-a-pass", "ticket/stopped-during-a-pass",
  "ticket/retried-during-a-pass", "ticket/lost-during-a-pass",
  "requeued/ignored", "requeued/answered", "requeued/unrouted",
  "requeued/during-a-pass", "relay/taken", "relay/repeated",
  "relay/lost-with-the-actor", "relay/repeated-after-a-death", "outbox/read",
  "outbox/read-again", "outbox/reply", "outbox/opened", "outbox/joined",
  "outbox/declined", "outbox/answered", "outbox/ended", "outbox/reopened",
  "reply/let-go-by-setting", "reply/let-go-by-owner", "reply/discard",
  "answered/teammate", "answered/agent", "answered/refused", "start/waits",
  "start/goes", "start/refused", "start/reported", "start/reported-again",
  "start/told", "start/heard-back", "outbox/post",
]

// --- pinned ------------------------------------------------------------------

/// Pinned scripts, each with the path it exists to take. One that no longer
/// takes it tests nothing, and fails.
fn pinned() -> List(#(String, String, Script)) {
  [
    #("two-senders", "fallback/unseen_tickets", two_senders()),
    #("follow-up", "fallback/low_probability", follow_up_outside_the_note()),
    #("follow-up-in-one-batch", "fallback/unseen_tickets", one_batch()),
    #("death-after-ahead", "killed/during-a-pass", death_after_ahead()),
    #("batch-decided-ahead", "router/decides-during-a-pass", decided_ahead()),
    #("undelivered-batch", "killed/during-a-pass", undelivered_batch()),
    #("late-answer", "note/lost-during-a-pass", late_answer()),
    #("never-answered", "pass/given-up", never_answered()),
    #("own-ticket", "decision/attach-inferred", own_ticket()),
    #("two-answers", "pass/answered-twice", two_answers()),
    #("resumes-own", "decision/resume-inferred", resumes_own()),
    #("resumes", "decision/resume-explicit", resumes()),
    #("refused", "fallback/refused", closed_under_a_pass()),
    #("retried", "ticket/retried-during-a-pass", retried_under_a_pass()),
    #("requeued", "requeued/unrouted", requeued()),
    #("requeued-early", "requeued/during-a-pass", requeued_during_its_pass()),
    #("row-left-behind", "requeued/answered", row_left_behind()),
    #("rows-due-together", "killed/between-commits-of-a-pass", due_together()),
    #(
      "agent-then-death",
      "killed/between-agent-and-routing",
      dies_after(3, Hosted),
    ),
    #("answer-then-death", "killed/before-a-pass-commits", dies_after(1, Local)),
    #("relay-lost", "relay/lost-with-the-actor", dies_while_relaying(1)),
    #("relay-half-written", "relay/lost-with-the-actor", dies_while_relaying(3)),
    #("attaches", "decision/attach-explicit", attaches()),
    #("room-told", "outbox/reopened", room_told()),
    #("replies-ruled-on", "reply/let-go-by-owner", replies_ruled_on(9)),
    #("ruling-lost", "reply/let-go-by-owner", replies_ruled_on(1)),
    #("teammate-asks", "answered/teammate", asks_the_room(Alice)),
    #("agent-asks", "answered/agent", asks_the_room(Robot)),
    #("asks-too-late", "answered/refused", asks_too_late()),
    #("thread-ends", "start/told", starts_and_ends(9)),
    #("thread-ends-late", "start/told", starts_and_ends(2)),
    #("thread-answered", "start/heard-back", thread_answered()),
  ]
}

/// The router starts two things, the owner lets the first go, and the relay says
/// that it is done, twice, and then that it was posted. The router hears of the end
/// once, whichever call the actor dies in.
fn starts_and_ends(reads: Int) -> Script {
  script([
    Act(Starts(0)),
    Act(Starts(2)),
    Act(Rules(4)),
    Weather(DiesWithin(reads, Restart(Hosted, True))),
    Act(Reports(5)),
    Weather(Passes(125_000)),
    Act(Reports(5)),
    Weather(Dies(Restart(Hosted, True))),
    Act(Reports(4)),
    Weather(Passes(125_000)),
  ])
}

pub fn a_thread_that_ends_is_told_of_once_test() {
  holds("thread-ends")
}

pub fn a_thread_that_ends_as_the_actor_dies_is_told_of_once_test() {
  holds("thread-ends-late")
}

/// A teammate writes in the thread the router opened for them.
fn thread_answered() -> Script {
  script([
    Act(Starts(1)),
    Act(Rules(1)),
    Act(ReadsOutbox(Keeps)),
    Act(Relays([#(Message(1, Some(Alice), Question, 1), False)])),
    Act(Routes(4)),
  ])
}

pub fn a_teammates_answer_in_the_routers_thread_reaches_it_test() {
  holds("thread-answered")
}

/// Somebody in the room asks, and is answered before the actor dies and after.
/// The second start lets the answer go unread.
fn asks_the_room(writer: project_script.Writer) -> Script {
  script([
    Act(Relays([#(Message(1, Some(writer), Question, 1), True)])),
    Act(Routes(4)),
    Weather(Dies(Restart(Hosted, True))),
    Act(Relays([#(Message(2, Some(writer), Question, 2), True)])),
    Act(Routes(4)),
  ])
}

pub fn a_teammate_is_answered_in_the_room_test() {
  holds("teammate-asks")
}

pub fn an_agent_is_answered_in_the_room_test() {
  holds("agent-asks")
}

/// The question comes in while the owner allows answers, and is decided by the
/// third start, which does not.
fn asks_too_late() -> Script {
  script([
    Weather(Dies(Restart(Hosted, True))),
    Relays([#(Message(1, Some(Alice), Question, 1), True)]) |> Act,
    Weather(Dies(Restart(Hosted, True))),
    Act(Routes(4)),
  ])
}

pub fn an_answer_after_the_leave_is_taken_back_is_refused_test() {
  holds("asks-too-late")
}

/// Two people ask for work in one batch, while an earlier one is out. The first
/// message opens a ticket, which the request about the second did not show.
fn two_senders() -> Script {
  script([
    comments([Message(9, Some(Stranger), Noise, 300)]),
    comments([
      Message(1, Some(Bob), Work, 427),
      Message(2, Some(Alice), Work, 420),
      Message(3, Some(Bob), Work, 420),
    ]),
  ])
}

pub fn two_senders_in_one_batch_do_not_both_open_a_ticket_test() {
  holds("two-senders")
}

/// A sender follows up on their own ticket in words that, alone, look like work
/// for another project.
fn follow_up_outside_the_note() -> Script {
  script([
    comments([
      Message(4, Some(Alice), Work, 663),
      Message(5, Some(Alice), Offside, 945),
    ]),
    comments([Message(7, Some(Alice), FollowUp(4), 89)]),
  ])
}

pub fn a_follow_up_the_note_seems_to_exclude_is_not_declined_test() {
  holds("follow-up")
}

/// A sender's first message opens a ticket, and their second, in the same batch,
/// looks like work for another project. Its request listed no ticket.
fn one_batch() -> Script {
  script([
    Act(Posts(Message(4, None, Work, 103))),
    comments([
      Message(5, Some(Alice), FollowUp(1), 544),
      Message(6, Some(Alice), Offside, 241),
    ]),
  ])
}

pub fn a_follow_up_in_the_batch_of_its_ticket_is_not_declined_test() {
  holds("follow-up-in-one-batch")
}

/// A batch decided ahead of its pass leaves its row behind. The next batch is
/// with the router when the actor dies, and that row must not stand for it.
fn death_after_ahead() -> Script {
  script([
    Act(
      Comments([
        #(Message(2, Some(Robot), Work, 327), True),
        #(Message(3, Some(Bob), Noise, 859), False),
      ]),
    ),
    Weather(LosesNote),
    Act(RoutesAhead),
    Weather(Dies(Restart(Hosted, True))),
  ])
}

pub fn a_turn_ends_although_an_older_row_waits_after_a_death_test() {
  holds("death-after-ahead")
}

/// The router reads the candidates and decides them while a pass asks about
/// them, so their row outlives their turn.
fn decided_ahead() -> Script {
  script([
    comments([
      Message(1, Some(Stranger), Question, 423),
      Message(2, Some(Alice), FollowUp(1), 731),
    ]),
    Act(RoutesAhead),
    Act(Posts(Message(3, None, Work, 814))),
    Weather(Passes(90_000)),
  ])
}

pub fn a_batch_decided_during_its_pass_does_not_end_the_next_turn_test() {
  holds("batch-decided-ahead")
}

/// The actor dies during a pass, and a run of the router ends before the row of
/// that pass is due again.
fn undelivered_batch() -> Script {
  Script(Local, [
    Act(
      Comments([
        #(Message(3, Some(Bob), Offside, 204), False),
        #(Message(4, Some(Bob), Work, 293), False),
        #(Message(5, Some(Alice), Offside, 88), True),
      ]),
    ),
    comments([Message(6, Some(Bob), FollowUp(3), 23)]),
    Weather(Dies(Restart(Hosted, True))),
    comments([
      Message(7, Some(Bob), Noise, 750),
      Message(8, Some(Alice), Offside, 916),
      Message(9, Some(Bob), FollowUp(4), 634),
    ]),
    Weather(Passes(30_000)),
    Act(RunEnds),
    Weather(Passes(30_000)),
    Weather(Passes(125_000)),
  ])
}

pub fn a_batch_not_delivered_before_a_death_keeps_its_turn_test() {
  holds("undelivered-batch")
}

/// The service never answers. The third pass goes out, and the router is given the
/// post when its row runs a fourth time.
fn never_answered() -> Script {
  script([
    Act(Posts(Message(1, None, Work, 910))),
    Weather(Passes(90_000)),
    Weather(Passes(90_000)),
    Weather(Passes(90_000)),
    Weather(Passes(90_000)),
  ])
}

/// The router decides a trigger that a pass is still asking about, and the
/// answer comes afterwards.
fn late_answer() -> Script {
  script([
    comments([Message(1, Some(Alice), Work, 737)]),
    Weather(LosesNote),
    Weather(Passes(90_000)),
    Act(Routes(4)),
  ])
}

pub fn an_answer_about_a_decided_trigger_records_nothing_test() {
  holds("late-answer")
}

/// A sender follows up on a ticket that their own GitHub comment opened.
fn own_ticket() -> Script {
  script([
    comments([Message(1, Some(Bob), Work, 539)]),
    comments([
      Message(3, Some(Bob), FollowUp(1), 674),
      Message(4, Some(Stranger), Offside, 489),
      Message(5, Some(Bob), Work, 712),
    ]),
  ])
}

pub fn a_comments_ticket_is_listed_by_its_senders_words_test() {
  holds("own-ticket")
}

/// A pass is out so long that its row starts a second, and both are answered.
fn two_answers() -> Script {
  script([
    Act(Posts(Message(3, None, FollowUp(2), 695))),
    Weather(Passes(90_000)),
  ])
}

pub fn two_passes_over_one_batch_speak_once_test() {
  holds("two-answers")
}

fn resumes_own() -> Script {
  script([
    comments([
      Message(1, Some(Alice), Work, 829),
      Message(2, Some(Alice), Work, 427),
    ]),
    Weather(project_script.Answers(2, project_script.Truth)),
    comments([Message(4, Some(Alice), FollowUp(1), 924)]),
    Act(Closes(3)),
  ])
}

fn resumes() -> Script {
  Script(Local, [
    Act(Posts(Message(2, None, Noise, 478))),
    Weather(project_script.Answers(0, project_script.Truth)),
    Act(Closes(4)),
    Act(
      Comments([
        #(Message(3, Some(Bob), FollowUp(2), 617), True),
        #(Message(4, Some(Alice), Work, 658), False),
      ]),
    ),
  ])
}

/// The owner posts more about a ticket that their own post opened.
fn attaches() -> Script {
  script([
    Act(Posts(Message(1, None, Work, 500))),
    Weather(project_script.Answers(0, project_script.Truth)),
    Act(Posts(Message(2, None, FollowUp(1), 500))),
  ])
}

fn closed_under_a_pass() -> Script {
  Script(Local, [
    comments([
      Message(3, Some(Bob), Work, 347),
      Message(4, Some(Bob), FollowUp(3), 912),
    ]),
    Weather(project_script.Answers(1, project_script.Truth)),
    Act(Closes(7)),
  ])
}

/// A worker is lost, and its ticket is retried while a pass asks about another
/// message.
fn retried_under_a_pass() -> Script {
  script([
    comments([
      Message(1, Some(Alice), Work, 910),
      Message(2, Some(Stranger), Work, 521),
    ]),
    Weather(project_script.Answers(3, project_script.Truth)),
    Act(LosesWorker(1)),
    Act(Retries(1)),
  ])
}

/// A post that the router never decides is given to a person after three offers,
/// and the person queues it again. The router must hear of the offers after that
/// as well, although the count of them starts again.
fn requeued() -> Script {
  let turn = [
    Weather(project_script.Answers(0, project_script.Down)),
    Weather(Passes(125_000)),
  ]
  script(
    list.flatten([
      [Act(Posts(Message(1, None, Question, 500)))],
      turn,
      turn,
      turn,
      [Act(Requeues(0))],
    ]),
  )
}

pub fn a_requeued_trigger_reaches_the_router_test() {
  holds("requeued")
}

/// The router decides a batch ahead of its pass, and a person queues one of its
/// triggers again before the pass has answered. The late answer is about an
/// offer that has ended, and the new offer has a pass of its own.
fn requeued_during_its_pass() -> Script {
  script([
    comments([
      Message(2, Some(Alice), Work, 243),
      Message(3, Some(Alice), Noise, 362),
    ]),
    Weather(project_script.Answers(3, project_script.Truth)),
    Act(RoutesAhead),
    Act(Requeues(3)),
  ])
}

pub fn an_answer_for_an_earlier_offer_decides_nothing_test() {
  holds("requeued-early")
}

/// The router answers a post ahead of its pass, whose answer never comes, and the
/// owner queues the post again. The new offer reaches the router, and then the
/// row of the first one falls due. It speaks for nothing any more.
fn row_left_behind() -> Script {
  script([
    Act(Posts(Message(1, None, Question, 500))),
    Act(RoutesAhead),
    Act(Requeues(0)),
    Weather(project_script.Answers(1, project_script.Truth)),
    Weather(Passes(90_000)),
  ])
}

pub fn a_row_of_an_earlier_offer_says_nothing_test() {
  holds("row-left-behind")
}

/// A death leaves a batch's row waiting, the router decides that batch, and the
/// next one is offered. When both rows fall due, only the newer may speak.
fn due_together() -> Script {
  Script(Local, [
    comments([
      Message(1, Some(Alice), Work, 613),
      Message(2, Some(Stranger), Question, 876),
      Message(3, Some(Alice), FollowUp(1), 586),
    ]),
    Weather(DiesWithin(4, Restart(Hosted, False))),
    Weather(project_script.Answers(2, project_script.Truth)),
    Weather(Passes(125_000)),
    Act(RoutesAhead),
    Act(Posts(Message(13, None, FollowUp(1), 163))),
  ])
}

pub fn only_the_newest_of_two_rows_due_speaks_test() {
  holds("rows-due-together")
}

/// One post, and a death at this read of the clock while its answer is taken.
fn dies_after(reads: Int, first: project_script.Service) -> Script {
  Script(first, [
    Act(Posts(Message(2, None, Noise, 384))),
    Weather(DiesWithin(reads, Restart(Hosted, True))),
    Weather(project_script.Answers(3, project_script.Truth)),
  ])
}

/// Three people write in a room, and the actor dies at this read of the clock
/// while the relay delivers. The first read is before anything of the first message
/// is written, and the third is between its text and its event. The relay sends
/// again what it heard no answer about.
fn dies_while_relaying(reads: Int) -> Script {
  script([
    Weather(DiesWithin(reads, Restart(Hosted, True))),
    Act(
      Relays([
        #(Message(1, Some(Alice), Work, 501), True),
        #(Message(2, Some(Stranger), Work, 502), True),
        #(Message(3, Some(Bob), Work, 503), False),
      ]),
    ),
  ])
}

pub fn a_message_the_actor_died_on_is_delivered_once_test() {
  holds("relay-lost")
  holds("relay-half-written")
}

/// A person's request in a room becomes a ticket, a second message joins it, the
/// ticket is closed, and a third message has it worked on again. The relay reads
/// between them and loses one page.
fn room_told() -> Script {
  let said = fn(number, meaning) {
    Act(Relays([#(Message(number, Some(Alice), meaning, 500 + number), True)]))
  }
  let decided = [
    Weather(project_script.Answers(0, project_script.Down)),
    Weather(Passes(90_000)),
    Weather(project_script.Answers(0, project_script.Down)),
    Act(Routes(4)),
  ]
  script(
    list.flatten([
      [said(1, Work)],
      decided,
      [Act(ReadsOutbox(Loses)), said(2, FollowUp(1))],
      decided,
      [Act(Closes(0)), Act(ReadsOutbox(Keeps)), said(3, FollowUp(1))],
      decided,
    ]),
  )
}

pub fn a_room_hears_of_its_work_from_start_to_end_test() {
  holds("room-told")
}

/// Two strangers write what a rule matches, and the router asks each a question
/// back. Their replies wait. The relay reads what there is, and then the owner
/// drops one reply and sends the other, which comes after all the relay has read.
/// The actor dies at this read of the clock while the owner sends it.
fn replies_ruled_on(reads: Int) -> Script {
  script([
    Act(
      Relays([
        #(Message(1, Some(Stranger), Work, 502), False),
        #(Message(2, Some(Stranger), Work, 504), False),
        #(Message(3, Some(Alice), Work, 508), True),
      ]),
    ),
    Act(RoutesAhead),
    Act(RoutesAhead),
    Act(ReadsOutbox(Keeps)),
    Act(Rules(0)),
    Weather(DiesWithin(reads, Restart(Hosted, True))),
    Act(Rules(1)),
    Act(ReadsOutbox(Keeps)),
    Act(Rules(1)),
  ])
}

pub fn a_reply_the_owner_sends_late_is_not_passed_over_test() {
  holds("replies-ruled-on")
  holds("ruling-lost")
}

pub fn the_other_pinned_scripts_hold_test() {
  list.each(
    [
      "attaches", "resumes-own", "resumes", "refused", "retried",
      "agent-then-death", "answer-then-death", "never-answered",
    ],
    holds,
  )
}

fn script(steps: List(Step)) -> Script {
  Script(Hosted, steps)
}

/// Comments that address nobody, which makes them inferred.
fn comments(messages: List(project_script.Message)) -> Step {
  Act(Comments(list.map(messages, fn(each) { #(each, False) })))
}

/// Runs a pinned script by name: it breaks nothing and still takes its path.
fn holds(name: String) -> Nil {
  let assert Ok(#(_, path, script)) =
    list.find(pinned(), fn(each) { each.0 == name })
    as "the script is pinned"
  let outcome = project_runner.run(script, "pinned-" <> name)
  assert outcome.violations == []
  assert set.contains(outcome.reached, path) as path
}

// --- the sweep ---------------------------------------------------------------

/// The fast sweep, with what it and the pinned scripts reached.
pub fn sweep_test_() -> EunitTest {
  Timeout(60, fn() {
    let swept = check(1, sweep_seeds)
    let reached =
      list.fold(pinned(), swept, fn(reached, each) {
        let outcome = project_runner.run(each.2, "reached-" <> each.0)
        set.union(reached, outcome.reached)
      })
    let missed =
      list.filter(reached_by_all, fn(name) { !set.contains(reached, name) })
    assert missed == []
  })
}

/// Runs seeds and answers what they reached, or fails with every report.
fn check(from: Int, count: Int) -> Set(String) {
  let #(reached, reports) =
    list.repeat(Nil, count)
    |> list.index_map(fn(_, index) { project_runner.check_seed(from + index) })
    |> result.partition
  case reports {
    [] -> list.fold(reached, set.new(), set.union)
    [_, ..] ->
      panic as {
        "project simulation failures:\n" <> string.join(reports, "\n\n")
      }
  }
}

// --- the soak ----------------------------------------------------------------

/// The opt-in soak, one test per chunk of seeds. `LOOM_PROJECT_SOAK_SEEDS` is
/// how many seeds, and nothing runs without it. `LOOM_PROJECT_SOAK_FROM` is the
/// first, 1 by default.
///
/// ## Examples
///
/// `make soak-project-sim SOAK_PROJECT_SEEDS=5000`, or
/// `make replay-project-sim SIM_SEED=33` for one seed.
pub fn soak_test_() -> List(#(String, EunitTest)) {
  chunks(
    environment("LOOM_PROJECT_SOAK_FROM", 1),
    environment("LOOM_PROJECT_SOAK_SEEDS", 0),
  )
  |> list.map(fn(window) {
    let #(from, count) = window
    #(
      "project seeds "
        <> int.to_string(from)
        <> ".."
        <> int.to_string(from + count - 1),
      Timeout(int.max(30, count * seconds_per_seed / 10), fn() {
        let _reached = check(from, count)
        Nil
      }),
    )
  })
}

fn chunks(from: Int, count: Int) -> List(#(Int, Int)) {
  case count <= 0 {
    True -> []
    False -> [
      #(from, int.min(count, soak_chunk)),
      ..chunks(from + soak_chunk, count - soak_chunk)
    ]
  }
}

fn environment(name: String, default: Int) -> Int {
  envoy.get(name) |> result.try(int.parse) |> result.unwrap(default)
}
