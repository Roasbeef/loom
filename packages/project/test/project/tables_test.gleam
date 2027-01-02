//// The pure tables: the gate's authority rows, the stage function row by row,
//// the policy derivation, readiness transitions and derived names.

import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/gate
import project/host
import project/model.{
  Abandoned, Addressed, Asking, Closed, CommitId, Explicit, Inferred, Merged,
  NoQuestion, PersonHeard, Satisfied, Silent, StoppedByPerson, TicketId,
  TriggerId, Unaddressed, Waiting, Wanting,
}
import project/policy
import project/protect
import project/readiness
import project/stage.{type Facts, Facts}
import qcheck
import support/gen
import support/world

// --- the gate ---------------------------------------------------------------------

fn classify(
  sender: model.Sender,
  addressing: model.Addressing,
  relation: gate.ThreadRelation,
  matched: option.Option(model.RuleMatch),
  generation: Int,
) -> gate.Admission {
  gate.classify(
    world.trigger("t", "th", "pat", sender, addressing, matched, generation),
    relation,
  )
}

pub fn the_owner_is_explicit_in_every_case_test() {
  let admitted =
    gate.Admitted(Explicit, model.FromComposer, model.ApprovalsNotGranted)
  assert classify(model.Owner, Addressed, gate.UnrelatedThread, None, 0)
    == admitted
  assert classify(model.Owner, Unaddressed, gate.OwnTicketThread, None, 9)
    == admitted
}

pub fn an_allowed_person_is_explicit_when_addressing_or_following_up_test() {
  assert classify(model.Person, Addressed, gate.UnrelatedThread, None, 0)
    == gate.Admitted(Explicit, model.FromAddressed, model.ApprovalsNotGranted)
  assert classify(model.Person, Unaddressed, gate.OwnTicketThread, None, 0)
    == gate.Admitted(Explicit, model.FromFollowUp, model.ApprovalsNotGranted)
}

pub fn an_allowed_person_not_addressing_the_agent_is_inferred_test() {
  assert classify(model.Person, Unaddressed, gate.UnrelatedThread, None, 0)
    == gate.Admitted(Inferred, model.FromOverheard, model.ApprovalsNotGranted)
}

pub fn a_listed_bot_or_a_ci_failure_is_inferred_test() {
  let automated =
    gate.Admitted(Inferred, model.FromAutomation, model.ApprovalsNotGranted)
  assert classify(model.ListedBot, Addressed, gate.UnrelatedThread, None, 0)
    == automated
  assert classify(model.CiFailure, Unaddressed, gate.OwnTicketThread, None, 0)
    == automated
}

pub fn an_unlisted_sender_is_ignored_unless_a_rule_admits_them_test() {
  assert classify(model.Unlisted, Addressed, gate.UnrelatedThread, None, 0)
    == gate.NotAdmitted(gate.SenderUnlisted)
  assert classify(
      model.Unlisted,
      Addressed,
      gate.UnrelatedThread,
      world.matched(),
      0,
    )
    == gate.Admitted(
      Inferred,
      model.FromRule(world.rule),
      model.ApprovalsNotGranted,
    )
}

pub fn inference_stops_past_the_generation_limit_but_explicit_work_does_not_test() {
  let past = gate.max_generation + 1
  assert classify(model.ListedBot, Addressed, gate.UnrelatedThread, None, past)
    == gate.NotAdmitted(gate.PastGenerationLimit)
  assert classify(
      model.ListedBot,
      Addressed,
      gate.UnrelatedThread,
      None,
      gate.max_generation,
    )
    != gate.NotAdmitted(gate.PastGenerationLimit)
  assert classify(model.Owner, Addressed, gate.UnrelatedThread, None, past)
    == gate.Admitted(Explicit, model.FromComposer, model.ApprovalsNotGranted)
}

pub fn acceptance_follows_mode_rule_and_verdict_test() {
  let rule = Some(world.rule)
  let pair = fn(mode, verdict) {
    gate.Pair(rule, mode, verdict, gate.DayIsFull)
  }
  assert gate.acceptance(
      Inferred,
      gate.Pair(None, model.Auto, gate.VerdictCurrent, gate.RoomLeft),
    )
    == gate.Refuse(gate.NoMatchingRule)
  assert gate.acceptance(Inferred, pair(model.Off, gate.VerdictCurrent))
    == gate.Refuse(gate.ModeIsOff)
  assert gate.acceptance(Inferred, pair(model.Observe, gate.VerdictMissing))
    == gate.RecordOnly
  assert gate.acceptance(Inferred, pair(model.Auto, gate.VerdictMissing))
    == gate.Refuse(gate.NoCurrentVerdict)
  assert gate.acceptance(Inferred, pair(model.Auto, gate.VerdictCurrent))
    == gate.Proceed
  assert gate.acceptance(Inferred, pair(model.Limited, gate.VerdictCurrent))
    == gate.Refuse(gate.EnoughToday)
  assert gate.acceptance(
      Inferred,
      gate.Pair(rule, model.Limited, gate.VerdictMissing, gate.RoomLeft),
    )
    == gate.Proceed
}

pub fn explicit_work_proceeds_in_every_mode_test() {
  let modes = [model.Off, model.Observe, model.Auto, model.Limited]
  let verdicts = [gate.VerdictCurrent, gate.VerdictMissing]
  list.each(modes, fn(mode) {
    list.each(verdicts, fn(verdict) {
      assert gate.acceptance(
          Explicit,
          gate.Pair(None, mode, verdict, gate.DayIsFull),
        )
        == gate.Proceed
    })
  })
}

// --- stage, row by row -------------------------------------------------------------------

fn base() -> Facts {
  Facts(
    outcome: None,
    delivery: stage.DeliveryClear,
    question: NoQuestion,
    review: stage.NotInReview,
    latest: None,
    heard: Silent,
    assignment: stage.LatestLive,
    demand: Satisfied,
    check: stage.CheckClear,
  )
}

pub fn row_one_an_ended_ticket_hides_everything_else_test() {
  let facts =
    Facts(
      ..base(),
      outcome: Some(Merged),
      delivery: stage.DeliveryFailed,
      question: Asking(1),
      review: stage.InReview,
    )
  assert stage.of(facts) == stage.StageEnded(Merged)
}

pub fn row_two_a_failed_input_comes_before_a_question_test() {
  let facts =
    Facts(
      ..base(),
      delivery: stage.DeliveryFailed,
      question: Asking(1),
      review: stage.InReview,
    )
  assert stage.of(facts) == stage.PersonDelivery
}

pub fn row_three_an_open_question_comes_before_review_test() {
  let facts = Facts(..base(), question: Asking(2), review: stage.InReview)
  assert stage.of(facts) == stage.PersonAnswer
}

// A worker at rest: its assignment ended, or it reported that it waits.
fn at_rest() -> Facts {
  Facts(..base(), assignment: stage.LatestEnded)
}

pub fn row_four_review_covers_awaiting_review_and_an_open_pull_request_test() {
  assert stage.of(Facts(..at_rest(), review: stage.InReview))
    == stage.PersonReview
  assert stage.of(Facts(..at_rest(), review: stage.PullRequestOpen))
    == stage.PersonReview
  assert stage.of(
      Facts(..base(), review: stage.InReview, latest: Some(Waiting(NoQuestion))),
    )
    == stage.PersonReview
  assert stage.of(
      Facts(..base(), review: stage.InReview, latest: Some(model.Blocked)),
    )
    == stage.PersonReview
}

// The worker of a resumed assignment starts with no report. A person told to
// review the work it is changing would be reading it as it moves.
pub fn row_four_yields_while_a_running_worker_is_at_work_test() {
  let reviews = [stage.InReview, stage.PullRequestOpen]
  list.each(reviews, fn(review) {
    // No report yet, and progress, both leave the worker at work.
    assert stage.of(Facts(..base(), review:)) == stage.Working
    assert stage.of(Facts(..base(), review:, latest: Some(model.Progress)))
      == stage.Working

    // A person speaking to a worker that reported anything hands it work.
    let spoken = Facts(..base(), review:, heard: PersonHeard)
    assert stage.of(Facts(..spoken, latest: Some(Waiting(NoQuestion))))
      == stage.Working
    assert stage.of(Facts(..spoken, latest: Some(model.Blocked)))
      == stage.Working

    // A pending assignment, an ended one and a worker that reported a stop
    // change nothing, so the review stands.
    assert stage.of(Facts(..base(), review:, assignment: stage.LatestPending))
      == stage.PersonReview
    assert stage.of(Facts(..base(), review:, assignment: stage.LatestEnded))
      == stage.PersonReview
    assert stage.of(Facts(..base(), review:, latest: Some(model.Failed)))
      == stage.PersonReview
    assert stage.of(Facts(..base(), review:, latest: Some(model.Dropped)))
      == stage.PersonReview
  })
}

// Rows 1 to 3 still outrank a working review.
pub fn a_question_or_a_failed_input_outranks_a_worker_at_work_test() {
  assert stage.of(Facts(..base(), review: stage.InReview, question: Asking(1)))
    == stage.PersonAnswer
  assert stage.of(
      Facts(..base(), review: stage.InReview, delivery: stage.DeliveryFailed),
    )
    == stage.PersonDelivery
}

pub fn row_five_distress_stands_until_a_person_speaks_test() {
  assert stage.of(Facts(..base(), latest: Some(model.Blocked)))
    == stage.PersonBlocked
  assert stage.of(Facts(..base(), latest: Some(model.Failed)))
    == stage.PersonFailed
  assert stage.of(
      Facts(..base(), latest: Some(model.Blocked), heard: PersonHeard),
    )
    == stage.Working
}

// A failed check at the head, with the worker's session not at work: nobody
// handles it but a person.
fn failing() -> Facts {
  Facts(
    ..base(),
    latest: Some(Waiting(NoQuestion)),
    check: stage.CheckFailing(model.PersonNeeded),
  )
}

pub fn row_six_a_failed_check_nobody_handles_needs_a_person_test() {
  // An idle live worker that was not sent back, and an ended assignment.
  assert stage.of(failing()) == stage.PersonCheck
  assert stage.of(Facts(..failing(), assignment: stage.LatestEnded))
    == stage.PersonCheck
  assert stage.needs_person(stage.PersonCheck)
  assert stage.to_string(stage.PersonCheck) == "person/check"
}

pub fn row_six_a_failed_check_a_worker_is_handling_does_not_ask_for_a_person_test() {
  // Sent back to it: working from the moment of the note, before any report.
  let told = stage.CheckFailing(model.WorkerTold)
  assert stage.of(Facts(..failing(), check: told)) == stage.Working

  // At work after a person's word, or on progress, whatever the note said.
  assert stage.of(Facts(..failing(), heard: PersonHeard)) == stage.Working
  assert stage.of(Facts(..failing(), latest: Some(model.Progress)))
    == stage.Working

  // A session on its way is somebody on it.
  assert stage.of(Facts(..failing(), assignment: stage.LatestPending))
    == stage.Queued
  assert stage.of(
      Facts(
        ..failing(),
        assignment: stage.LatestEnded,
        demand: Wanting(model.ByRouting),
      ),
    )
    == stage.Queued
}

pub fn row_six_yields_to_the_rows_above_it_test() {
  assert stage.of(Facts(..failing(), question: Asking(1))) == stage.PersonAnswer
  assert stage.of(Facts(..failing(), delivery: stage.DeliveryFailed))
    == stage.PersonDelivery
  assert stage.of(Facts(..failing(), latest: Some(model.Blocked)))
    == stage.PersonBlocked
  assert stage.of(Facts(..failing(), outcome: Some(Merged)))
    == stage.StageEnded(Merged)
}

pub fn row_seven_queued_covers_never_assigned_pending_and_wanting_test() {
  assert stage.of(Facts(..base(), assignment: stage.NeverAssigned))
    == stage.Queued
  assert stage.of(Facts(..base(), assignment: stage.LatestPending))
    == stage.Queued
  assert stage.of(
      Facts(
        ..base(),
        assignment: stage.LatestEnded,
        demand: Wanting(model.ByRouting),
      ),
    )
    == stage.Queued
}

pub fn row_eight_idle_is_a_waiting_report_or_an_ended_assignment_test() {
  assert stage.of(Facts(..base(), latest: Some(Waiting(NoQuestion))))
    == stage.Idle
  assert stage.of(Facts(..base(), assignment: stage.LatestEnded)) == stage.Idle
}

pub fn row_nine_working_is_everything_else_test() {
  assert stage.of(base()) == stage.Working
  assert stage.of(Facts(..base(), latest: Some(model.Progress)))
    == stage.Working
}

pub fn the_wire_spelling_round_trips_for_every_stage_test() {
  let stages = [
    stage.PersonDelivery,
    stage.PersonAnswer,
    stage.PersonReview,
    stage.PersonBlocked,
    stage.PersonFailed,
    stage.PersonCheck,
    stage.Queued,
    stage.Idle,
    stage.Working,
    stage.StageEnded(Merged),
    stage.StageEnded(Closed),
    stage.StageEnded(Abandoned),
    stage.StageEnded(StoppedByPerson),
  ]
  list.each(stages, fn(found) {
    assert stage.parse(stage.to_string(found)) == Ok(found)
  })
  assert stage.to_string(stage.StageEnded(StoppedByPerson)) == "ended/stopped"
  assert stage.parse("ended/") == Error(Nil)
  assert stage.parse("ended/nonsense") == Error(Nil)
  assert stage.parse("") == Error(Nil)
}

// --- policy ------------------------------------------------------------------------------

const seed = 20_261_101

fn config() -> qcheck.Config {
  qcheck.default_config() |> qcheck.with_seed(qcheck.seed(seed))
}

pub fn policy_never_holds_a_credential_test() {
  use mandate <- qcheck.run(config(), gen.mandate())
  assert policy.for_mandate(mandate).credentials == policy.NoCredentials
}

pub fn mandates_differing_only_in_non_authority_fields_derive_equal_policy_test() {
  use #(mandate, other) <- qcheck.run(
    config(),
    qcheck.tuple2(gen.mandate(), gen.mandate()),
  )
  // Keep the authority fields of the first and take everything else from
  // the second.
  let varied =
    model.Mandate(
      strength: mandate.strength,
      basis: other.basis,
      actor: other.actor,
      source: other.source,
      scope: model.Scope(other.scope.workspace, mandate.scope.approvals),
      policy_version: other.policy_version,
    )
  assert policy.for_mandate(varied) == policy.for_mandate(mandate)
}

pub fn policy_is_monotone_in_strength_test() {
  use mandate <- qcheck.run(config(), gen.mandate())
  let explicit =
    policy.for_mandate(model.Mandate(..mandate, strength: Explicit))
  let inferred =
    policy.for_mandate(model.Mandate(..mandate, strength: Inferred))
  assert policy.network_rank(explicit.network)
    >= policy.network_rank(inferred.network)
  assert policy.approval_rank(explicit.approvals)
    >= policy.approval_rank(inferred.approvals)
}

pub fn inferred_approvals_need_a_rule_that_grants_them_test() {
  use mandate <- qcheck.run(config(), gen.mandate())
  let inferred = model.Mandate(..mandate, strength: Inferred)
  let granted =
    model.Mandate(
      ..inferred,
      scope: model.Scope(inferred.scope.workspace, model.ApprovalsGranted),
    )
  let withheld =
    model.Mandate(
      ..inferred,
      scope: model.Scope(inferred.scope.workspace, model.ApprovalsNotGranted),
    )
  assert policy.for_mandate(granted).approvals == policy.ApprovalsToPerson
  assert policy.for_mandate(withheld).approvals == policy.ApprovalsRefused
  assert policy.for_mandate(withheld).network == policy.RegistriesOnly
}

// --- readiness ---------------------------------------------------------------------------

fn proof(commit: String) -> host.CheckPassed {
  host.passed(CommitId(commit), model.CommandDigest("d"), model.EntryId("e"))
}

pub fn only_a_ticket_in_progress_accepts_a_passing_check_test() {
  assert readiness.check_passed(readiness.InProgress, proof("a"))
    == Ok(readiness.Ready(proof("a")))
  assert readiness.check_passed(readiness.AwaitingReview, proof("a"))
    == Error(Nil)
  assert readiness.check_passed(readiness.Ready(proof("a")), proof("a"))
    == Error(Nil)
  let published = readiness.Published(model.PrincipalId("p"), CommitId("a"))
  assert readiness.check_passed(published, proof("a")) == Error(Nil)
}

pub fn a_new_commit_invalidates_every_readiness_test() {
  let published = readiness.Published(model.PrincipalId("p"), CommitId("a"))
  let all = [
    readiness.InProgress,
    readiness.AwaitingReview,
    readiness.Ready(proof("a")),
    published,
  ]
  list.each(all, fn(found) {
    assert readiness.new_commit(found) == readiness.InProgress
  })
}

pub fn protected_paths_send_work_to_review_only_from_progress_test() {
  assert readiness.protected_touched(readiness.InProgress)
    == readiness.AwaitingReview
  let ready = readiness.Ready(proof("a"))
  assert readiness.protected_touched(ready) == ready
}

pub fn a_person_may_publish_from_any_state_test() {
  let by = model.PrincipalId("p")
  let published = readiness.Published(by, CommitId("a"))
  list.each(
    [
      readiness.InProgress,
      readiness.AwaitingReview,
      readiness.Ready(proof("b")),
      published,
    ],
    fn(found) {
      assert readiness.person_publishes(found, by, CommitId("a")) == published
    },
  )
}

// A publish of the commit the check passed at is not past the check, so the
// ticket keeps its proof and the board keeps saying the check passed.
pub fn a_publish_of_the_passed_commit_keeps_the_proof_test() {
  let ready = readiness.Ready(proof("a"))
  assert readiness.person_publishes(
      ready,
      model.PrincipalId("p"),
      CommitId("a"),
    )
    == ready
}

pub fn a_ticket_needing_review_keeps_what_it_earned_test() {
  let ready = readiness.Ready(proof("a"))
  let published = readiness.Published(model.PrincipalId("p"), CommitId("a"))
  assert readiness.review_needed(readiness.InProgress)
    == readiness.AwaitingReview
  assert readiness.review_needed(readiness.AwaitingReview)
    == readiness.AwaitingReview
  assert readiness.review_needed(ready) == ready
  assert readiness.review_needed(published) == published
}

// --- protected paths ---------------------------------------------------------------------

pub fn a_literal_pattern_matches_one_path_and_a_directory_pattern_a_prefix_test() {
  assert protect.matches("Makefile", "Makefile")
  assert !protect.matches("docs/Makefile", "Makefile")
  assert protect.matches(".github/workflows/ci.yml", ".github/**")
  assert protect.matches(".github/x", ".github/**")
  assert !protect.matches(".githubx", ".github/**")
  assert !protect.matches(".github", ".github/**")
}

pub fn matching_ignores_case_and_a_leading_dot_slash_test() {
  assert protect.matches("makefile", "Makefile")
  assert protect.matches("MAKEFILE", "makefile")
  assert protect.matches("./Makefile", "Makefile")
  assert protect.matches(".GitHub/Workflows/a.yml", ".github/**")
}

pub fn there_is_no_pattern_language_beyond_the_trailing_directory_form_test() {
  assert !protect.matches("src/a.go", "src/*.go")
  assert !protect.matches("a.go", "*")
  assert !protect.matches("src/a.go", "src/**/a.go")
  assert protect.matches("src/*.go", "src/*.go")
}

pub fn a_diff_touching_any_protected_path_is_touched_test() {
  assert protect.scope(["src/a.go", "Makefile"], protect.default_paths)
    == model.ProtectedPathsTouched
  assert protect.scope(["src/a.go", "docs/b.md"], protect.default_paths)
    == model.ProtectedPathsUntouched
  assert protect.scope([], protect.default_paths)
    == model.ProtectedPathsUntouched
  assert protect.scope(["GNUmakefile"], protect.default_paths)
    == model.ProtectedPathsTouched
}

pub fn the_check_command_protects_the_files_it_names_test() {
  let patterns =
    protect.with_check(["Makefile"], "bash ./scripts/check.sh --fast")
  assert patterns == ["Makefile", "bash", "scripts/check.sh"]
  assert protect.scope(["scripts/check.sh"], patterns)
    == model.ProtectedPathsTouched
  assert protect.scope(["scripts/other.sh"], patterns)
    == model.ProtectedPathsUntouched
  assert protect.with_check(["Makefile"], "FOO=1 make -j4 check")
    == ["Makefile", "make", "check"]
}

// --- derived names -----------------------------------------------------------------------

pub fn an_answer_id_names_the_ticket_and_the_question_test() {
  assert model.answer_id(TicketId("t-c1"), 7) == TriggerId("a~t-c1~7")
  assert model.answer_id(TicketId("t-c1"), 7)
    != model.answer_id(TicketId("t-c1"), 8)
  assert model.answer_id(TicketId("t-c1"), 7)
    != model.answer_id(TicketId("t-c2"), 7)
}

pub fn a_ticket_id_is_a_function_of_its_trigger_test() {
  assert model.ticket_for(model.TriggerId("c1")) == model.TicketId("t-c1")
}

pub fn a_branch_name_is_ref_safe_and_injective_test() {
  use #(left, right) <- qcheck.run(
    config(),
    qcheck.tuple2(gen.ticket_id(), gen.ticket_id()),
  )
  let branch = model.branch_name(left)
  assert string.starts_with(branch, "project/")
  assert !string.contains(branch, " ")
  assert !string.contains(branch, "..")
  assert !string.contains(branch, "~")
  assert { left == right } == { branch == model.branch_name(right) }
}

pub fn a_request_key_names_project_ticket_and_sequence_test() {
  let key = model.request_key(model.ProjectId("p1"), model.TicketId("t-c1"), 3)
  assert key == "project:p1:t-c1:3"
  let other =
    model.request_key(model.ProjectId("p1"), model.TicketId("t-c1"), 4)
  assert key != other
}

pub fn a_title_is_capped_and_never_empty_test() {
  let long = string.repeat("é", 200)
  let capped = model.title_text(model.title(long))
  assert string.length(capped) == model.max_title_codepoints
  assert model.title_text(model.title("")) == "untitled"
  use text <- qcheck.run(config(), gen.text())
  let once = model.title_text(model.title(text))
  assert model.title_text(model.title(once)) == once
}

// A run of a hundred calls reads far more from the cache than it says, and one
// that only reads still spends its allowance.
pub fn cached_tokens_count_a_tenth_of_an_allowance_test() {
  assert gate.charged(fresh: 0, cached: 0) == 0
  assert gate.charged(fresh: 0, cached: 1) == 1
  assert gate.charged(fresh: 7, cached: 20) == 9
  let long_run = gate.charged(fresh: 514_000, cached: 16_000_000)
  assert gate.allowance(tokens: long_run, ran_ms: 0) == Ok(Nil)
  let only_reads = gate.charged(fresh: 0, cached: gate.max_limited_tokens * 10)
  assert result.is_error(gate.allowance(tokens: only_reads, ran_ms: 0))
}
