//// A project worker's repository on another machine and its commits back
//// (protocol-change/149), over the real executor host.
////
//// The project is the production `project_repo` over an owner checkout, and its
//// clone is cut as an assignment's is. The executor is `support/executor_rig`:
//// another checkout of other history, a worktree workspace and a session
//// attached through the real surface. The tests are the worker: they commit in
//// the session's own tree and ask what the host then reads here.

import broker/exec
import client/daemon/project_host
import client/daemon/project_start
import client/internal/ffi_os
import client/project_remote
import client/project_repo
import client/session_states.{SessionStates}
import client/state_node
import client/state_object
import client/state_service
import client/state_store
import client/worktree_git
import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import project/model
import simplifile
import support/executor_rig
import support/project_rig
import support/worktree_rig
import telemetry/log

// The project's side and the worker's tree on the executor, with the project's
// starting commit put into that tree.
type Scene {
  Scene(
    rig: worktree_rig.Rig,
    node: state_node.StateNode,
    layout: project_repo.Layout,
    clone: String,
    start: String,
    plane: executor_rig.Plane,
    states: session_states.SessionStates,
    tree: String,
  )
}

fn node_of(rig: worktree_rig.Rig) -> state_node.StateNode {
  let root = rig.state <> "/node"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(root)
    as "the node's state root is made"
  worktree_rig.establish(root)
  let assert Ok(store) =
    state_store.open(state_store.directory(root), state_store.default_limits)
    as "the node's store opens"
  let assert Ok(service) =
    state_service.start(store, fn() { ffi_os.system_time_ms() / 1000 })
    as "the node's store is served"
  let assert Ok(here) = simplifile.current_directory()
    as "the test runner has a working directory"

  // The clone lies under the daemon's state root and not under the node's own,
  // so the runner is given the state root the clone is in.
  let assert Ok(git) =
    worktree_git.start(worktree_git.Config(
      helper_path: here <> "/../sandbox/loom-exec",
      scratch: rig.state <> "/state-git",
      state_root: rig.state,
      credentials: [],
      path: "",
      demand: exec.BestEffort,
    ))
    as "the sandboxed Git starts"
  state_node.StateNode(
    endpoint: state_service.endpoint(service),
    store: option.Some(store),
    git: option.Some(git),
    state_root: rig.state,
    credentials: [],
    logger: log.discard(),
  )
}

fn scene(name: String) -> Scene {
  let rig = worktree_rig.rig_at(name, "main")
  worktree_rig.write(rig.root <> "/only-here", "the owner's\n")
  worktree_rig.git(rig.root, ["add", "only-here"])
  worktree_rig.git(rig.root, ["commit", "--quiet", "-m", "owner's work"])
  let layout = project_rig.started(rig)
  let clone = project_rig.cloned(rig, layout, project_start.tree_name("t-a", 1))
  let start = worktree_rig.git(clone, ["rev-parse", "HEAD"])

  // The executor's checkout never had the owner's commit.
  let plane = executor_rig.serve(name <> "-exec")
  let attached = executor_rig.attach(plane, 1, "runner")
  let node = node_of(rig)
  assert project_remote.put(node, clone, attached.states) == Ok(Nil)
  Scene(
    rig:,
    node:,
    layout:,
    clone:,
    start:,
    plane:,
    states: attached.states,
    tree: executor_rig.tree_of(plane, 1),
  )
}

fn stop(scene: Scene) -> Nil {
  executor_rig.stop(scene.plane)
  project_rig.stop(scene.rig)
}

fn observed(scene: Scene) -> Result(project_host.Intake, String) {
  project_start.observe_brought(
    scene.node,
    scene.layout,
    scene.rig.trees,
    project_host.ObserveRequest("t-a", 1, option.Some(worktree_rig.session(1))),
    scene.states,
  )
}

pub fn a_worker_elsewhere_starts_at_the_projects_commit_and_its_commits_come_back_test() {
  let scene = scene("remote-round")
  assert worktree_rig.git(scene.tree, ["rev-parse", "HEAD"]) == scene.start
  assert worktree_rig.exists(scene.tree <> "/only-here")

  // The commit made there is taken into the host repository here, with the
  // paths the host itself reads from it.
  let head = project_rig.commit(scene.tree, [#("src/a.go", "package a\n")])
  let assert Ok(project_host.Taken(found)) = observed(scene)
    as "the commit is taken"
  assert found.commit == head
  assert found.changed == ["src/a.go"]
  assert worktree_rig.git(scene.clone, ["rev-parse", "HEAD"]) == head

  // Reading it again finds the same, since a daemon may stop between the two.
  assert observed(scene) == Ok(project_host.Taken(found))
  stop(scene)
}

pub fn putting_the_same_commit_twice_changes_nothing_test() {
  let scene = scene("remote-twice")
  assert project_remote.put(scene.node, scene.clone, scene.states) == Ok(Nil)
  assert worktree_rig.git(scene.tree, ["rev-parse", "HEAD"]) == scene.start
  stop(scene)
}

pub fn a_worker_that_rewrote_its_commit_is_read_at_the_new_one_test() {
  let scene = scene("remote-amend")
  let first = project_rig.commit(scene.tree, [#("a.txt", "one\n")])
  let assert Ok(project_host.Taken(_)) = observed(scene)
    as "the first commit is taken"

  // An amended commit does not follow from the one already here.
  worktree_rig.write(scene.tree <> "/a.txt", "two\n")
  worktree_rig.git(scene.tree, ["commit", "--quiet", "-a", "--amend", "-m", "b"])
  let second = worktree_rig.git(scene.tree, ["rev-parse", "HEAD"])
  assert second != first
  let assert Ok(project_host.Taken(found)) = observed(scene)
    as "the amended commit is taken"
  assert found.commit == second
  stop(scene)
}

pub fn changes_a_worker_elsewhere_did_not_commit_wait_for_a_person_test() {
  let scene = scene("remote-dirty")
  let head = project_rig.commit(scene.tree, [#("a.txt", "one\n")])
  worktree_rig.write(scene.tree <> "/forgotten.txt", "not committed\n")
  assert observed(scene)
    == Ok(project_host.Withheld(head, model.UncommittedChanges))

  // What was not committed stays where it is.
  assert !worktree_rig.exists(scene.clone <> "/forgotten.txt")
  stop(scene)
}

pub fn a_worker_that_committed_nothing_is_read_as_one_here_would_be_test() {
  let scene = scene("remote-nothing")
  let assert Ok(here) =
    project_start.observe(
      scene.layout,
      scene.rig.trees,
      project_host.ObserveRequest("t-a", 1, None),
    )
    as "the clone is read"
  assert observed(scene) == Ok(here)
  stop(scene)
}

// A routine's tree before its second run and later ones: what the program added is
// there, what the project gained is there, and only that was sent.
pub fn a_routines_tree_follows_the_project_and_keeps_its_files_test() {
  let scene = scene("remote-renew")
  let project = scene.rig.root
  let renew = fn(sent, states) {
    project_remote.renew(scene.node, project, sent, states)
  }
  let bases = process.new_subject()
  let watched =
    SessionStates(..scene.states, renew: fn(state: state_object.State) {
      process.send(bases, state.base)
      scene.states.renew(state)
    })
  let first = worktree_rig.git(project, ["rev-parse", "HEAD"])
  assert renew(None, watched) == Ok(first)
  assert process.receive(bases, 0) == Ok(None)

  // With nothing new, nothing crosses.
  worktree_rig.write(scene.tree <> "/seen.txt", "12")
  assert renew(Some(first), watched) == Ok(first)
  assert process.receive(bases, 0) == Error(Nil)

  let second = project_rig.commit(project, [#("new.txt", "new\n")])
  assert renew(Some(first), watched) == Ok(second)
  assert process.receive(bases, 0) == Ok(Some(first))
  assert worktree_rig.git(scene.tree, ["rev-parse", "HEAD"]) == second
  assert worktree_rig.exists(scene.tree <> "/new.txt")
  assert simplifile.read(scene.tree <> "/seen.txt") == Ok("12")

  // A project that was moved back, and a tree the program committed in, both get
  // the whole history again and end at the project's commit.
  worktree_rig.git(project, ["reset", "--quiet", "--hard", first])
  assert renew(Some(second), watched) == Ok(first)
  assert process.receive(bases, 0) == Ok(None)
  assert !worktree_rig.exists(scene.tree <> "/new.txt")
  worktree_rig.write(scene.tree <> "/own.txt", "own\n")
  worktree_rig.git(scene.tree, ["add", "own.txt"])
  worktree_rig.git(scene.tree, ["commit", "--quiet", "-m", "own"])
  assert renew(Some(first), watched) == Ok(first)
  assert worktree_rig.git(scene.tree, ["rev-parse", "HEAD"]) == first
  assert simplifile.read(scene.tree <> "/seen.txt") == Ok("12")
  assert !worktree_rig.exists(scene.tree <> "/own.txt")

  // An executor that does not answer is not sent everything for it.
  let away =
    SessionStates(..scene.states, capture: fn(_, _) {
      Error(session_states.Later("away"))
    })
  assert renew(Some(first), away) == Error("away")
  stop(scene)
}

pub fn an_executor_that_is_away_is_asked_again_and_a_refusal_goes_to_a_person_test() {
  let scene = scene("remote-away")
  let answering = fn(failure) {
    Scene(
      ..scene,
      states: SessionStates(..scene.states, capture: fn(_, _) { Error(failure) }),
    )
  }
  assert observed(answering(session_states.Later("away"))) == Error("away")
  assert observed(answering(session_states.Final("the tree is gone")))
    == Ok(project_host.NotTaken(scene.start, "the tree is gone"))
  stop(scene)
}

pub fn a_workspace_that_takes_no_state_is_refused_before_anything_is_sent_test() {
  let scene = scene("remote-unfit")
  let unfit =
    SessionStates(
      ..scene.states,
      fit: Error("the workspace is shared"),
      apply: fn(_) { panic as "nothing is applied" },
    )
  assert project_remote.put(scene.node, scene.clone, unfit)
    == Error("the workspace is shared")

  // A daemon with no store says so in words for a person.
  let assert Error(reason) =
    project_remote.put(state_node.none(), scene.clone, scene.states)
    as "a node with no store sends nothing"
  assert string.contains(reason, "no state store")
  stop(scene)
}
