//// Moving a project worker's repository to another machine and its commits back
//// (protocol-change/149).
////
//// A worker on an executor works in a worktree the executor made of a workspace
//// it registered. That tree starts wherever the executor's checkout is, and the
//// project's own starting commit is here. When the worker reports, its commits
//// are there, and the host reads, checks and publishes only from its own
//// repository here. This module is the two crossings.
////
//// ## The clone that stays here
////
//// The host cuts the assignment's clone on this machine as it does for a local
//// worker, and no session works in it. It is where the starting commit is read
//// from, and where returned commits land before `project_repo.intake` judges
//// them. The rest of the project then has nothing to know: intake, release and
//// the next assignment read the same path whichever machine did the work. Its
//// branch, `loom/<name>`, is never moved after the cut, so it records the commit
//// the worker was given, and `HEAD` is detached at the newest commit brought back.
////
//// ## What is trusted
////
//// Nothing that comes back. A returned bundle is compared with its description
//// and unpacked by `state_apply.apply_returned`, which runs no hook and reaches
//// no network, and it may ask for no history but the commit that was sent. The
//// intake afterwards fetches the commit with object checks on, exactly as it
//// does from a clone a local worker wrote.
////
//// ## Repeating
////
//// Both crossings may be repeated from the start. A transfer resumes at the
//// bytes the receiver holds, an apply of the commit a tree already has changes
//// nothing, and a commit already brought back is found under its ref.
////
//// ## Flow
////
//// `put` → (the worker works) → `bring` → `land`, and `renew` before each run of a routine
////
//// 1. `put` bundles the clone's start with its whole history, sends it to the
////    executor's store and has the executor check it out in the session's tree.
//// 2. `renew` is the same for a routine, whose session stays from one run to the
////    next: it sends what the project gained since the last one (protocol-change/172).
//// 3. `bring` asks the executor for the commits made on top of that start,
////    fetches them into this machine's store and moves the clone's `HEAD` to them.

import client/project_repo
import client/repository_snapshot
import client/session_states.{type SessionStates}
import client/state_apply
import client/state_capture
import client/state_node.{type StateNode}
import client/state_object.{type State}
import client/state_store
import client/state_transfer
import client/worktrees.{type Worktrees}
import gleam/bool
import gleam/option.{type Option, None, Some}
import gleam/result

/// What was found on the other machine.
pub type Brought {
  /// The clone's `HEAD` is the worker's newest commit, or its start when the
  /// worker has committed nothing, and the worker's tree holds nothing else.
  Whole

  /// The same, but the worker's tree also holds changes it did not commit.
  Unsaved

  /// The executor or this machine would not carry the commits, for a reason that
  /// asking again does not change.
  Refused(
    /// Why, in words for a person.
    reason: String,
  )
}

/// Puts the clone's starting commit into a session's tree on its executor. It
/// must run before the session's first turn, because it replaces the tree.
///
/// The whole history is sent and not a part of it: what the executor's checkout
/// holds is not known here, and a worker may need any of it.
///
/// ## Examples
///
/// ```gleam
/// // project_remote.put(node, "/s/projects/p-1/tickets/t-a-1", states) == Ok(Nil)
/// ```
pub fn put(
  node: StateNode,
  clone: String,
  states: SessionStates,
) -> Result(Nil, String) {
  // An executor whose workspace takes no state is refused before the history is
  // bundled, with the reason its census gave.
  use Nil <- result.try(states.fit)
  use #(capturer, store) <- result.try(means(node))
  use captured <- result.try(state_capture.capture_committed(
    capturer,
    clone,
    repository_snapshot.Primary,
    state_object.Full,
  ))

  // A full capture always has a commit to describe.
  use state <- result.try(option.to_result(
    captured,
    "the worker's clone has no commit to send",
  ))
  use Nil <- result.try(delivered(
    state_transfer.send(store, state.hash, states.link),
    "sending the repository to `" <> states.executor <> "`",
  ))
  use tip <- result.try(
    states.apply(state) |> result.map_error(fn(failure) { failure.reason }),
  )

  // The executor answers the commit it checked out, and any other than the one
  // sent would start the worker somewhere nobody chose.
  case tip == state.tip {
    True -> Ok(Nil)
    False ->
      Error(
        "the executor `" <> states.executor <> "` checked out another commit",
      )
  }
}

/// Brings a routine's tree on its executor to the commit the project's checkout is
/// at, and answers that commit. The files the routine added stay.
///
/// `sent` is the commit an earlier call answered. Only what came after it is
/// sent, because a store keeps every bundle for days and has a limit: the whole
/// history of a large project before every run would fill it, and then no worker
/// could start either. The whole history goes when there is no such commit, when
/// the project was moved back behind it, and when the executor no longer has it.
///
/// ## Examples
///
/// ```gleam
/// // project_remote.renew(node, "/work/project", None, states) -> Ok("1f0c...")
/// ```
pub fn renew(
  node: StateNode,
  project: String,
  sent: Option(String),
  states: SessionStates,
) -> Result(String, String) {
  use Nil <- result.try(states.fit)
  use #(capturer, store) <- result.try(means(node))
  let crossing = crossed(capturer, store, project, _, states)

  // What the other side answers decides whether the whole history is worth a try.
  let outcome = case sent {
    None -> crossing(state_object.Full)
    Some(base) ->
      case since(crossing, base, states) {
        Error(session_states.Final(..)) -> crossing(state_object.Full)
        settled -> settled
      }
  }

  result.map_error(outcome, fn(failure) { failure.reason })
}

/// Sends what the project gained after `base`. When it gained nothing, the tree is
/// asked whether it is still there: an executor that lost its disk made the tree
/// again from a checkout of its own, and that would pass for the project's.
fn since(
  crossing: fn(state_object.Basis) -> Result(String, session_states.Failure),
  base: String,
  states: SessionStates,
) -> Result(String, session_states.Failure) {
  use tip <- result.try(crossing(state_object.Thin(base)))
  use <- bool.guard(when: tip != base, return: Ok(tip))
  use found <- result.try(states.capture(
    state_object.Thin(base),
    state_object.CommittedOnly,
  ))

  // No commit beyond the base means that the tree's `HEAD` is the base.
  case found {
    None -> Ok(base)
    Some(_) ->
      Error(session_states.Final("the routine's tree has other commits"))
  }
}

/// One crossing for a routine: captures the project's commits against a basis and
/// has the executor check them out. With nothing beyond a thin basis it sends
/// nothing and answers the basis.
fn crossed(
  capturer: state_capture.Capturer,
  store: state_store.Store,
  project: String,
  basis: state_object.Basis,
  states: SessionStates,
) -> Result(String, session_states.Failure) {
  // A checkout that no longer follows from the basis is refused by the capture.
  use captured <- result.try(
    state_capture.capture_committed(
      capturer,
      project,
      repository_snapshot.Primary,
      basis,
    )
    |> result.map_error(session_states.Final),
  )

  // Nothing beyond a thin basis means that the other side has it all.
  case captured, basis {
    None, state_object.Thin(base) -> Ok(base)
    None, state_object.Full ->
      Error(session_states.Final("the project's checkout has no commit to send"))
    Some(state), _ -> {
      use Nil <- result.try(
        delivered(
          state_transfer.send(store, state.hash, states.link),
          "sending the project to `" <> states.executor <> "`",
        )
        |> result.map_error(session_states.Later),
      )
      states.renew(state)
    }
  }
}

/// Brings the commits a session made on its executor into the clone here, and
/// leaves the clone's `HEAD` at the newest one.
///
/// The commits are asked for on top of the start each time and not on top of
/// what was brought before, so a worker that amended or rebased its own commits
/// since its last report is read like any other. An `Error` is a failure that may
/// pass, such as an executor that is away.
///
/// ## Examples
///
/// ```gleam
/// // project_remote.bring(node, trees, layout, "t-a-1", states)
/// // -> Ok(project_remote.Whole)
/// ```
pub fn bring(
  node: StateNode,
  trees: Worktrees,
  layout: project_repo.Layout,
  name: String,
  states: SessionStates,
) -> Result(Brought, String) {
  use start <- result.try(project_repo.start_of(trees, layout, name))
  let basis = state_object.Thin(start)

  // Only commits travel. What the tree holds beside them is asked separately,
  // because a snapshot of it would arrive as a commit the worker never made.
  use committed <- asked(states.capture(basis, state_object.CommittedOnly))

  // No commit means the clone stays at, or goes back to, the commit it was cut at.
  use landed <- result.try(case committed {
    None -> project_repo.move_head(trees, layout, name, start) |> result.map(Ok)
    Some(state) -> land(node, trees, layout, name, states, start, state)
  })

  // A refusal of the commits ends the matter before the tree is asked about.
  case landed {
    Error(reason) -> Ok(Refused(reason))
    Ok(Nil) -> {
      let tree = states.capture(basis, state_object.WithWorkingTree)
      tree_beside(committed, tree)
    }
  }
}

/// Reads the answer about the whole tree beside what the commits said.
///
/// A clean tree still at its start has nothing to bundle, and the executor
/// answers that with a refusal like any other. No commit was made then, so
/// nothing can be accepted whatever the refusal meant, and it is read as a tree
/// with nothing in it. Beside real commits a refusal is a refusal.
fn tree_beside(
  committed: Option(State),
  tree: Result(Option(State), session_states.Failure),
) -> Result(Brought, String) {
  // Only that one pair of answers is read differently from what it says.
  case committed, tree {
    None, Error(session_states.Final(..)) -> Ok(Whole)
    _, _ -> {
      use found <- asked(tree)
      Ok(tidiness(found))
    }
  }
}

/// Goes on with an answer of the executor. One that says "later" is an error the
/// caller retries, and one that says "never" is a refusal for a person.
fn asked(
  answer: Result(a, session_states.Failure),
  next: fn(a) -> Result(Brought, String),
) -> Result(Brought, String) {
  case answer {
    Ok(value) -> next(value)
    Error(session_states.Later(reason:)) -> Error(reason)
    Error(session_states.Final(reason:)) -> Ok(Refused(reason))
  }
}

/// Whether a capture of the whole tree had to add a commit of its own, which it
/// does only for changes no commit has.
fn tidiness(tree: Option(State)) -> Brought {
  case tree {
    None -> Whole
    Some(state) ->
      case state.dirty {
        state_object.Clean -> Whole
        state_object.Dirty -> Unsaved
      }
  }
}

/// Fetches a captured state into this machine's store and unpacks it into the
/// clone. The inner error is a bundle that was judged and refused.
fn land(
  node: StateNode,
  trees: Worktrees,
  layout: project_repo.Layout,
  name: String,
  states: SessionStates,
  start: String,
  state: State,
) -> Result(Result(Nil, String), String) {
  use #(_capturer, store) <- result.try(means(node))
  use git <- result.try(option.to_result(node.git, no_means))
  use Nil <- result.try(delivered(
    state_transfer.pull(node.endpoint, state.hash, from: states.link),
    "fetching the commits from `" <> states.executor <> "`",
  ))
  use found <- result.try(state_store.get(store, state.hash))
  use held <- result.try(option.to_result(
    found,
    "the fetched commits are not in the state store",
  ))

  // The clone made the start itself and still holds it, so the bundle it was
  // sent as is never opened here and only its tip is compared.
  let sent =
    state_apply.Sent(
      bundle: "",
      state: state_object.State(..state, tip: start, base: None),
    )
  let applied =
    state_apply.apply_returned(
      git,
      project_repo.clone_path(layout, name),
      "worker",
      sent,
      held.path,
      state,
    )

  // Moving `HEAD` is this machine's own step, and its failure may pass.
  case applied {
    Error(reason) -> Ok(Error(reason))
    Ok(returned) ->
      project_repo.move_head(trees, layout, name, returned.tip)
      |> result.map(Ok)
  }
}

/// What this machine needs to move a repository, or a sentence saying it has not
/// got it.
fn means(
  node: StateNode,
) -> Result(#(state_capture.Capturer, state_store.Store), String) {
  case state_node.capturer(node), node.store {
    Some(capturer), Some(store) -> Ok(#(capturer, store))
    _, _ -> Error(no_means)
  }
}

const no_means =
  "this daemon cannot move a repository to another machine: it has no state store or no sandboxed Git"

/// Reads the end of a transfer. Every end but delivery is an error the caller
/// may retry, since a receiver with no room may have some later.
fn delivered(
  outcome: state_transfer.Outcome,
  doing: String,
) -> Result(Nil, String) {
  case outcome {
    state_transfer.Delivered -> Ok(Nil)
    state_transfer.Declined(refusal:) ->
      Error(doing <> " was refused: " <> state_transfer.describe(refusal))
    state_transfer.Faulted(reason:) -> Error(doing <> " failed: " <> reason)
    state_transfer.Silent | state_transfer.Stalled ->
      Error(doing <> " did not finish")
  }
}
