//// Starting projects: the daemon's half of project mode that creates rows,
//// sessions and actors.
////
//// `client/daemon/project_host` is the actor and knows nothing of the
//// catalogue or the registry. This module is what fills its `Ports` from them
//// and what creates a project, starts the actors of the projects that exist,
//// and reopens their sessions at boot.
////
//// ## Flow
////
//// `create` → `ensure_running` → `ports_for` → `start_worker` → `reopen`
////
//// 1. `create` makes a project for a workspace: its private directory, the
////    router's registration, the catalogue row, the actor, and last the
////    router session's open. The project id is a function of the workspace,
////    so creating twice is the same project.
//// 2. `ensure_running` starts a project's actor once and records it in the
////    table, so a session built afterwards can find its handle. Its callers
////    hold the project, so overlapping requests cannot start two.
//// 3. `ports_for` builds the closures the actor performs effects with.
//// 4. `start_worker` makes a worker session in a clone of the project's
////    checkout. The registration is reserved first and bound to its
////    assignment second, and only then opened, so the session's builder reads
////    its standing before it builds.
//// 5. `reopen` runs at boot. It starts each active project's actor, then
////    opens its router and the sessions of its live assignments.
////
//// ## Why a clone is named from the ticket
////
//// A session's id is minted when its registration is reserved, and its
//// workspace is part of that reservation, so the clone has to exist before the
//// id does. The clone is therefore named from the ticket and the assignment,
//// and its branch is `loom/<ticket>-<seq>`.
////
//// ## Why a worker never has the owner's repository
////
//// A worker's workspace is a clone made by the host under the state root, not
//// a linked worktree of the owner's checkout (`client/project_repo`). A linked
//// worktree's session policy would have to make the checkout's `.git`
//// writable, and a worker fed hostile text could plant a hook there that the
//// owner's next Git command runs. Everything the host decides afterwards, the
//// diff, the check and the push, reads the host repository, which no worker
//// can write. `seat` also refuses to build a worker session on a clone whose
//// `.git` is not a directory, because the session policy would otherwise
//// widen to the Git directory that file names.

import broker/policy
import client/catalog
import client/daemon/manager
import client/daemon/profiles
import client/daemon/project_book.{type Book}
import client/daemon/project_desk
import client/daemon/project_host
import client/daemon/project_places
import client/daemon/project_shelf
import client/daemon/project_teams.{type Teams}
import client/daemon/project_verdict
import client/goalcheck
import client/goalstate
import client/install
import client/internal/ffi_os
import client/jev as transport
import client/mcp
import client/peer_mail
import client/project_checker
import client/project_handover
import client/project_jail
import client/project_judge
import client/project_judge_session
import client/project_lookup
import client/project_lookup_tools
import client/project_packs
import client/project_place.{type Place}
import client/project_poller
import client/project_publish
import client/project_relay
import client/project_remote
import client/project_repo
import client/project_scan
import client/project_settings
import client/project_sources
import client/project_standing
import client/project_store
import client/project_team.{type Team}
import client/project_template
import client/project_transcript
import client/projectseam
import client/routine_script
import client/serve
import client/session_states.{type SessionStates}
import client/state_node.{type StateNode}
import client/system_prompt
import client/workspaces
import client/worktrees.{type Worktrees}
import core/agency_limits
import core/ids
import core/json
import core/message
import filepath
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam_mcp/json as mcp_json
import gleam_mcp/protocol as mcp_protocol
import host/bootstrap
import project/gate
import project/model
import project/policy as project_policy
import simplifile
import storage/catalogue
import storage/domain
import storage/sqlite
import telemetry/field
import telemetry/log.{type Logger}
import tools/project_files
import weft/poll

/// Everything project startup needs from the daemon.
pub type Env {
  Env(
    /// The table of running projects.
    book: Book,
    /// The session registry.
    registry: manager.Manager(serve.Resident),
    /// The private directory sessions' stores live in.
    sessions: String,
    /// The daemon's state root; projects live under `projects/`.
    state_root: String,
    /// A fresh id generator.
    generator: fn() -> ids.Generator,
    /// The captured domain configuration reference for new sessions.
    domain_configuration: String,
    /// Builds the worktree service over a project's checkout, or says why it
    /// cannot (the sandbox helper is missing, say).
    worktrees_for: fn(workspaces.Workspace) -> Result(Worktrees, String),
    /// The system clock in Unix milliseconds.
    now_ms: fn() -> Int,
    /// General worker slots per project.
    max_workers: Int,
    /// What a project does with a worker's finished work: its check, its
    /// protected paths and whether it may publish. It comes from `[project]`
    /// and is the owner's alone.
    policy: project_host.Policy,
    /// The transport to Jev, built once when the daemon starts from the key in
    /// its environment. A daemon with no key holds a client that answers every
    /// request with `NoKey`.
    jev: transport.Client,
    /// What moves a repository to another machine and commits back, for a
    /// project whose workers run elsewhere.
    states: StateNode,
    /// The projects that publish through a tool of an MCP server.
    handovers: List(project_handover.Handover),
    /// The configured MCP servers and how to start one, read when a publish needs
    /// them, so that no secret of theirs is held in between.
    mcp_servers: fn() -> Result(#(List(catalog.McpServer), mcp.Options), String),
    /// Where startup reports.
    logger: Logger,
  )
}

/// What the control commands may ask of project mode: the running projects and
/// the creation of a new one. The daemon builds it once the registry is ready.
pub type Control {
  Control(
    /// The running projects.
    book: Book,
    /// Creates a project for a workspace and a name on a model profile, or finds
    /// the existing one, which keeps the profile it has.
    create: fn(String, String, Option(String)) -> Result(Created, NotCreated),
    /// The judge a live verdict of a project runs: how a scratch session of its
    /// router's prompt and model decides a trial, and what bounds the run. It
    /// is asked for only when a live verdict is, and answers a sentence when
    /// the router's model cannot be resolved.
    judge: fn(String) -> Result(project_judge.Judge, String),
    /// What a verdict needs to measure Jev: the setting in force and the
    /// transport with its key.
    jev: project_verdict.Jev,
    /// The teams that relays bring for the projects (protocol-change/166).
    teams: TeamDoor,
    /// What a person holds of a project beyond its board: its details, its
    /// member sessions, and archive and restore (protocol-change/138).
    places: project_places.Places,
    /// The projects' shared files (protocol-change/151).
    files: project_shelf.Shelf,
  )
}

/// What the control commands may do about teams. Who is asking is judged behind it, since
/// a relay's member may use the first two.
pub type TeamDoor {
  TeamDoor(
    /// Takes a team for a project.
    take: fn(String, project_relay.Caller, project_team.Asking) ->
      Result(Team, project_relay.Refusal),
    /// Ends a team, named by its project, its relay and the digest of what was signed.
    end: fn(String, project_relay.Caller, String, String) ->
      Result(Team, project_relay.Refusal),
    /// The teams of a project, those that are over among them.
    of: fn(String) -> Result(List(Team), Nil),
  )
}

/// A door for a control that serves only a board. Nobody may bring a team there.
///
/// ## Examples
///
/// ```gleam
/// assert project_start.no_teams().of("p-1") == Ok([])
/// ```
pub fn no_teams() -> TeamDoor {
  TeamDoor(
    take: fn(_, _, _) { Error(project_relay.NotAllowed) },
    end: fn(_, _, _, _) { Error(project_relay.NotAllowed) },
    of: fn(_) { Ok([]) },
  )
}

/// The door over the process that keeps the teams.
///
/// ## Examples
///
/// ```gleam
/// // project_start.team_door(env, teams)
/// ```
pub fn team_door(env: Env, teams: Teams) -> TeamDoor {
  TeamDoor(
    take: fn(project, caller, asking) {
      take_team(env, teams, project, caller, asking)
    },
    end: fn(project, caller, source, team) {
      end_team(env, teams, project, caller, source, team)
    },
    of: fn(project) { project_teams.of_project(teams, project) },
  )
}

/// A created project, for the control reply.
pub type Created {
  Created(
    /// The project's id.
    project: String,
    /// The workspace it is bound to.
    workspace: String,
    /// The router's session id.
    router_session: String,
    /// Whether the project is active or archived. An archived one was answered
    /// as it is and not started.
    state: catalogue.ProjectState,
    /// The model profile the project is on, which is its router's, or `None`
    /// for the `[roles]` default. A project that already existed answers its
    /// own and not the one asked for, so a client can say which it was.
    profile: Option(String),
  )
}

/// Why a project was not created. A profile that cannot be used is the person's
/// to correct and is told in the words a session's creation uses, so it is kept
/// apart from every other failure.
pub type NotCreated {
  /// The configuration does not define the profile, or cannot be read.
  ProfileRefused(refusal: profiles.Refusal)

  /// Anything else that stopped the creation, in words.
  NotMade(words: String)
}

/// The project id for a canonical workspace: `p-` and twelve hex digits of
/// the path's SHA-256. The id is a function of the workspace, so creating a
/// project twice finds the first one.
///
/// ## Examples
///
/// ```gleam
/// assert project_start.project_id("/work/repo") == project_start.project_id("/work/repo")
/// ```
pub fn project_id(workspace: String) -> String {
  let digest =
    crypto.hash(crypto.Sha256, bit_array.from_string(workspace))
    |> bit_array.base16_encode
    |> string.lowercase
  "p-" <> string.slice(digest, 0, 12)
}

/// Creates the project for a workspace, or finds the one it has, and makes
/// sure its actor and router session are running. An archived project is
/// answered as it is and not started: only `projects.restore` brings one back
/// (protocol-change/138).
///
/// The router is registered on `profile`, and `start_worker` starts the
/// project's workers on whatever profile the router is on. A profile the
/// configuration does not define is refused before anything is made, because a
/// router reserved on it could never open and its request key would stay taken.
///
/// ## Examples
///
/// ```gleam
/// // project_start.create(env, "/work/repo", "repo", Some("codex"))
/// ```
pub fn create(
  env: Env,
  workspace: String,
  name: String,
  profile: Option(String),
) -> Result(Created, NotCreated) {
  use Nil <- result.try(
    profiles.check_choice(env.domain_configuration, profile, None)
    |> result.map_error(ProfileRefused),
  )
  create_checked(env, workspace, name, profile) |> result.map_error(NotMade)
}

/// The creation, once the profile is known to be one the configuration defines.
fn create_checked(
  env: Env,
  workspace: String,
  name: String,
  profile: Option(String),
) -> Result(Created, String) {
  use canonical <- result.try(
    bootstrap.canonical_directory(workspace)
    |> result.replace_error("the workspace is not a directory"),
  )
  let id = project_id(canonical)

  // Everything from the look at the catalogue to the router's open is one held
  // step, so an overlapping create, restore or archive of the same workspace
  // happens wholly before it or wholly after it.
  project_book.holding(env.book, id, fn() {
    use existing <- result.try(project_of(env, canonical))

    // A workspace that already has a project keeps it.
    use found <- result.try(case existing {
      Some(found) -> Ok(found)
      None -> make_project(env, id, canonical, name, profile)
    })

    // The registration is read back, since a project that already existed is on
    // its own profile and not on the one this call named.
    use router <- result.try(router_registration(env, found))

    let created =
      Created(
        project: found.id,
        workspace: found.workspace,
        router_session: found.router_session,
        state: found.state,
        profile: router.profile,
      )

    // An actor started for an archived project would take posts while the
    // catalogue says the project takes none.
    case found.state {
      catalogue.ProjectArchived -> Ok(created)
      catalogue.ProjectActive -> {
        use _handle <- result.try(ensure_running(env, found))
        open_router(env, found) |> result.replace(created)
      }
    }
  })
  |> result.flatten
}

/// The registration of a project's router as the registry has it now. Its
/// profile is the project's: it is the one `create` was given until the owner
/// switches the router's session with `/profile`.
fn router_registration(
  env: Env,
  project: catalogue.Project,
) -> Result(catalogue.Registration, String) {
  manager.get(env.registry, project.router_session)
  |> result.map(fn(view) { view.registration })
  |> result.map_error(fn(error) { string.inspect(error) })
}

/// The project of a canonical workspace, as the catalogue has it now.
fn project_of(
  env: Env,
  workspace: String,
) -> Result(Option(catalogue.Project), String) {
  in_catalogue(env, fn(store) {
    catalogue.project_of_workspace(store, workspace)
  })
  |> result.map_error(catalogue_text)
}

/// The judge a live verdict of a project runs. It reads the router
/// registration's settings the way the router's own session would be opened
/// with them (`settings_of`, which the daemon supplies because only it holds
/// the session defaults), and builds a scratch session's ground from them. The
/// router is not opened or touched: its registration is only read.
///
/// ## Examples
///
/// ```gleam
/// // project_start.judge(env, settings_of, "p-0123456789ab")
/// ```
pub fn judge(
  env: Env,
  settings_of: fn(catalogue.Registration, domain.Domain) ->
    Result(serve.Settings, String),
  project: String,
) -> Result(project_judge.Judge, String) {
  use handle <- result.try(
    project_book.get(env.book, project)
    |> result.map_error(fn(_) { "project " <> project <> " is not running" }),
  )
  use view <- result.try(
    manager.get(env.registry, handle.router_session)
    |> result.map_error(fn(error) { string.inspect(error) }),
  )
  use selected <- result.try(
    manager.session_domain(env.registry, handle.router_session)
    |> result.map_error(fn(error) { string.inspect(error) }),
  )
  use settings <- result.try(settings_of(view.registration, selected))
  use ground <- result.map(project_judge_session.ground_of(settings))
  project_judge_session.judge_for(
    ground,
    project_judge.Limits(
      concurrency: project_judge.default_concurrency,
      wall_ms: project_judge.default_wall_ms,
    ),
  )
}

/// The router's registration is reserved and the row written before the actor
/// starts, and the session is opened last: the session's builder looks up the
/// project's handle and its standing as it builds.
fn make_project(
  env: Env,
  id: String,
  workspace: String,
  name: String,
  profile: Option(String),
) -> Result(catalogue.Project, String) {
  let directory = env.state_root <> "/projects/" <> id

  // The details refuse a blank name, but only after the router is reserved, and
  // the router is named for the project. So a blank one stops here.
  use <- bool.guard(
    when: string.trim(name) == "",
    return: Error("a project's name may not be blank"),
  )
  use Nil <- result.try(
    bootstrap.ensure_private_directory(env.state_root <> "/projects")
    |> result.try(fn(_) { bootstrap.ensure_private_directory(directory) })
    |> result.map_error(fn(reason) {
      "the project directory was not made: " <> string.inspect(reason)
    }),
  )
  use registration <- result.try(reserve_router(
    env,
    id,
    workspace,
    name,
    profile,
  ))
  let row =
    catalogue.Project(
      id:,
      workspace:,
      router_session: registration.id,
      ledger_path: directory <> "/ledger.db",
      state: catalogue.ProjectActive,
      created_ms: env.now_ms(),
    )

  // The row and its name are one transaction, so a project is never seen
  // without the name it was made with.
  use _named <- result.map(
    in_catalogue(env, fn(store) {
      catalogue.atomic(store, fn() {
        use Nil <- result.try(catalogue.create_project(store, row))
        catalogue.set_project_details(
          store,
          row,
          catalogue.ProjectDetails(
            name:,
            description: "",
            instructions: "",
            routing_note: "",
            revision: 0,
          ),
        )
      })
    })
    |> result.map_error(catalogue_text),
  )
  row
}

/// Reserves the router session of a project that has no row yet.
///
/// The reservation and the row are two writes, so an attempt that stopped
/// between them left a reserved router behind. This attempt takes that one over
/// and moves it to the profile asked for now. Reserving again would be refused
/// as a conflicting request whenever the person chose differently this time.
fn reserve_router(
  env: Env,
  id: String,
  workspace: String,
  name: String,
  profile: Option(String),
) -> Result(catalogue.Registration, String) {
  let key = router_key(id)
  let held =
    in_catalogue(env, fn(store) { catalogue.by_request_key(store, key) })

  // The caller holds the project and found no row for it, so a held key can
  // only be what an unfinished attempt left.
  case held {
    Ok(left) ->
      manager.set_profile(env.registry, left.id, profile)
      |> result.replace(left)
      |> result.map_error(fn(error) { string.inspect(error) })
    Error(catalogue.Missing) ->
      manager.reserve(
        env.registry,
        manager.Creation(
          request_key: key,
          workspace:,
          name: "project " <> name,
          configuration: "",
          profile:,
          model: None,
          executor: "",
          pool: "",
          agency: agency_limits.empty,
          worktree: None,
        ),
        directory: env.sessions,
        generator: env.generator(),
        scope: domain.WorkspacePrivate,
        configuration: env.domain_configuration,
      )
      |> result.map_error(fn(error) { string.inspect(error) })
    Error(error) -> Error(catalogue_text(error))
  }
}

/// Starts a project's actor if it is not running and records its handle. The
/// caller holds the project (`project_book.holding`) and has read there that it
/// is active, because the look at the table and the start are two steps.
fn ensure_running(
  env: Env,
  project: catalogue.Project,
) -> Result(project_host.Handle, String) {
  // A project already in the table keeps its actor. Starting a second one
  // would put two writers on one ledger.
  //
  // A new actor starts under the book's supervisor, never linked to this
  // caller: the caller is a control request's handler or the boot that reopens
  // projects, and either may end abnormally while the project goes on.
  case project_book.get(env.book, project.id) {
    Ok(running) -> Ok(running)
    Error(Nil) -> {
      use Nil <- result.try(may_run(env, project.workspace))
      shared_directory(env, project.id)
      project_book.launch(env.book, config_of(env, project))
    }
  }
}

/// Makes the directory of a project's shared files before any session of it is
/// opened, because a session's policy hides only what is there when the policy is
/// built. A failure is logged and stops nothing: the project works without files,
/// and the first save says what is wrong.
fn shared_directory(env: Env, project: String) -> Nil {
  case project_store.prepare(env.state_root, project) {
    Ok(Nil) -> Nil
    Error(_) ->
      log.warn(env.logger, "project.files_not_made", [
        field.ident(key: "project", value: project),
      ])
  }
}

/// The projects' shared files (protocol-change/151), as the owner reaches them.
///
/// ## Examples
///
/// ```gleam
/// // project_start.shelf(registry, store)
/// ```
pub fn shelf(
  registry: manager.Manager(serve.Resident),
  store: project_store.Store,
) -> project_shelf.Shelf {
  project_shelf.Shelf(store:, project: fn(id) {
    let read =
      manager.with_catalogue(registry, fn(held) { catalogue.project(held, id) })

    // A catalogue that can't be read says nothing about whether the project exists.
    case read {
      Ok(Ok(Some(project))) -> Ok(project.state)
      Ok(Ok(None)) -> Error("not_found")
      Ok(Error(_)) | Error(_) -> Error("unavailable")
    }
  })
}

/// What a project's actor is started with.
fn config_of(env: Env, project: catalogue.Project) -> project_host.Config {
  project_host.Config(
    project: project.id,
    workspace: project.workspace,
    router_session: project.router_session,
    ledger_path: project.ledger_path,
    max_workers: env.max_workers,
    tick_ms: 2000,
    // A router reads the code and waits for its helpers inside one turn, and a
    // turn that ends on its own says so at once (`run_signal`). The deadline
    // is only for a run that never ends, so it is longer than a helper's ten
    // minutes.
    router_turn_ms: 900_000,
    policy: project_host.Policy(
      ..env.policy,
      sources: sources_of(env, project.workspace),
    ),
    unchecked: case
      project_handover.for_workspace(env.handovers, project.workspace)
    {
      Ok(handover) -> handover.unchecked
      Error(Nil) -> project_handover.HoldUnchecked
    },
    ports: fn() { ports_for(env, project) },
  )
}

// --- teams -------------------------------------------------------------------

/// The team a workspace is a member's checkout of, with the member's place in it, or
/// none for a workspace of any other kind. An error is a member's project whose record
/// can't be read or is gone. Nothing may be done with one of those but to stop it, since
/// the record might have said that its team is over.
fn team_of(
  env: Env,
  workspace: String,
) -> Result(Option(#(Team, Int)), String) {
  case project_team.standing(workspace) {
    None -> Ok(None)
    Some(#(id, place)) ->
      case project_teams.read(teams_directory(env), id) {
        Ok(Some(team)) -> Ok(Some(#(team, place)))
        Ok(None) -> Error("the record of its team is gone")
        Error(reason) -> Error("the record of its team: " <> reason)
      }
  }
}

fn teams_directory(env: Env) -> String {
  env.state_root <> "/relay-teams"
}

/// Whether a project of this workspace may have an actor. Every start of one comes
/// through here with the project held, and so does every end of a team's member, so a
/// team that is over has nobody started again.
fn may_run(env: Env, workspace: String) -> Result(Nil, String) {
  use found <- result.try(team_of(env, workspace))

  // Every other project is the owner's to start.
  case found {
    None -> Ok(Nil)
    Some(#(team, place)) -> project_team.may_run(team, place, env.now_ms())
  }
}

/// The name of the member whose project this is, for the program that checks messages.
/// Without a name the program answers for the proposer, so a record that can't be read is
/// no answer at all, and the relay brings the message again.
fn member_name(env: Env, workspace: String) -> Result(Option(String), String) {
  use found <- result.try(team_of(env, workspace))

  // Every other project has no name to give, and that is an answer.
  case found {
    None -> Ok(None)
    Some(#(team, place)) ->
      list.drop(team.members, place)
      |> list.first
      |> result.map(fn(member) { Some(member.name) })
      |> result.replace_error("the record of its team has no such member")
  }
}

/// The sources of a project. A member's are made from those of the project whose agent
/// asked for the team, and a member that can't be told whose it is has none.
fn sources_of(env: Env, workspace: String) -> project_sources.Sources {
  let sources = env.policy.sources

  // The three answers are three kinds of project.
  case team_of(env, workspace) {
    Ok(None) -> sources
    Error(_) -> project_sources.none
    Ok(Some(#(team, place))) ->
      project_sources.Sources(
        ..sources,
        relays: list.filter(sources.relays, fn(relay) {
          project_id(relay.workspace) == team.project
        }),
      )
      |> project_team.sources_for(team, place, workspace)
  }
}

/// Starts the process that keeps the daemon's teams. It comes before `reopen`, though a
/// project that starts reads its team's record itself and waits for nobody.
///
/// ## Examples
///
/// ```gleam
/// // project_start.teams(env)
/// ```
pub fn teams(env: Env) -> Result(Teams, String) {
  project_teams.start(project_teams.Ports(
    now_ms: env.now_ms,
    directory: teams_directory(env),
    make: fn(team, place, member) { make_member(env, team, place, member) },
    stop: fn(team, place, _member) { stop_member(env, team, place) },
    used: fn(project) { tokens_of(env, project) },
    logger: env.logger,
  ))
}

/// Makes a member's project: its checkout, the project itself on the profile that its
/// proposer's is on, and its job as the first message. Each of the three finds what an
/// earlier try left, so a daemon that died in the middle does the whole of it again.
fn make_member(
  env: Env,
  team: Team,
  place: Int,
  member: project_team.Member,
) -> Result(String, String) {
  use parent <- result.try(
    project_book.get(env.book, team.project)
    |> result.replace_error("the project that asked for the team does not run"),
  )
  use path <- result.try(project_host.cut_checkout(
    parent,
    project_team.checkout_name(team.id, place),
  ))
  use router <- result.try(
    manager.get(env.registry, parent.router_session)
    |> result.map_error(fn(error) { string.inspect(error) }),
  )
  use made <- result.try(
    create(env, path, member.name, router.registration.profile)
    |> result.map_error(fn(refusal) {
      case refusal {
        ProfileRefused(_) -> "its proposer's model profile can't be used"
        NotMade(words:) -> words
      }
    }),
  )
  use handle <- result.try(
    project_book.get(env.book, made.project)
    |> result.replace_error("its project does not run"),
  )

  // The owner signed the job, so it is the owner's word and not its proposer's.
  project_host.post(
    handle,
    project_team.job_id(team.id, place),
    project_team.first_words(team, place, member),
  )
  |> result.replace(made.project)
}

/// Stops a member's project for good, however far it came. The caller has written that it
/// is to be stopped, so whoever holds the project next is refused by `may_run`.
///
/// The actor ends first, then the row is marked, then every session it ever had is told to
/// stop. Each step is safe to do again, and an error at one of them has the whole of it
/// done again.
fn stop_member(env: Env, team: Team, place: Int) -> Result(Nil, String) {
  let path =
    project_repo.clone_path(
      project_repo.Layout(
        state_root: env.state_root,
        project: team.project,
        owner: "",
      ),
      project_team.checkout_name(team.id, place),
    )

  // Without a checkout there never was a project. It is made there and nowhere else.
  use <- bool.guard(when: !bootstrap.path_exists(path), return: Ok(Nil))
  use workspace <- result.try(bootstrap.canonical_directory(path))
  project_book.holding(env.book, project_id(workspace), fn() {
    use found <- result.try(project_of(env, workspace))

    // A checkout may be there without its project, when the daemon died between them.
    case found {
      None -> Ok(Nil)
      Some(project) -> put_down(env, project)
    }
  })
  |> result.flatten
}

/// Ends a project that the caller holds, whatever is being worked in it.
fn put_down(env: Env, project: catalogue.Project) -> Result(Nil, String) {
  // A project without an actor works on nothing.
  use Nil <- result.try(case project_book.get(env.book, project.id) {
    Error(Nil) -> Ok(Nil)
    Ok(handle) -> project_host.end(handle, by: "the end of its team")
  })

  project_book.drop(env.book, project.id)
  use Nil <- result.try(
    in_catalogue(env, fn(store) { catalogue.archive_project(store, project.id) })
    |> result.map_error(catalogue_text),
  )
  use sessions <- result.try(sessions_of(env, project))
  list.try_each(sessions, stop_one(env.registry, _))
}

/// Every session a project ever had: its router's and its workers', ended ones too.
fn sessions_of(
  env: Env,
  project: catalogue.Project,
) -> Result(List(String), String) {
  in_catalogue(env, fn(store) {
    catalogue.project_worker_sessions(store, project.id)
  })
  |> result.map(fn(workers) { [project.router_session, ..workers] })
  |> result.map_error(catalogue_text)
}

/// The tokens that all sessions of a project have used, from what each has saved. What a
/// provider read again from its cache counts too, as it does on the owner's bill.
///
/// A session whose file is not there yet has used none. One whose file can't be read is
/// left out, so the limit is held as well as it can be and one damaged file does not end
/// it for the others.
fn tokens_of(env: Env, project: String) -> Result(Int, String) {
  use found <- result.try(
    in_catalogue(env, fn(store) { catalogue.project(store, project) })
    |> result.map_error(catalogue_text)
    |> result.try(option.to_result(_, "there is no such project")),
  )
  use sessions <- result.map(sessions_of(env, found))
  list.filter_map(sessions, session_tokens(env.registry, _))
  |> int.sum
}

/// The tokens one saved session used, what came from a provider's cache included.
fn session_tokens(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(Int, Nil) {
  use used <- result.map(session_usage(registry, session))
  used.input + used.output + used.cache_read + used.cache_write
}

/// What one saved session's tokens count toward the allowance of work that nobody
/// asked for, where the cache weighs less.
fn session_charge(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(Int, Nil) {
  use used <- result.map(session_usage(registry, session))
  gate.charged(
    fresh: used.input + used.output + used.cache_write,
    cached: used.cache_read,
  )
}

/// What one saved session used. The read takes no lease, so it does not hold up a
/// session that is running.
fn session_usage(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(message.Usage, Nil) {
  use view <- result.try(
    manager.get(registry, session) |> result.replace_error(Nil),
  )
  use id <- result.try(
    ids.parse_session_id(session) |> result.replace_error(Nil),
  )

  sqlite.usage_at(path: view.registration.path, session: id)
  |> result.replace_error(Nil)
}

/// Takes a team that a relay brought, once the owner's own program says that the owner
/// signed it. The answer is the team as it stands, and it is the same for a repeat: a
/// team that is there is not checked again, and one that is over says so.
///
/// ## Examples
///
/// ```gleam
/// // project_start.take_team(env, teams, "p-1", caller, asking)
/// ```
fn take_team(
  env: Env,
  teams: Teams,
  project: String,
  caller: project_relay.Caller,
  asking: project_team.Asking,
) -> Result(Team, project_relay.Refusal) {
  use relay <- result.try(relay_of(env, project, caller, asking.source))
  let id = project_team.id_of(project, relay.name, asking.team)

  // The process has the last word on what is there. This look only spares the program.
  case project_teams.read(teams_directory(env), id) {
    Ok(Some(held)) -> Ok(held)
    Error(_) -> Error(project_relay.Unavailable)
    Ok(None) -> {
      use team <- result.try(
        project_team.asked(project, relay, asking, env.now_ms())
        |> result.map_error(project_relay.Refused),
      )
      use Nil <- result.try(signed(env, relay, team, asking.proof))
      project_teams.create(teams, team)
      |> result.replace_error(project_relay.Unavailable)
    }
  }
}

/// Asks the owner's program about a team. Without a program there is nobody to say yes.
fn signed(
  env: Env,
  relay: project_sources.Relay,
  team: Team,
  proof: String,
) -> Result(Nil, project_relay.Refusal) {
  use command <- result.try(option.to_result(
    relay.checker,
    project_relay.NotAllowed,
  ))
  let directory = env.state_root <> "/relay-checks"

  // Only a yes makes anything. Silence has the relay come again.
  case project_checker.ask_team(directory, command, team, proof) {
    Ok(project_checker.Yes) -> Ok(Nil)
    Ok(project_checker.No) ->
      Error(project_relay.Refused(
        "it is not shown that the owner signed this team",
      ))
    Error(reason) -> {
      log.warn(env.logger, "project.checker_failed", [
        field.text(key: "reason", value: reason),
      ])
      Error(project_relay.Unavailable)
    }
  }
}

/// Ends a team by its relay's or the owner's word. It is not checked, because an end that
/// nobody signed costs a team, and one that is refused costs what the team goes on to use.
///
/// ## Examples
///
/// ```gleam
/// // project_start.end_team(env, teams, "p-1", caller, "room", digest)
/// ```
fn end_team(
  env: Env,
  teams: Teams,
  project: String,
  caller: project_relay.Caller,
  source: String,
  team: String,
) -> Result(Team, project_relay.Refusal) {
  use Nil <- result.try(
    project_team.is_digest(team) |> result.map_error(project_relay.Refused),
  )

  // A stranger hears no more than that it may not.
  use Nil <- result.try(case caller {
    // The owner may end a team whose relay is out of the table by now.
    project_relay.AsOwner -> Ok(Nil)
    project_relay.AsMember(_) ->
      relay_of(env, project, caller, source) |> result.replace(Nil)
  })

  project_teams.end(teams, project:, source:, team:)
  |> result.replace_error(project_relay.Unavailable)
}

/// The relay of a project that the caller may use. The project need not run.
fn relay_of(
  env: Env,
  project: String,
  caller: project_relay.Caller,
  source: String,
) -> Result(project_sources.Relay, project_relay.Refusal) {
  list.filter(env.policy.sources.relays, fn(relay) {
    project_id(relay.workspace) == project
  })
  |> project_relay.authorized(caller, source)
}

/// The router prompt and model a project's actor runs, so a verdict can be
/// pinned to them. The actor asks for it each time it starts, a restart after
/// a crash included, because the pin is held in memory. A prompt revision is
/// the digest of the router's pack. The model is the one the router's
/// registration names, by profile and model key, because the model a `[roles]`
/// chain resolves to is chosen when the session opens and is not visible here.
/// A change to that chain alone does not move this pin, and the verdict's words
/// say what it is pinned to.
fn router_pin_of(env: Env, project: catalogue.Project) -> #(String, String) {
  let revision =
    crypto.hash(crypto.Sha256, bit_array.from_string(project_packs.router()))
    |> bit_array.base16_encode
    |> string.lowercase

  // A router the registry cannot name is pinned as unknown, which differs
  // from any named model, so a verdict never carries over to it.
  let router_model = case manager.get(env.registry, project.router_session) {
    Ok(found) ->
      "profile:"
      <> option.unwrap(found.registration.profile, "default")
      <> " model:"
      <> option.unwrap(found.registration.model, "default")
    Error(_) -> "unknown"
  }

  #("sha256:" <> revision, router_model)
}

/// Opens the project's router session, and never makes another.
///
/// A router that has run is opened by its id, which compares nothing, so a name
/// or a profile its owner has changed since cannot refuse it. Only a router
/// that was reserved and never opened needs its creation repeated.
fn open_router(env: Env, project: catalogue.Project) -> Result(Nil, String) {
  case manager.open(env.registry, project.router_session) {
    Ok(_status) -> Ok(Nil)
    Error(manager.NotInitialized) -> initialize_router(env, project)
    Error(error) -> Error(string.inspect(error))
  }
}

/// Opens a reserved router for the first time, by repeating the creation that
/// reserved it.
///
/// The registry refuses a repeat that differs from the first, and it compares
/// the name the session was created with, not the one it is displayed under. So
/// the registration is read by its key, which answers the creation name.
fn initialize_router(
  env: Env,
  project: catalogue.Project,
) -> Result(Nil, String) {
  let key = router_key(project.id)
  use reserved <- result.try(
    in_catalogue(env, fn(store) { catalogue.by_request_key(store, key) })
    |> result.map_error(catalogue_text),
  )

  manager.create_scoped(
    env.registry,
    manager.Creation(
      request_key: key,
      workspace: project.workspace,
      name: reserved.name,
      configuration: "",
      profile: reserved.profile,
      model: reserved.model,
      executor: "",
      pool: "",
      agency: agency_limits.empty,
      worktree: None,
    ),
    directory: env.sessions,
    generator: env.generator(),
    scope: domain.WorkspacePrivate,
    configuration: env.domain_configuration,
  )
  |> result.replace(Nil)
  |> result.map_error(fn(error) { string.inspect(error) })
}

/// The request key a project's router session is created under.
fn router_key(project: String) -> String {
  "project-router:" <> project
}

// --- ports -------------------------------------------------------------------

/// The daemon's side of one project: how its actor reads the clock, creates
/// and opens sessions, and reaches a session's peer endpoint. They are
/// closures over the registry, so the actor holds no reference to a session.
fn ports_for(env: Env, project: catalogue.Project) -> project_host.Ports {
  let tree_workspace =
    workspaces.Workspace(
      name: project.id,
      root: project.workspace,
      mode: workspaces.Worktree(workspaces.default_base),
    )

  let layout =
    project_repo.Layout(
      state_root: env.state_root,
      project: project.id,
      owner: project.workspace,
    )

  // The sandboxed Git is started once, here, in the actor's own process, and
  // the host repository is made and its remote pinned on the same occasion. A
  // project whose host repository cannot be made has no ports that work.
  let trees =
    env.worktrees_for(tree_workspace)
    |> result.try(fn(found) {
      project_repo.ensure_host(found, layout) |> result.replace(found)
    })
  project_host.Ports(
    now_ms: env.now_ms,
    start_session: fn(request) {
      use trees <- result.try(trees)
      start_worker(
        env,
        project,
        layout,
        trees,
        request,
        seed_for(env, request.cut),
      )
    },
    remember_mandate: fn(ticket, mandate) {
      project_book.remember(env.book, project.id, ticket, mandate)
    },
    remember_routine: fn(routine, program) {
      project_book.remember_routine(env.book, project.id, routine, program)
    },
    remember_lookups: fn(known) {
      // The table then holds what it was told before, until the actor's next start.
      case project_book.remember_lookups(env.book, project.id, known) {
        Ok(Nil) -> Nil
        Error(reason) ->
          log.warn(env.logger, "project.lookups_untold", [
            field.text(key: "reason", value: reason),
          ])
      }
    },
    run_routine: fn(request) { run_routine(env, project, layout, request) },
    rest_routine: fn(routine) { rest_routine(env, project.id, routine) },
    open_session: fn(session) { open_and_wait(env.registry, session) },
    stop_session: fn(session) { stop_one(env.registry, session) },
    used_by: fn(session) {
      session_charge(env.registry, session)
      |> result.replace_error("its session's file can't be read")
    },
    release_worktree: fn(request) {
      use trees <- result.try(trees)
      release_tree(layout, trees, request)
    },
    cut_checkout: fn(name) {
      use trees <- result.try(trees)
      project_repo.checkout_for(trees, layout, name)
    },
    endpoint_of: fn(session) {
      case manager.resolve(env.registry, session) {
        Ok(resident) -> Ok(resident.peer)
        Error(_) -> Error(peer_mail.NotOpen)
      }
    },
    observe_head: fn(request) {
      use trees <- result.try(trees)
      observe_from(env, layout, trees, request)
    },
    place_of: fn(session) { place_of(env.registry, session) },
    compare_heads: fn(heads) {
      use trees <- result.map(trees)
      project_repo.compare_heads(trees, layout, heads)
    },
    run_check: fn(request) {
      run_check_from(
        env.now_ms,
        layout,
        trees,
        seed_for(env, request.cut),
        request,
      )
    },
    build_template: fn(request) {
      case trees {
        Ok(found) ->
          project_template.build(
            found,
            layout,
            project_template.Request(
              ..request,
              copier: option.from_result(install.git_cow()),
            ),
          )
        Error(reason) ->
          project_template.Failed(project_template.Failure(
            project_template.Cutting,
            reason,
          ))
      }
    },
    publish: fn(request) { published(env, project, layout, request) },
    land: fn(ticket, commit) {
      use trees <- result.try(trees)
      project_repo.land(trees, layout, ticket, commit)
    },
    conversation: fn(session, before) {
      conversation_page(env.registry, session, before)
    },
    diff: fn(commit, path) {
      use trees <- result.try(trees)
      project_repo.change_of(trees, layout, commit, path)
    },
    names: fn(directory) {
      use trees <- result.try(trees)
      project_repo.names_in(trees, layout, directory)
    },
    gh_runner: fn() { project_poller.runner(project_publish.tools()) },
    check_sender: fn(command, delivery) {
      use to <- result.try(member_name(env, project.workspace))
      project_checker.ask(
        env.state_root <> "/relay-checks",
        command,
        delivery,
        to:,
      )
    },
    remote_url: fn() { option.from_result(project_repo.pinned_url(layout)) },
    jev: env.jev,
    router_pin: fn() { Some(router_pin_of(env, project)) },
    about: fn() {
      use details <- result.map(details_of(env.registry, project.id))
      project_host.About(
        name: details.name,
        description: details.description,
        routing_note: details.routing_note,
        instructions: details.instructions,
      )
    },
    set_instructions: fn(text) {
      set_instructions(env.registry, project.id, text)
    },
    logger: env.logger,
  )
}

/// Tells a session to stop. One that the registry has no record of is stopped already.
fn stop_one(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(Nil, String) {
  case manager.stop_session(registry, session) {
    Ok(_) | Error(manager.Catalogue(catalogue.Missing)) -> Ok(Nil)
    Error(error) -> Error(string.inspect(error))
  }
}

/// A page of a worker's conversation, from its session's file. The path is the
/// catalogue's. The read takes no lease, so it neither opens a saved session
/// nor holds up a running one, and it sees what the session last committed.
fn conversation_page(
  registry: manager.Manager(serve.Resident),
  session: String,
  before: Option(Int),
) -> Result(project_transcript.Page, String) {
  use found <- result.try(
    manager.get(registry, session)
    |> result.replace_error("the ticket's session is no longer saved"),
  )
  use id <- result.try(
    ids.parse_session_id(session)
    |> result.replace_error("the ticket's session has no usable id"),
  )

  sqlite.scan_strand_at(
    path: found.registration.path,
    session: id,
    strand: "main",
    before:,
    limit: project_transcript.window,
  )
  |> result.map(project_transcript.of_records)
  |> result.map_error(fn(error) {
    "the conversation cannot be read: " <> string.inspect(error)
  })
}

/// Where the project's trees get their files. A project with no `setup` has no
/// template and is cold, as it was before templates. One with it is warm: every
/// worker clone and check tree is a copy of the template, made with `git-cow`
/// when a binary is found and by a plain copy otherwise. Each copy logs which.
fn seed_for(env: Env, cut: project_host.Cut) -> project_repo.Seed {
  // The project's own commands decide, not the daemon's file, so the actor
  // names the cut on each request.
  case cut {
    project_host.FromClone -> project_repo.Cold
    project_host.FromTemplate ->
      project_repo.Warm(
        project_repo.Copier(
          program: option.from_result(install.git_cow()),
          report: fn(method, elapsed_ms) {
            report_copy(env.logger, method, elapsed_ms)
          },
        ),
      )
  }
}

/// Logs how a template was copied, so an operator can see whether `git-cow`
/// ran or the plain copy stood in for it, and why.
fn report_copy(
  logger: Logger,
  method: project_repo.Method,
  elapsed_ms: Int,
) -> Nil {
  case method {
    project_repo.CopyOnWrite(program:) ->
      log.info(logger, "project.template_copied", [
        field.ident(key: "method", value: "git-cow"),
        field.text(key: "program", value: program),
        field.count(key: "elapsed_ms", value: elapsed_ms),
      ])
    project_repo.PlainCopy(why:) ->
      log.info(logger, "project.template_copied", [
        field.ident(key: "method", value: "plain"),
        field.text(key: "why", value: why),
        field.count(key: "elapsed_ms", value: elapsed_ms),
      ])
  }
}

/// How long an open may take to settle before its caller stops waiting, in
/// milliseconds. A session that is slow to build is still opening afterwards,
/// and the caller's next attempt finds it.
const open_wait_ms = 5000

/// Opens a saved session and waits until the open settles. The registry's open
/// answers when it has accepted the request, and a build that fails afterwards,
/// such as one that finds the session file's writer lease still held, is told
/// only to whoever asks about that operation. Waiting here is what turns the
/// registry's account of the failure into the error of the open, so the
/// caller's retry has a reason to log, and a worker that never opens can be
/// failed with it. A session that is already resident settles at once.
///
/// ## Examples
///
/// ```gleam
/// // project_start.open_and_wait(registry, session)
/// ```
pub fn open_and_wait(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(Nil, String) {
  open_within(registry, session, open_wait_ms)
}

/// How long the first open of a session on another machine may take. The
/// executor makes the session's worktree and starts its helpers before it
/// answers. Only a task waits this long, never a project's actor.
const elsewhere_open_wait_ms = 180_000

/// Opens a session and waits until it is resident, for as long as is given.
fn open_within(
  registry: manager.Manager(serve.Resident),
  session: String,
  within_ms: Int,
) -> Result(Nil, String) {
  case manager.open(registry, session) {
    Error(error) -> Error(string.inspect(error))
    Ok(manager.Resident(_)) -> Ok(Nil)
    Ok(manager.Opening(operation)) ->
      settled(registry, session, operation, within_ms)
    Ok(other) -> Error("the session did not open: " <> string.inspect(other))
  }
}

/// Polls one opening operation until it is resident or its build has failed.
fn settled(
  registry: manager.Manager(serve.Resident),
  session: String,
  operation: String,
  within_ms: Int,
) -> Result(Nil, String) {
  let waited =
    poll.until(within: within_ms, every: 25, attempt: fn() {
      case manager.operation(registry, session, operation) {
        Ok(manager.View(status: manager.Resident(_), ..)) -> poll.Done(Nil)
        Ok(manager.View(status: manager.Opening(_), ..)) -> poll.Retry

        // The registry keeps the words a refused build ended with, and an
        // operation it no longer holds ended some other way.
        Error(manager.StartFailed(reason)) -> poll.Fail(reason)
        Error(error) -> poll.Fail(string.inspect(error))
        Ok(manager.View(status: other, ..)) ->
          poll.Fail("the session did not open: " <> string.inspect(other))
      }
    })

  // A wait that ran out is not a refusal, and says so, since the session may
  // be resident by the caller's next attempt.
  case waited {
    poll.Answered(Nil) -> Ok(Nil)
    poll.Failed(reason) -> Error(reason)
    poll.Expired -> Error("the session was still opening after the wait")
  }
}

// --- finishing work ----------------------------------------------------------

/// Takes the head of an assignment's clone into the project's host repository
/// and reads the paths its branch changed there (`project_repo.intake`). The
/// clone is the worker's, so every Git command reads it in the sandbox, and the
/// diff, the check and the push all come from the host repository afterwards.
/// A commit the host repository refuses is `NotTaken`, and the engine sends
/// the ticket to a person.
///
/// ## Examples
///
/// ```gleam
/// // project_start.observe(layout, trees, request)
/// ```
pub fn observe(
  layout: project_repo.Layout,
  trees: Worktrees,
  request: project_host.ObserveRequest,
) -> Result(project_host.Intake, String) {
  use taken <- result.map(project_repo.intake(
    trees,
    layout,
    request.ticket,
    tree_name(request.ticket, request.seq),
  ))

  // The repository module's answer becomes the actor's, one for one.
  case taken {
    project_repo.Accepted(commit:, changed:) ->
      project_host.Taken(project_host.Observed(commit:, changed:))
    project_repo.Withheld(commit:, reason:) ->
      project_host.Withheld(commit:, reason: case reason {
        project_repo.NoCommits -> model.NoCommits
        project_repo.UncommittedChanges -> model.UncommittedChanges
      })
    project_repo.Declined(commit:, why:) -> project_host.NotTaken(commit:, why:)
  }
}

/// Reads an assignment's head like `observe`, after bringing the commits here
/// when the worker ran on another machine.
///
/// A worker's session may have been saved since it reported, so it is opened
/// first. Uncommitted changes are on the other machine and the clone here never
/// has any, so they are added to what the intake found.
fn observe_from(
  env: Env,
  layout: project_repo.Layout,
  trees: Worktrees,
  request: project_host.ObserveRequest,
) -> Result(project_host.Intake, String) {
  case request.session {
    None -> observe(layout, trees, request)
    Some(session) ->
      case place_of(env.registry, session) {
        project_place.Here -> observe(layout, trees, request)
        project_place.OnExecutor(..) | project_place.InPool(..) -> {
          use Nil <- result.try(open_within(
            env.registry,
            session,
            elsewhere_open_wait_ms,
          ))
          use states <- result.try(states_of(env.registry, session))
          observe_brought(env.states, layout, trees, request, states)
        }
      }
  }
}

/// Brings a remote worker's commits into its clone here and reads them.
///
/// ## Examples
///
/// ```gleam
/// // project_start.observe_brought(node, layout, trees, request, states)
/// ```
@internal
pub fn observe_brought(
  node: StateNode,
  layout: project_repo.Layout,
  trees: Worktrees,
  request: project_host.ObserveRequest,
  states: SessionStates,
) -> Result(project_host.Intake, String) {
  let name = tree_name(request.ticket, request.seq)
  use brought <- result.try(project_remote.bring(
    node,
    trees,
    layout,
    name,
    states,
  ))

  // A refused crossing names the commit the clone started at, since no other is
  // here to name.
  case brought {
    project_remote.Whole -> observe(layout, trees, request)
    project_remote.Unsaved -> {
      use found <- result.map(observe(layout, trees, request))
      unsaved(found)
    }
    project_remote.Refused(reason:) -> {
      use start <- result.map(project_repo.start_of(trees, layout, name))
      project_host.NotTaken(commit: start, why: reason)
    }
  }
}

/// An intake of a tree that also holds uncommitted changes, which only makes a
/// commit the host would have accepted wait for a person.
fn unsaved(found: project_host.Intake) -> project_host.Intake {
  case found {
    project_host.Taken(project_host.Observed(commit:, ..)) ->
      project_host.Withheld(commit:, reason: model.UncommittedChanges)
    project_host.Withheld(..) | project_host.NotTaken(..) -> found
  }
}

/// Runs the project's check at a commit. The tree is cut fresh from the host
/// repository at the commit, named from the ticket and the commit so a repeat
/// replaces it, and removed afterwards whatever the check left in it. The
/// command runs through `client/goalcheck` over the checking Git's broker: a
/// process with its own helper and its own policy, reached by nothing the
/// worker holds. The wall is the project's, and the output is the tail
/// `goalcheck` keeps.
///
/// A check that could not be started is `DidNotFinish` with the reason, which
/// the host reads as no verdict on the work.
///
/// ## Examples
///
/// ```gleam
/// // project_start.run_check(clock, layout, trees, request)
/// ```
pub fn run_check(
  now_ms: fn() -> Int,
  layout: project_repo.Layout,
  trees: Result(Worktrees, String),
  request: project_host.CheckRequest,
) -> goalstate.CheckResult {
  run_check_from(now_ms, layout, trees, project_repo.Cold, request)
}

/// Runs the project's check like `run_check`, in a tree cut from the seed
/// given. A warm seed makes the tree a copy of the template moved to the
/// commit, so the offline check finds the dependencies `setup` fetched.
///
/// ## Examples
///
/// ```gleam
/// // project_start.run_check_from(clock, layout, trees, project_repo.Cold, request)
/// ```
pub fn run_check_from(
  now_ms: fn() -> Int,
  layout: project_repo.Layout,
  trees: Result(Worktrees, String),
  seed: project_repo.Seed,
  request: project_host.CheckRequest,
) -> goalstate.CheckResult {
  let unfinished = fn(reason) {
    goalstate.CheckResult(
      command: request.command,
      ending: goalstate.DidNotFinish(reason:),
      output: "",
      ran_at_ms: now_ms(),
    )
  }

  // The commit comes from Git's own answer, and is checked once more before it
  // becomes part of a command line.
  case trees, project_repo.commit_name(request.commit) {
    Error(reason), _ | _, Error(reason) -> unfinished(reason)
    Ok(trees), Ok(Nil) ->
      // Without a tree there is nothing to check; with one, the tree goes
      // whatever the check does.
      case
        project_repo.check_tree_from(
          trees,
          layout,
          request.ticket,
          request.commit,
          seed,
        )
      {
        Error(reason) -> unfinished("the check's tree was not made: " <> reason)
        Ok(path) -> {
          // A runner that cannot be built is a check that never started.
          let outcome = case
            worktrees.prepare_home(trees, path),
            worktrees.check_runner(trees, path)
          {
            Error(reason), _ | _, Error(reason) -> unfinished(reason)
            Ok(Nil), Ok(runner) ->
              { goalcheck.wiring(runner, timeout_ms: request.wall_ms) }.run(
                request.command,
              )
          }

          let _removed =
            project_repo.force_remove(
              trees,
              project_repo.checks_path(layout),
              path,
            )
          outcome
        }
      }
  }
}

/// Pushes a verified commit and opens its pull request, with the daemon's own
/// credentials, or through the server the owner named for this project. The push is
/// from the host repository to the URL pinned when the project was created. The
/// title and body arrive built, and the commit is checked once more before it
/// becomes part of a command line.
fn published(
  env: Env,
  project: catalogue.Project,
  layout: project_repo.Layout,
  request: project_host.PublishRequest,
) -> project_host.Published {
  // Nothing is run for a commit name that isn't one, or with no pinned remote.
  case
    project_repo.commit_name(request.commit),
    project_repo.pinned_url(layout)
  {
    Error(reason), _ -> project_host.Unavailable(reason)
    Ok(Nil), Error(Nil) ->
      project_host.Unavailable(
        "the owner's checkout had no usable origin remote when the project was created",
      )
    Ok(Nil), Ok(url) -> {
      let directory = project_repo.host_path(layout)

      // A project with a handover never falls back to this machine's credentials:
      // its owner chose the server because it checks what it is given.
      let outcome = case
        project_handover.for_workspace(env.handovers, project.workspace)
      {
        Error(Nil) ->
          project_publish.publish(
            project_publish.tools(),
            project_publish.Repository(directory:, url:),
            request.branch,
            request.commit,
            request.title,
            request.body,
          )
        Ok(handover) ->
          project_handover.publish(
            handover,
            handing(env, handover, _),
            project_publish.tools(),
            project_handover.Work(
              directory:,
              url:,
              project: project.id,
              ticket: request.ticket,
              commit: request.commit,
              title: request.title,
              body: request.body,
            ),
          )
      }

      // A failure that may pass is tried again. The other kind goes to a person.
      case outcome {
        Ok(url) -> project_host.Opened(url)
        Error(project_publish.Unavailable(why)) -> project_host.Unavailable(why)
        Error(project_publish.Failed(why)) -> project_host.PublishFailed(why)
      }
    }
  }
}

/// The one call of a handover, over the servers as the configuration has them now.
fn handing(
  env: Env,
  handover: project_handover.Handover,
  arguments: mcp_json.JsonValue,
) -> Result(mcp_protocol.CallToolResult, project_publish.Failure) {
  use #(servers, options) <- result.try(
    env.mcp_servers() |> result.map_error(project_publish.Failed),
  )

  project_handover.ask(handover, servers, options, arguments)
}

/// A worker session in a clone of the project's checkout. Cloning twice adopts
/// the clone, reserving twice finds the registration, binding twice is refused
/// as a conflict that is accepted when the standing already is this assignment,
/// and creating twice finds the session. A restart anywhere in the sequence
/// therefore ends with one session and one clone.
///
/// The worker is on the project's profile unless its ticket's agent names
/// another (`worker_roles`).
fn start_worker(
  env: Env,
  project: catalogue.Project,
  layout: project_repo.Layout,
  trees: Worktrees,
  request: project_host.StartRequest,
  seed: project_repo.Seed,
) -> Result(String, String) {
  use place <- result.try(worker_place(env, request))
  use clone <- result.try(worker_clone_from(
    trees,
    layout,
    request,
    seed_at(place, seed),
  ))
  use #(profile, model) <- result.try(worker_roles(env, project, request))
  let target = project_place.target(place, clone)

  // The reservation and the creation carry the same request, so the second
  // finds what the first made.
  let creation =
    manager.Creation(
      request_key: request.key,
      workspace: target.workspace,
      name: request.title,
      configuration: "",
      profile:,
      model:,
      executor: target.executor,
      pool: target.pool,
      agency: agency_limits.empty,
      worktree: None,
    )
  use registration <- result.try(
    manager.reserve(
      env.registry,
      creation,
      directory: env.sessions,
      generator: env.generator(),
      scope: domain_scope(place),
      configuration: env.domain_configuration,
    )
    |> result.map_error(fn(error) { string.inspect(error) }),
  )
  let worker =
    catalogue.ProjectWorker(
      session_id: registration.id,
      project: project.id,
      ticket: request.ticket,
      seq: request.seq,
    )
  use Nil <- result.try(bind(env, worker))
  use _opened <- result.try(
    manager.create_scoped(
      env.registry,
      creation,
      directory: env.sessions,
      generator: env.generator(),
      scope: domain_scope(place),
      configuration: env.domain_configuration,
    )
    |> result.map_error(fn(error) { string.inspect(error) }),
  )

  // A session on another machine is not handed over until its tree holds the
  // project's commit, because its first message may start its first turn.
  case place {
    project_place.Here -> Ok(registration.id)
    project_place.OnExecutor(..) | project_place.InPool(..) ->
      furnished(env, registration.id, clone)
  }
}

/// The memory domain a worker's session is registered under. One on this machine
/// shares the domain of the directory it works in. One elsewhere names a
/// workspace and has no path here, and two executors may use the same name, so the
/// domain store holds it for the session alone, as it does for any session placed
/// on an executor.
///
/// ## Examples
///
/// ```gleam
/// assert project_start.domain_scope(project_place.Here)
///   == domain.WorkspacePrivate
/// ```
@internal
pub fn domain_scope(place: Place) -> domain.Scope {
  case place {
    project_place.Here -> domain.WorkspacePrivate
    project_place.OnExecutor(..) | project_place.InPool(..) ->
      domain.SessionOnly
  }
}

/// Where this assignment's session runs: the place the request names, or the one
/// an earlier attempt already registered. The setting can change between an
/// interrupted start and its retry, and a retry that named the new place would
/// be refused as a conflicting request.
fn worker_place(
  env: Env,
  request: project_host.StartRequest,
) -> Result(Place, String) {
  let held =
    in_catalogue(env, fn(store) { catalogue.by_request_key(store, request.key) })

  // As for the roles, only an assignment with no registration yet chooses.
  case held {
    Ok(registration) -> Ok(place_in(registration))
    Error(catalogue.Missing) -> Ok(request.place)
    Error(error) -> Error(catalogue_text(error))
  }
}

/// The place a registration was made for.
fn place_in(registration: catalogue.Registration) -> Place {
  project_place.of_registration(
    registration.workspace,
    registration.executor,
    registration.pool,
  )
}

/// Where a session runs. A session the registry cannot find is read as one of
/// this machine's, whose clone is here to be read either way.
fn place_of(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Place {
  manager.get(registry, session)
  |> result.map(fn(view) { place_in(view.registration) })
  |> result.unwrap(project_place.Here)
}

/// What the clone kept here is cut from. The clone of a worker elsewhere is never
/// worked in, so a copy of the template would be thrown away.
fn seed_at(place: Place, seed: project_repo.Seed) -> project_repo.Seed {
  case place {
    project_place.Here -> seed
    project_place.OnExecutor(..) | project_place.InPool(..) -> project_repo.Cold
  }
}

/// Opens a worker's session on its executor and puts the clone's commit in its
/// tree. A session that could not be furnished is stopped, which closes its scope
/// and gives the executor its slot back until the next attempt opens it again.
fn furnished(
  env: Env,
  session: String,
  clone: String,
) -> Result(String, String) {
  let outcome = {
    use Nil <- result.try(open_within(
      env.registry,
      session,
      elsewhere_open_wait_ms,
    ))
    use states <- result.try(states_of(env.registry, session))
    project_remote.put(env.states, clone, states)
  }

  // Only a session whose tree is ready is given to the project.
  case outcome {
    Ok(Nil) -> Ok(session)
    Error(reason) -> {
      let _stopped = manager.stop_session(env.registry, session)
      Error(reason)
    }
  }
}

/// What a resident session can do with its workspace on an executor. The record
/// belongs to this open of the session and is read again for each use.
fn states_of(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(SessionStates, String) {
  use resident <- result.try(
    manager.resolve(registry, session)
    |> result.map_error(fn(error) { string.inspect(error) }),
  )
  option.to_result(
    resident.spawns.states,
    "the worker's session has no workspace on an executor",
  )
}

/// The profile and the model a worker's session is created with.
///
/// A registration this assignment already has is repeated as it stands. The
/// router's profile can change between an interrupted start and its retry, and
/// a retry that named the new one would be refused as a conflicting request.
///
/// Otherwise the ticket's agent decides what it names, and the project's
/// profile fills in the rest. An agent that names only a model pins the
/// worker's `main` role to it and leaves the other roles to the project.
fn worker_roles(
  env: Env,
  project: catalogue.Project,
  request: project_host.StartRequest,
) -> Result(#(Option(String), Option(String)), String) {
  let held =
    in_catalogue(env, fn(store) { catalogue.by_request_key(store, request.key) })

  // Only an assignment with no registration yet chooses. A catalogue that
  // cannot be read is no choice at all, and the start fails with its words.
  case held {
    Ok(registration) -> Ok(#(registration.profile, registration.model))
    Error(catalogue.Missing) -> {
      use router <- result.map(router_registration(env, project))
      let named = option.then(request.agent, fn(agent) { agent.profile })
      let model = option.then(request.agent, fn(agent) { agent.model })
      #(option.or(named, router.profile), model)
    }
    Error(error) -> Error(catalogue_text(error))
  }
}

/// Makes the clone an assignment's worker works in, or adopts the one an
/// earlier start made. A ticket with a recorded head begins where its earlier
/// assignment left off, and one without begins at the owner's checkout. The
/// recorded head is a commit the host repository took in before the ticket
/// recorded it, which is why `project_repo.clone` reads it from there. A
/// ticket resumed after a merge or a close, and a retry after a crash or a
/// failed start, are both such tickets.
///
/// ## Examples
///
/// ```gleam
/// // project_start.worker_clone(trees, layout, request)
/// ```
pub fn worker_clone(
  trees: Worktrees,
  layout: project_repo.Layout,
  request: project_host.StartRequest,
) -> Result(String, String) {
  worker_clone_from(trees, layout, request, project_repo.Cold)
}

/// Makes the clone like `worker_clone`, from the seed given.
///
/// ## Examples
///
/// ```gleam
/// // project_start.worker_clone_from(trees, layout, request, project_repo.Cold)
/// ```
pub fn worker_clone_from(
  trees: Worktrees,
  layout: project_repo.Layout,
  request: project_host.StartRequest,
  seed: project_repo.Seed,
) -> Result(String, String) {
  // A recorded head is a commit the host repository holds. No head means the
  // ticket has produced nothing, and the owner's checkout is the right start.
  let start = case request.head {
    Some(commit) -> project_repo.FromCommit(commit)
    None -> project_repo.FromOwner
  }

  project_repo.clone_from(
    trees,
    layout,
    tree_name(request.ticket, request.seq),
    start,
    seed,
  )
}

/// Closes an assignment's clone under the rule for a project worker: it goes
/// unless it holds changes, or any ref naming an object the host repository
/// lacks (`project_repo.release`). A kept clone is reported with its path, so
/// the board can send a person to it. The person should fetch from the ticket's
/// refs in the host repository and treat the clone itself as untrusted.
fn release_tree(
  layout: project_repo.Layout,
  trees: Worktrees,
  request: project_host.ReleaseRequest,
) -> Result(project_host.Released, String) {
  let name = tree_name(request.ticket, request.seq)

  // A kept clone is reported with the path a person would look in.
  case project_repo.release(trees, layout, name) {
    worktrees.Removed -> Ok(project_host.Removed)
    worktrees.Kept(reason:) ->
      Ok(project_host.Kept(path: project_repo.clone_path(layout, name), reason:))
  }
}

/// Opens a routine's session and starts one run in it. The first run makes the
/// directory and the session, in the order a worker's are made and safe to repeat
/// for the same reasons; a later run finds both.
///
/// The facts of the run are written before the session is told to start, so a
/// program never reads those of the run before.
fn run_routine(
  env: Env,
  project: catalogue.Project,
  layout: project_repo.Layout,
  request: project_host.RoutineRun,
) -> Result(String, String) {
  case request.place {
    project_place.Here -> run_routine_here(env, project, layout, request)
    project_place.OnExecutor(..) | project_place.InPool(..) ->
      run_routine_elsewhere(env, project, layout, request)
  }
}

/// Runs a routine in its directory on this machine.
fn run_routine_here(
  env: Env,
  project: catalogue.Project,
  layout: project_repo.Layout,
  request: project_host.RoutineRun,
) -> Result(String, String) {
  let directory = project_repo.routine_path(layout, request.routine)
  use Nil <- result.try(bootstrap.ensure_private_directory(directory))
  use Nil <- result.try(write_run(directory, project.workspace, request))
  let key = routine_key(project.id, request.routine)
  let target = project_place.target(project_place.Here, directory)
  use session <- result.try(routine_session(
    env,
    project,
    request,
    key,
    target,
    project_place.Here,
  ))
  use Nil <- result.try(open_and_wait(env.registry, session))
  start_run(env, session, request, None)
}

/// Runs a routine in a tree of its own on another machine, for a daemon that runs
/// no project work itself (protocol-change/172).
///
/// The tree is the routine's directory and the project's folder at once. It stays
/// from one run to the next, and before each run it is brought to the commit that
/// the owner's checkout is at. This machine can't write there, so the run's facts
/// travel in its message (`routine_script.opening`).
fn run_routine_elsewhere(
  env: Env,
  project: catalogue.Project,
  layout: project_repo.Layout,
  request: project_host.RoutineRun,
) -> Result(String, String) {
  let key = routine_key(project.id, request.routine) <> elsewhere_suffix
  let held =
    in_catalogue(env, fn(store) { catalogue.by_request_key(store, key) })

  // What the routine saved is where it first ran, so a later change of
  // `workers_on` does not move it.
  use place <- result.try(case held {
    Ok(registration) -> Ok(place_in(registration))
    Error(catalogue.Missing) -> Ok(request.place)
    Error(error) -> Error(catalogue_text(error))
  })

  let target = project_place.target(place, "")
  use session <- result.try(routine_session(
    env,
    project,
    request,
    key,
    target,
    place,
  ))

  // A tree that could not be brought up to date runs nothing, and its session is
  // stopped, which gives the executor its slot back.
  let outcome = {
    use Nil <- result.try(open_within(
      env.registry,
      session,
      elsewhere_open_wait_ms,
    ))
    use states <- result.try(states_of(env.registry, session))
    use Nil <- result.try(renewed(env, project, layout, request, states))
    start_run(env, session, request, Some(run_facts(".", request)))
  }

  // Only a run that began keeps its session open.
  case outcome {
    Ok(started) -> Ok(started)
    Error(reason) -> {
      let _stopped = manager.stop_session(env.registry, session)
      Error(reason)
    }
  }
}

/// Brings a routine's tree to the project's commit, and remembers which that was.
/// The note lies beside the directory a routine here would have, where no program
/// writes. Losing it costs one more crossing of the whole history.
fn renewed(
  env: Env,
  project: catalogue.Project,
  layout: project_repo.Layout,
  request: project_host.RoutineRun,
  states: SessionStates,
) -> Result(Nil, String) {
  let directory = project_repo.routine_path(layout, request.routine)
  let note = directory <> ".sent"
  use Nil <- result.try(
    bootstrap.ensure_private_directory(filepath.directory_name(directory)),
  )

  // Only something that reads as a commit reaches a Git command line.
  let sent =
    simplifile.read(note)
    |> result.replace_error(Nil)
    |> result.try(fn(commit) {
      project_repo.commit_name(commit)
      |> result.replace(commit)
      |> result.replace_error(Nil)
    })
    |> option.from_result
  use tip <- result.map(project_remote.renew(
    env.states,
    project.workspace,
    sent,
    states,
  ))
  let _written = simplifile.write(to: note, contents: tip)
  Nil
}

/// Makes a routine's session, or finds the one an earlier run made, and answers
/// its id. The open has only begun by then.
fn routine_session(
  env: Env,
  project: catalogue.Project,
  request: project_host.RoutineRun,
  key: String,
  target: project_place.Target,
  place: Place,
) -> Result(String, String) {
  // The reservation and the creation carry the same request, so the second
  // finds what the first made.
  let creation =
    manager.Creation(
      request_key: key,
      workspace: target.workspace,
      name: request.name,
      configuration: "",
      profile: None,
      model: None,
      executor: target.executor,
      pool: target.pool,
      agency: agency_limits.empty,
      worktree: None,
    )
  use registration <- result.try(
    manager.reserve(
      env.registry,
      creation,
      directory: env.sessions,
      generator: env.generator(),
      scope: domain_scope(place),
      configuration: env.domain_configuration,
    )
    |> result.map_error(fn(error) { string.inspect(error) }),
  )

  // A routine has at most two sessions, one here and one elsewhere, and the
  // catalogue wants a number of its own for each.
  use Nil <- result.try(bind(
    env,
    catalogue.ProjectWorker(
      session_id: registration.id,
      project: project.id,
      ticket: project_standing.routine_binding(request.routine),
      seq: case place {
        project_place.Here -> 0
        project_place.OnExecutor(..) | project_place.InPool(..) -> 1
      },
    ),
  ))

  // The creation only starts the open. Whoever sends the run's message waits for
  // it to be done.
  manager.create_scoped(
    env.registry,
    creation,
    directory: env.sessions,
    generator: env.generator(),
    scope: domain_scope(place),
    configuration: env.domain_configuration,
  )
  |> result.map_error(fn(error) { string.inspect(error) })
  |> result.replace(registration.id)
}

/// Sends the message that starts a run. Its trigger names the run, and its text
/// carries the facts that a session elsewhere saves for itself.
fn start_run(
  env: Env,
  session: String,
  request: project_host.RoutineRun,
  facts: Option(String),
) -> Result(String, String) {
  use resident <- result.try(
    manager.resolve(env.registry, session)
    |> result.replace_error("the routine's session closed again"),
  )
  let trigger = routine_script.trigger_of(request.routine, request.run)

  // The receipt is the trigger's, so a repeat of one start is one message.
  resident.peer.call(peer_mail.Trigger(
    from: peer_mail.TriggerSource(
      source: routine_script.source,
      trigger:,
      actor: request.routine,
    ),
    target: "main",
    message_id: trigger,
    text: routine_script.opening(request.run, facts),
    wake: peer_mail.MayWake,
  ))
  |> result.replace(session)
  |> result.map_error(fn(error) {
    "the routine's session took no message: " <> string.inspect(error)
  })
}

/// Writes `run.json`, which tells a program where the project is and when it last
/// ran. The program can write to this directory and may have left a link there by
/// that name, and a write through a link would reach the file behind it. So the
/// text is written beside the directory, where no program writes, and moved in:
/// a move replaces a link and does not follow it.
fn write_run(
  directory: String,
  project: String,
  request: project_host.RoutineRun,
) -> Result(Nil, String) {
  let staged = directory <> ".run"
  let text = run_facts(project, request)
  {
    use Nil <- result.try(simplifile.write(to: staged, contents: text))
    simplifile.rename(at: staged, to: directory <> "/run.json")
  }
  |> result.map_error(fn(error) {
    "the routine's run.json can't be written: "
    <> simplifile.describe_error(error)
  })
}

/// The text of a run's `run.json`. `project` is the project's folder as the program
/// reaches it.
fn run_facts(project: String, request: project_host.RoutineRun) -> String {
  json.to_string(
    json.Object([
      #("project", json.String(project)),
      #("run", json.Int(request.run)),
      #("now_ms", json.Int(request.now_ms)),
      #(
        "last_ms",
        option.map(request.last_ms, json.Int) |> option.unwrap(json.Null),
      ),
    ]),
  )
}

/// Stops the sessions of a routine, which are one here, one elsewhere, or both if
/// the owner's file changed in between. They are found by their request keys,
/// because after a restart nobody has told the project's actor their ids.
fn rest_routine(env: Env, project: String, routine: String) -> Nil {
  let key = routine_key(project, routine)
  use key <- list.each([key, key <> elsewhere_suffix])
  let held =
    in_catalogue(env, fn(store) { catalogue.by_request_key(store, key) })

  // A routine that never ran has none, and one at rest already is left alone.
  case held {
    Ok(registration) -> {
      let _stopped = manager.stop_session(env.registry, registration.id)
      Nil
    }
    Error(_) -> Nil
  }
}

/// The request key a routine's session is created under.
fn routine_key(project: String, routine: String) -> String {
  "project-routine:" <> project <> ":" <> routine
}

/// What the key of a routine's session on another machine ends with.
const elsewhere_suffix = ":elsewhere"

/// Binding is refused as a conflict when the session already has a standing, so
/// a repeat after a restart reads the standing and accepts it when it is this
/// very assignment.
fn bind(env: Env, worker: catalogue.ProjectWorker) -> Result(Nil, String) {
  let bound =
    in_catalogue(env, fn(store) { catalogue.bind_worker(store, worker) })

  // The first bind of a session succeeds. A refusal may be a repeat after a
  // restart, which the standing on record settles.
  case bound {
    Ok(Nil) -> Ok(Nil)
    Error(first) -> {
      let standing =
        in_catalogue(env, fn(store) {
          catalogue.project_standing(store, worker.session_id)
        })

      // Only a standing that is exactly this assignment excuses the refusal.
      // Any other standing, or an unreadable one, reports the original error.
      case standing {
        Ok(catalogue.WorkerOf(project:, ticket:, seq:))
          if project == worker.project
          && ticket == worker.ticket
          && seq == worker.seq
        -> Ok(Nil)
        Ok(_) | Error(_) -> Error(catalogue_text(first))
      }
    }
  }
}

/// The directory name of an assignment's tree: the ticket, a hyphen and the
/// assignment number. The ticket id is already a safe component.
///
/// ## Examples
///
/// ```gleam
/// assert project_start.tree_name("t-c1", 2) == "t-c1-2"
/// ```
pub fn tree_name(ticket: String, seq: Int) -> String {
  ticket <> "-" <> int.to_string(seq)
}

// --- boot --------------------------------------------------------------------

/// Starts every active project's actor, then opens its router and the
/// sessions of its live assignments, oldest first, until the registry's
/// capacity is spent. Only rows the owner wrote open sessions here: a model's
/// message still cannot.
///
/// The registry's end bell is installed first, so a worker session that ends
/// while the projects come back is reported to its project. The bell only casts
/// to the project table, because it rings inside the registry's own turn, and
/// the registry rings nothing while the daemon shuts down.
///
/// ## Examples
///
/// ```gleam
/// // project_start.reopen(env)
/// ```
pub fn reopen(env: Env) -> Nil {
  manager.on_session_ended(env.registry, fn(session, why) {
    project_book.session_ended(env.book, session, why)
  })

  // A catalogue that cannot be read leaves every project as it was and says so.
  // Otherwise each active project comes back, oldest first.
  case in_catalogue(env, catalogue.projects) {
    Error(error) ->
      log.warn(env.logger, "project.reopen_failed", [
        field.text(key: "reason", value: catalogue_text(error)),
      ])
    Ok(all) -> {
      // Every project's files are hidden before the first session of any opens,
      // archived ones included: a state directory from before protocol-change/151
      // has none of these directories, and a policy hides only what is there.
      list.each(all, fn(each) { shared_directory(env, each.id) })
      all
      |> list.filter(fn(each) { each.state == catalogue.ProjectActive })
      |> list.sort(fn(a, b) { int.compare(a.created_ms, b.created_ms) })
      |> list.each(reopen_one(env, _))
    }
  }
}

/// Brings one project back. The router and each live worker are opened on a
/// best-effort basis: a session that cannot open stays closed, and the board
/// still shows its ticket.
fn reopen_one(env: Env, project: catalogue.Project) -> Nil {
  // The state is read again under the hold, since a request may have archived
  // the project after the list was read.
  let started =
    project_book.holding(env.book, project.id, fn() {
      use found <- result.try(project_of(env, project.workspace))

      // Only an active project runs.
      case found {
        Some(catalogue.Project(state: catalogue.ProjectActive, ..) as active) -> {
          use handle <- result.map(ensure_running(env, active))
          let _router = open_router(env, active)
          Some(handle)
        }
        Some(_) | None -> Ok(None)
      }
    })
    |> result.flatten

  // A project whose actor will not start is logged and skipped, so one
  // damaged ledger does not stop the others from reopening.
  case started {
    Ok(None) -> Nil
    Error(reason) ->
      log.warn(env.logger, "project.start_failed", [
        field.ident(key: "project", value: project.id),
        field.text(key: "reason", value: reason),
      ])
    Ok(Some(handle)) -> {
      let live = result.unwrap(project_host.live_sessions(handle), [])
      list.each(live, fn(session) { reopen_worker(env, handle, session) })
    }
  }
}

/// Opens one live worker's session at boot. A session that cannot be opened
/// stays closed, and the board still shows its ticket, except when the registry
/// has no registration for it at all. A worker the ledger calls live whose
/// session was deleted while the daemon was down will never run again, and no
/// bell rings for a session that was not resident, so the project is told here,
/// with the same call the registry's end bell makes. Any other refusal may pass,
/// such as a busy registry or an archived session, and is left to the board.
fn reopen_worker(
  env: Env,
  handle: project_host.Handle,
  session: String,
) -> Nil {
  case manager.open(env.registry, session) {
    Error(manager.Catalogue(catalogue.Missing)) ->
      project_host.session_gone(handle, session, "the session no longer exists")
    Ok(_) | Error(_) -> Nil
  }
}

// --- helpers -----------------------------------------------------------------

/// Runs a catalogue operation in the registry's own turn, because the
/// catalogue's connection belongs to the registry. A registry that does not
/// answer is an error of the operation.
fn in_catalogue(
  env: Env,
  run: fn(catalogue.Catalogue) -> Result(a, catalogue.Error),
) -> Result(a, catalogue.Error) {
  case manager.with_catalogue(env.registry, run) {
    Ok(answer) -> answer
    Error(_) ->
      Error(catalogue.Invalid("the session registry is not answering"))
  }
}

fn catalogue_text(error: catalogue.Error) -> String {
  string.inspect(error)
}

/// The standing of a session as `project_standing` reads it, with the
/// project's handle, for the session builder. An ordinary session answers
/// `Ok(None)`. A router or a worker whose project is not running is an error,
/// because building it without its tools would give it a registry it must not
/// have.
///
/// ## Examples
///
/// ```gleam
/// // project_start.seat(registry, book, session_id, policy, [], project_settings.LocalWorkAllowed)
/// ```
pub fn seat(
  registry: manager.Manager(serve.Resident),
  book: Book,
  session: String,
  owner: policy.SandboxPolicy,
  lookups: List(project_lookup.Lookup),
  local_work: project_settings.LocalWork,
) -> Result(Option(project_standing.Seat), String) {
  use standing <- result.try(standing_of(registry, session))

  // A session with no project gets no seat, and neither does a member: it
  // carries no project tool, so its project need not be running. A router or a
  // worker needs that project's handle to carry its tools.
  let seated = case standing {
    project_standing.Ordinary | project_standing.Member(..) -> None
    project_standing.Router(..)
    | project_standing.Worker(..)
    | project_standing.Routine(..) -> project_standing.project_of(standing)
  }

  // Without a project to look up there is nothing to seat.
  case seated {
    None -> Ok(None)
    Some(project) -> {
      use Nil <- result.try(sound_workspace(
        registry,
        standing,
        session,
        local_work,
      ))

      // The session may outlive the actor, so the seat holds a lookup and not
      // the handle; only the workspace, which never changes, is read now.
      let find = fn() { project_book.get(book, project) }

      // A project that is not running has no tools to carry, so no seat.
      case find() {
        Ok(handle) -> {
          use script <- result.try(script_of(book, standing, find))
          use desk <- result.try(desk_of(
            book,
            standing,
            find,
            project_lookup.for_workspace(lookups, handle.workspace),
          ))
          use jail <- result.map(jail_of(book, standing, owner))
          Some(project_standing.Seat(
            standing:,
            seam: projectseam.seam(find, handle.router_session, session),
            feed: scan_feed(standing, find, session),
            run_ended: run_signal(standing, find, session),
            workspace: handle.workspace,
            jail:,
            script:,
            lookups: desk,
          ))
        }
        Error(Nil) -> Error("project " <> project <> " is not running")
      }
    }
  }
}

/// Reads a session's standing in the registry's own turn. An unanswering
/// registry is a failure of the read, not an ordinary session.
fn standing_of(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(project_standing.Standing, String) {
  case
    manager.with_catalogue(registry, fn(store) {
      catalogue.project_standing(store, session)
    })
  {
    Ok(answer) ->
      answer
      |> result.map(project_standing.from_catalogue)
      |> result.map_error(catalogue_text)
    Error(_) -> Error("the session registry is not answering")
  }
}

/// A session's tools over its project's shared files, or `None` for a session
/// with no project when it is built.
///
/// ## Examples
///
/// ```gleam
/// // project_start.desk(registry, store, session_id) == Ok(None)
/// ```
pub fn desk(
  registry: manager.Manager(serve.Resident),
  store: project_store.Store,
  session: String,
) -> Result(Option(project_files.Files), String) {
  use standing <- result.map(standing_of(registry, session))

  // A routine's tools are those its owner approved, and these are not among
  // them: its program reads the project's folder and writes to its own.
  let member = case standing {
    project_standing.Routine(..) -> None
    project_standing.Ordinary
    | project_standing.Router(..)
    | project_standing.Worker(..)
    | project_standing.Member(..) -> project_standing.project_of(standing)
  }

  use _project <- option.map(member)
  project_desk.seam(
    shelf(registry, store),
    fn() { standing_of(registry, session) },
    session,
  )
}

/// The instructions of the project a session belongs to, as a block of its
/// prompt, with the names of the shared files the owner pinned
/// (protocol-change/151), or `None` for a session with no project or a project
/// that says neither (protocol-change/138). They come from the catalogue and not from the
/// project's actor, because a worker's builder runs while that actor waits for
/// it. A read that fails refuses the build: a session that started without them
/// would keep a prompt that leaves them out for good.
///
/// ## Examples
///
/// ```gleam
/// // project_start.instructions(registry, store, session_id) == Ok(None)
/// ```
pub fn instructions(
  registry: manager.Manager(serve.Resident),
  store: project_store.Store,
  session: String,
) -> Result(Option(system_prompt.GuidanceFile), String) {
  use standing <- result.try(standing_of(registry, session))

  // Every standing but an ordinary one names the project whose words apply.
  case project_standing.project_of(standing) {
    None -> Ok(None)
    Some(id) -> {
      use details <- result.map(details_of(registry, id))

      // The pins are a help and not the owner's words, so a read of them that
      // fails leaves them out and refuses no session.
      let pins =
        project_store.pinned(store, id, most_pins)
        |> result.unwrap([])
        |> pinned_words
      let words =
        [string.trim(details.instructions), pins]
        |> list.filter(fn(each) { each != "" })
        |> string.join("\n\n")

      // Text of blanks alone says nothing and renders no block.
      case words {
        "" -> None
        text ->
          Some(system_prompt.GuidanceFile(
            path: "project:" <> id,
            origin: system_prompt.ProjectInstructions,
            text:,
          ))
      }
    }
  }
}

/// The most pinned files a prompt names. A prompt is paid for on every request,
/// and the rest are in the list.
const most_pins = 20

/// The pinned files as a prompt names them. Only the names go in: what a file says
/// is read when it is needed, and is then current.
fn pinned_words(names: List(String)) -> String {
  case names {
    [] -> ""
    _ ->
      "The owner pinned these shared files of the project. Read the ones that "
      <> "bear on your work with `project_file_read` before you start:\n"
      <> string.join(list.map(names, fn(name) { "- `" <> name <> "`" }), "\n")
  }
}

/// What the owner says about a project, read from the catalogue.
fn details_of(
  registry: manager.Manager(serve.Resident),
  project: String,
) -> Result(catalogue.ProjectDetails, String) {
  let read =
    manager.with_catalogue(registry, fn(store) {
      use found <- result.try(catalogue.project(store, project))
      use held <- result.try(option.to_result(found, catalogue.Missing))
      catalogue.project_details(store, held)
    })

  // The registry not answering and the catalogue refusing are both words.
  case read {
    Error(_) -> Error("the session registry is not answering")
    Ok(Error(error)) -> Error(catalogue_text(error))
    Ok(Ok(details)) -> Ok(details)
  }
}

/// Replaces a project's instructions, keeping the rest of what the owner said
/// about it. The write is refused when the details moved since they were read.
fn set_instructions(
  registry: manager.Manager(serve.Resident),
  project: String,
  text: String,
) -> Result(Nil, String) {
  let written =
    manager.with_catalogue(registry, fn(store) {
      use found <- result.try(catalogue.project(store, project))
      use held <- result.try(option.to_result(found, catalogue.Missing))
      use details <- result.try(catalogue.project_details(store, held))
      catalogue.set_project_details(
        store,
        held,
        catalogue.ProjectDetails(..details, instructions: text),
      )
    })

  // The registry not answering and the catalogue refusing are both words.
  case written {
    Error(_) -> Error("the session registry is not answering")
    Ok(Error(error)) -> Error(catalogue_text(error))
    Ok(Ok(_)) -> Ok(Nil)
  }
}

/// What the control commands may do with a project beyond its board, over this
/// environment's registry and table.
///
/// ## Examples
///
/// ```gleam
/// // project_start.places(env)
/// ```
pub fn places(env: Env) -> project_places.Places {
  project_places.over(project_places.Reach(
    book: env.book,
    in_catalogue: fn(run) {
      manager.with_catalogue(env.registry, run)
      |> result.replace_error("unavailable")
    },
    start: fn(project) {
      use _handle <- result.map(ensure_running(env, project))

      // The project runs without its router, which the next offer opens, so a
      // router that will not open now is no failed start. A boot says the same.
      // One that an archive just stopped may still be closing.
      case open_router(env, project) {
        Ok(Nil) -> Nil
        Error(reason) ->
          log.warn(env.logger, "project.router_not_opened", [
            field.ident(key: "project", value: project.id),
            field.text(key: "reason", value: reason),
          ])
      }
    },
    working: fn(project) {
      // The replay reads the ledger alone. An environment that gives no
      // worktrees keeps the ports from starting Git for it.
      let resting = Env(..env, worktrees_for: fn(_) { Error("not running") })
      project_host.working_at_rest(config_of(resting, project))
    },
    stop_router: fn(project) { stop_one(env.registry, project.router_session) },
    now_ms: env.now_ms,
    may_run: fn(project) { may_run(env, project.workspace) },
    decision_service: decision_service(env.policy.router, env.jev),
  ))
}

/// Where a message is sent for a decision before the router sees it, as a
/// project's record names it. It is the daemon's configuration and says nothing
/// about whether there is a key or the service answers.
///
/// ## Examples
///
/// ```gleam
/// assert project_start.decision_service(project_settings.ModelRouter, client)
///   == None
/// ```
@internal
pub fn decision_service(
  router: project_settings.Router,
  asked: transport.Client,
) -> Option(String) {
  case router {
    project_settings.ModelRouter -> None
    project_settings.JevRouter ->
      Some(model.service_word(transport.service(asked)))
  }
}

/// A worker's jail, derived from the Mandate its ticket holds. The project's
/// actor told the book that Mandate from its ledger, and the jail is derived on
/// every build of the session and never read back from what the session stored,
/// so a boot reopen, a resume and a retry all get the policy the ledger's
/// Mandate gives. A ticket the book has no Mandate for is an error and no
/// session is built: a worker with no Mandate has no policy to run under.
fn jail_of(
  book: Book,
  standing: project_standing.Standing,
  owner: policy.SandboxPolicy,
) -> Result(Option(project_jail.Jail), String) {
  case standing {
    project_standing.Worker(project:, ticket:, ..) ->
      project_book.recall(book, project, ticket)
      |> result.map_error(fn(_) {
        "project " <> project <> " has no mandate for ticket " <> ticket
      })
      |> result.map(fn(mandate) {
        Some(project_jail.jail_for(project_policy.for_mandate(mandate), owner))
      })

    // A routine's policy comes from its program's approval (`script_of`).
    project_standing.Router(..)
    | project_standing.Routine(..)
    | project_standing.Ordinary
    | project_standing.Member(..) -> Ok(None)
  }
}

/// What a router may look up, with the forms its project knows, read from the book
/// for the reason a Mandate is. Any other session gets nothing.
fn desk_of(
  book: Book,
  standing: project_standing.Standing,
  find: projectseam.Finder,
  lookups: List(project_lookup.Lookup),
) -> Result(project_lookup_tools.Desk, String) {
  // A router whose owner named no tool has nothing to ask the book.
  case standing, lookups {
    project_standing.Router(project:), [_, ..] -> {
      use known <- result.map(project_book.recall_lookups(book, project))
      project_lookup_tools.Desk(
        lookups:,
        known:,
        saw: fn(forms) {
          case find() {
            Ok(handle) -> project_host.saw_lookups(handle, forms)
            Error(Nil) -> Nil
          }
        },
        admit: fn() {
          find()
          |> result.replace_error("the project is not running")
          |> result.try(project_host.admit_lookup)
        },
      )
    }
    project_standing.Router(..), []
    | project_standing.Worker(..), _
    | project_standing.Routine(..), _
    | project_standing.Ordinary, _
    | project_standing.Member(..), _
    -> Ok(project_lookup_tools.none())
  }
}

/// What a routine's session runs, read from the book for the reason a Mandate is.
/// The book knows the programs that were approved and no other, so a session whose
/// routine it does not know is not built.
fn script_of(
  book: Book,
  standing: project_standing.Standing,
  find: projectseam.Finder,
) -> Result(Option(routine_script.Script), String) {
  case standing {
    project_standing.Routine(project:, routine:) ->
      project_book.recall_routine(book, project, routine)
      |> result.map_error(fn(_) {
        "project " <> project <> " has no approved routine " <> routine
      })
      |> result.map(fn(program) {
        Some(
          routine_script.Script(
            routine:,
            program:,
            now_ms: ffi_os.system_time_ms,
            finished: fn(run, outcome, shown) {
              // A project that has stopped reads the run as lost when it is back.
              case find() {
                Ok(handle) ->
                  project_host.routine_finished(
                    handle,
                    routine,
                    run,
                    outcome,
                    shown,
                  )
                Error(Nil) -> Nil
              }
            },
          ),
        )
      })
    project_standing.Worker(..)
    | project_standing.Router(..)
    | project_standing.Ordinary
    | project_standing.Member(..) -> Ok(None)
  }
}

/// A worker's clone must have a real `.git` directory when its session is
/// built. The session policy widens its writable roots to the Git directory a
/// `.git` file names (`workspace_policy.widening_linked_worktree`), and the
/// worker's jail can write its own workspace, so a worker that replaced the
/// directory with such a file would be given the owner's repository at its next
/// start. Refusing to build the session closes that door without a second
/// policy rule for ordinary sessions. A routine's program writes to its
/// workspace too, so its directory is held to the same. Routers and ordinary
/// sessions are not the host's clones and are not examined.
///
/// This is also where a daemon that runs no project work refuses it. Every build
/// of a worker or a routine passes here: a first start, a resumed ticket, a
/// reopen at boot and a person opening a saved session.
fn sound_workspace(
  registry: manager.Manager(serve.Resident),
  standing: project_standing.Standing,
  session: String,
  local_work: project_settings.LocalWork,
) -> Result(Nil, String) {
  // The host made these two workspaces, and jailed code writes to both.
  case standing {
    project_standing.Worker(..) -> {
      use view <- result.try(
        manager.get(registry, session)
        |> result.map_error(fn(error) { string.inspect(error) }),
      )

      // A worker elsewhere has no directory here to have replaced. Its executor
      // made the tree and derives the jail from its own record of it.
      case place_in(view.registration) {
        project_place.Here -> {
          use Nil <- result.try(works_here(local_work))
          project_repo.sound_clone(view.registration.workspace)
        }
        project_place.OnExecutor(..) | project_place.InPool(..) -> Ok(Nil)
      }
    }
    project_standing.Routine(..) -> {
      use view <- result.try(
        manager.get(registry, session)
        |> result.map_error(fn(error) { string.inspect(error) }),
      )

      // One elsewhere writes to no directory of this machine, as for a worker.
      case place_in(view.registration) {
        project_place.Here -> {
          use Nil <- result.try(works_here(local_work))
          project_repo.sound_routine(view.registration.workspace)
        }
        project_place.OnExecutor(..) | project_place.InPool(..) -> Ok(Nil)
      }
    }
    project_standing.Router(..)
    | project_standing.Ordinary
    | project_standing.Member(..) -> Ok(Nil)
  }
}

/// Whether this machine runs project work, as the refusal of what would.
fn works_here(local_work: project_settings.LocalWork) -> Result(Nil, String) {
  case local_work {
    project_settings.LocalWorkAllowed -> Ok(Nil)
    project_settings.LocalWorkRefused -> Error(project_settings.no_local_work)
  }
}

/// What a run end tells the project. A routine's says that its session may close.
/// A router's is stamped with the time it
/// happened so that the project can tell the end of the run that answered its
/// current batch from the late end of an earlier one. A worker's says whose run
/// it was, so that one that stopped without saying how it stands is noticed.
fn run_signal(
  standing: project_standing.Standing,
  find: projectseam.Finder,
  session: String,
) -> Option(fn() -> Nil) {
  case standing {
    project_standing.Router(..) ->
      Some(fn() {
        // A project that is not running has no batch for the end to settle.
        case find() {
          Ok(handle) ->
            project_host.router_run_ended(handle, ffi_os.system_time_ms())
          Error(Nil) -> Nil
        }
      })
    project_standing.Routine(routine:, ..) ->
      Some(fn() {
        // A project that is not running closes the session when it is back.
        case find() {
          Ok(handle) -> project_host.routine_turn_ended(handle, routine)
          Error(Nil) -> Nil
        }
      })
    project_standing.Worker(..) ->
      Some(fn() {
        // A project that is not running keeps its ticket as it was.
        case find() {
          Ok(handle) -> project_host.worker_run_ended(handle, session)
          Error(Nil) -> Nil
        }
      })
    project_standing.Ordinary | project_standing.Member(..) -> None
  }
}

/// The sessions among `ids` that belong to a project, with what each is to it,
/// read in one registry turn. A session that belongs to none is left out, as is
/// every session when the registry does not answer: a listing that cannot say
/// is shown whole, and never hides what it could not check.
///
/// ## Examples
///
/// ```gleam
/// // project_start.standings(registry, ["0198..."])
/// //   == [#("0198...", project_standing.Router("p-1"))]
/// ```
pub fn standings(
  registry: manager.Manager(instance),
  ids: List(String),
) -> List(#(String, project_standing.Standing)) {
  let read = fn(store) {
    list.filter_map(ids, fn(id) {
      case catalogue.project_standing(store, id) {
        Ok(found) ->
          case project_standing.from_catalogue(found) {
            project_standing.Ordinary -> Error(Nil)
            held -> Ok(#(id, held))
          }
        Error(_) -> Error(Nil)
      }
    })
  }

  // An unanswering registry reports nothing, which hides nothing.
  case manager.with_catalogue(registry, read) {
    Ok(found) -> found
    Error(_) -> []
  }
}

/// Only a worker has a log the project reads. A router's conversation is
/// with the project through its tools, and an ordinary session is not the
/// project's at all.
fn scan_feed(
  standing: project_standing.Standing,
  find: projectseam.Finder,
  session: String,
) -> Option(project_scan.Feed) {
  case standing {
    project_standing.Worker(..) -> Some(projectseam.feed(find, session))
    project_standing.Router(..)
    | project_standing.Routine(..)
    | project_standing.Ordinary
    | project_standing.Member(..) -> None
  }
}
