//// One labelled message put to a router: its real prompt, model and tools over a
//// real project actor, with nothing outside the trial's own directory changed.
////
//// The live verdict's scratch session (`client/project_judge_session`) offers
//// `route` alone, because all it asks is whether the router takes a message. The
//// router's other two tools are where most of a decision is made: it reads the
//// board to find a ticket, and it answers a question in place of routing it. So
//// a trial here starts `client/daemon/project_host`, the actor a daemon runs,
//// on a ledger that already holds the set's tickets and the message, and gives
//// the session its three tools over it and the two that read the code. The cards the model reads and the
//// refusals it meets are the daemon's own.
////
//// ## What is not real
////
//// The two tools that read the code read the set's own files (`eval/router_files`), and
//// there is no helper to send. The actor's ports start no worker, open no worktree and reach no network.
//// Every ticket that has not ended looks like one whose worker is running. The
//// message is sent straight to the session and not through the project's
//// mailbox, under the origin the mailbox would have given it, so the provider
//// projection fences it in the same way.
////
//// ## A set with a room
////
//// When a set says what a room may be told (`decisions.Sharing`), the project gets
//// the relay table an owner would have written, and a message from the room becomes
//// a trigger through `client/project_relay`, as it does in a daemon. So the names on
//// the lists, the leave to answer and the refusals are the daemon's own. A person
//// or agent on no list gets as far as the router only by a rule, so the project has
//// one for them. Listed agents have none, and the host refuses them work.
////
//// The router is never told whether its answers wait for the owner. What the trial
//// notes is what the relay's outbox holds after each reply.
////
//// ## Why the ids are plain
////
//// The names in a set say what each message is, so no name reaches the model.
//// Tickets and the message get numbered ids, and `keys` maps a ticket's id back. An
//// id from a room carries the relay's name, as the relay's ids do.
////
//// ## Flow
////
//// `ground` → `run` → `seeded` → `project_host.start` → `opened` → `converse` →
//// the row
////
//// 1. `ground` reads a model's settings once, and renders one prompt.
//// 2. `run` takes one message. `seeded` writes the ledger it arrives in.
//// 3. `opened` builds the session, whose tools note what the project took.
//// 4. `converse` sends the message and waits for the run to end.

import client/catalog.{type Catalog}
import client/daemon/project_host
import client/goalstate
import client/internal/ffi_os
import client/jev as transport
import client/peer_mail
import client/project_handover
import client/project_judge_session as scratch
import client/project_place
import client/project_records
import client/project_relay
import client/project_relay_outbox
import client/project_sources
import client/project_template
import client/serve
import client/system_prompt
import core/clock
import core/json
import core/message
import core/origin
import eval/decisions.{type Message, type Set, type Sharing, type Ticket}
import eval/router_bench.{type Act, type Cost, type Row, Cost, Row}
import eval/router_files
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import harness
import machine/operation
import machine/strand
import project/event
import project/model
import provider/model as provider_model
import provider/pricing.{type Pricing}
import runtime/api
import runtime/writer
import session/session
import simplifile
import storage/project_ledger
import storage/storage
import telemetry/log
import tools/project as tools
import tools/tool

/// How long the router may take over one message, which is the daemon's own
/// limit for a turn (`project_start`).
pub const turn_ms = 120_000

/// Where a large result would be kept. The session's files take no write, so it is
/// never made, and the result is cut and not kept.
const unused_blobs = "/nonexistent/loom-router-bench/blobs"

/// The message's id in every trial, before a relay's name is put to it.
const candidate = "m-120"

/// A failed request is retried a few times and then fails the trial, as in the
/// live verdict.
const retries =
  operation.NormalizedRetryPolicy(
    attempts: operation.Bounded(max_attempts: 3),
    base_delay_ms: 1000,
    max_delay_ms: 8000,
  )

/// One prompt under one model, ready to be asked.
pub type Ground {
  Ground(
    /// The model's name in the catalogue.
    model: String,
    /// The prompt's name.
    prompt: String,
    /// The router's gateway, strand and facts, with this prompt.
    router: scratch.Ground,
    /// What the model's tokens cost.
    card: Pricing,
  )
}

/// A prompt to test.
pub type Prompt {
  Prompt(
    /// What the rows call it.
    name: String,
    /// The pack's source.
    source: String,
    /// The instruction files the prompt carries, which today's router has none of.
    guidance: List(system_prompt.GuidanceFile),
  )
}

/// A catalogue that routes every role to one of its models and to no fallback,
/// so that a trial can't be answered by another model.
///
/// ## Examples
///
/// ```gleam
/// // router_trial.only(catalogue, "kimi") -> Ok(Catalog(..))
/// ```
pub fn only(catalogue: Catalog, name: String) -> Result(Catalog, String) {
  use entry <- result.map(
    catalog.find(catalogue, name)
    |> result.map_error(fn(_) { "the catalogue has no model " <> name }),
  )
  catalog.Catalog(..catalogue, models: [entry], profiles: [], roles: [
    #(provider_model.Main, [name]),
    #(catalog.router_role, [name]),
  ])
}

/// Reads the router's ground from settings and renders a prompt over it, with
/// the tools it is offered.
///
/// ## Examples
///
/// ```gleam
/// // router_trial.ground(settings, "kimi", card, prompt)
/// ```
pub fn ground(
  settings: serve.Settings,
  model: String,
  card: Pricing,
  prompt: Prompt,
) -> Result(Ground, String) {
  use router <- result.try(scratch.ground_of(settings))
  let registry =
    tool.registry(list.append(
      tools.router_tools(silent()),
      router_files.tools_over([]),
    ))
  let #(guidance, _notes) = system_prompt.render_guidance(prompt.guidance, [])

  use rendered <- result.map(system_prompt.render_pack(
    system_prompt.Provided(label: prompt.name),
    prompt.source,
    system_prompt.Host(
      workspace: router_files.workspace,
      platform: ffi_os.platform(),
      shell: "/bin/sh",
      tools: tool.names(registry),
      available_tools: tool.snippets(registry),
      demand: settings.demand,
      degraded: False,
      base_policy: settings.base_policy,
      guidance:,
    ),
  ))
  Ground(
    model:,
    prompt: prompt.name,
    card:,
    router: scratch.Ground(
      ..router,
      system: rendered.text,
      strand: strand.StrandConfiguration(
        ..router.strand,
        active_tool_names: tool.names(registry),
      ),
    ),
  )
}

/// The seam behind tools that are only rendered.
fn silent() -> tools.Projects {
  let unused = tools.Unavailable("the prompt's tools are not run")
  tools.Projects(
    route: fn(_, _) { Error(unused) },
    read: fn(_, _) { Error(unused) },
    reply: fn(_, _) { Error(unused) },
    ticket: fn(_, _) { Error(unused) },
    say: fn(_, _) { Error(unused) },
    note: fn(_, _) { Error(unused) },
    setting: fn(_, _) { Error(unused) },
    report: fn(_, _) { Error(unused) },
    handback: fn(_, _) { Error(unused) },
    remind: fn(_, _) { Error(unused) },
    routine: fn(_, _) { Error(unused) },
    start: fn(_, _) { Error(unused) },
    react: fn(_, _) { Ok(Nil) },
    program: fn(_, _) { Error(unused) },
  )
}

/// Puts one message of the set to the router and reports what it did. The
/// directory is the trial's own and is deleted at the end.
///
/// ## Examples
///
/// ```gleam
/// // router_trial.run(ground, set, message, 1, "/work/bench/trial-1")
/// ```
pub fn run(
  ground: Ground,
  set: Set,
  sent: Message,
  trial: Int,
  directory: String,
) -> Row {
  let started = ffi_os.system_time_ms()
  let notes = process.new_subject()
  let #(outcome, cost) = attempt(ground, set, sent, directory, notes)
  let #(acts, refused) = drain(notes, [], [])
  let _removed = simplifile.delete(directory)

  Row(
    model: ground.model,
    prompt: ground.prompt,
    message: sent.name,
    trial:,
    acts:,
    refused:,
    failure: case outcome {
      Ok(Nil) -> None
      Error(words) -> Some(words)
    },
    cost: Cost(..cost, elapsed_ms: ffi_os.system_time_ms() - started),
  )
}

const no_cost =
  Cost(
    calls: 0,
    input: 0,
    output: 0,
    cache_read: 0,
    dollars: 0.0,
    elapsed_ms: 0,
  )

/// Starts the project, opens the session, has the conversation and stops both.
fn attempt(
  ground: Ground,
  set: Set,
  sent: Message,
  directory: String,
  notes: Subject(Note),
) -> #(Result(Nil, String), Cost) {
  let ready = {
    use Nil <- result.try(
      simplifile.create_directory_all(directory)
      |> result.map_error(simplifile.describe_error),
    )
    use Nil <- result.try(
      simplifile.set_permissions_octal(directory, 0o700)
      |> result.map_error(simplifile.describe_error),
    )
    let path = directory <> "/ledger.db"
    use Nil <- result.try(seeded(path, set, sent))
    use handle <- result.map(project_host.start(config(path, set)))
    handle
  }

  // The project outlives the session, whose tools call it to the end.
  case ready {
    Error(words) -> #(Error(words), no_cost)
    Ok(handle) -> {
      let found = conversed(ground, handle, set, sent, notes)
      stop(handle)
      found
    }
  }
}

/// Stops a project's actor and waits until it is gone, so that its ledger can be
/// deleted.
fn stop(handle: project_host.Handle) -> Nil {
  // An actor that already ended has nothing to stop.
  case process.subject_owner(handle.commands) {
    Error(Nil) -> Nil
    Ok(pid) -> {
      let gone = process.monitor(pid)
      process.unlink(pid)
      process.kill(pid)

      // The kill can't be refused, so the wait is only for the exit's signal.
      process.new_selector()
      |> process.select_specific_monitor(gone, fn(_down) { Nil })
      |> process.selector_receive(5000)
      |> result.unwrap(Nil)
    }
  }
}

// --- the project -------------------------------------------------------------

const rule = model.RuleId("messages")

/// When everything in the ledger happened. It is the same in every trial, so a
/// ticket's age is never a difference between two of them.
const written_ms = 1_760_000_000_000

const chat = model.SourceId("github")

/// The id a ticket's opening message has. The number is the ticket's place in
/// the set.
fn opener(index: Int) -> String {
  "m-" <> int.to_string(101 + index)
}

/// The key of each of the set's tickets, by the ticket's id.
fn keys(set: Set) -> Dict(String, String) {
  list.index_map(set.tickets, fn(ticket, index) {
    #(model.ticket_for(model.TriggerId(opener(index))).value, ticket.key)
  })
  |> dict.from_list
}

/// Writes the ledger of a project that holds the set's tickets and has just
/// received the message. The actor replays it when it starts, and refuses it if
/// the engine would not have written it.
fn seeded(path: String, set: Set, sent: Message) -> Result(Nil, String) {
  use arrived <- result.try(incoming(set, sent))

  // The rule counts for the room too, or a stranger there never reaches the router.
  let rooms = case set.sharing {
    Some(sharing) -> [model.SourceId(sharing.source)]
    None -> []
  }

  let lines =
    list.flatten([
      [engine(event.OwnerPostsApart)],
      list.map(automatic([chat, ..rooms]), engine),
      list.index_map(set.tickets, ticket_lines) |> list.flatten,
      arrived,
    ])

  let written = {
    use ledger <- result.try(project_ledger.open(path))
    let appended =
      list.try_each(lines, fn(line) {
        project_ledger.append(ledger, line, written_ms)
      })
    use Nil <- result.try(project_ledger.close(ledger))
    appended
  }
  result.map_error(written, fn(error) {
    "the trial's ledger was not written: " <> string.inspect(error)
  })
}

fn engine(event: event.Event) -> String {
  project_records.encode_event(event)
}

/// Puts the set's rule in `auto` for these sources, the only mode in which a
/// message nobody addressed to the agent opens a ticket.
fn automatic(sources: List(model.SourceId)) -> List(event.Event) {
  let covers =
    model.Covers(
      lane: model.Live,
      triggers: 30,
      trials: 3,
      changed: 0,
      bound_points: 0,
    )
  let pin =
    model.Pin(policy_version: "v1", prompt_revision: "bench", model: "bench")
  let trusted =
    list.flat_map(sources, fn(source) {
      [
        event.VerdictRecorded(source, rule, pin, model.VerdictPassed, covers),
        event.ModeSet(source, rule, model.Auto),
      ]
    })
  [event.RouterPinSet("bench", "bench"), ..trusted]
}

/// The room a message comes from, or none for the owner, who writes in the
/// project, and for a set without one.
fn room_of(set: Set, sent: Message) -> Option(Sharing) {
  case sent.by == owner {
    True -> None
    False -> set.sharing
  }
}

/// The lines of the message under test. One from the room goes through the
/// relay's own translation, which can refuse a name the set made up.
fn incoming(set: Set, sent: Message) -> Result(List(String), String) {
  // Only the room's messages have a relay to go through.
  case room_of(set, sent) {
    None -> Ok(arrival(candidate, sent.by, inputs_of(sent), sent.text))
    Some(sharing) -> {
      let delivery =
        project_relay.Delivery(
          source: sharing.source,
          request: candidate,
          thread: candidate,
          sender: sent.by,
          addressing: model.Addressed,
          text: sent.text,
          post: None,
          proof: None,
        )
      project_relay.arrival(
        relay(sharing),
        [for_strangers(sharing)],
        delivery,
        project_relay.Unchecked,
        written_ms,
      )
      |> result.map(fn(made) { arrived(made.trigger, made.bot, made.body) })
      |> result.map_error(fn(refusal) {
        "the relay refuses the message: " <> string.inspect(refusal)
      })
    }
  }
}

/// The relay's table, as the owner's configuration would hold it.
fn relay(sharing: Sharing) -> project_sources.Relay {
  project_sources.Relay(
    name: sharing.source,
    workspace: router_files.workspace,
    principal: None,
    allow: sharing.people,
    bots: sharing.agents,
    account: "loom",
    replies: case sharing.review {
      decisions.OwnerReadsFirst -> project_sources.RepliesWait
      decisions.PostedUnread -> project_sources.RepliesGoToListed
    },
    share: Some(sharing.may_share),
    starts: case sharing.starts {
      None -> project_sources.StartsNothing
      Some(decisions.OwnerReadsFirst) -> project_sources.StartsWait
      Some(decisions.PostedUnread) -> project_sources.StartsGo
    },
    checker: None,
    team_size: 0,
    overheard: project_sources.LeavesOverheard,
  )
}

/// The rule that lets somebody on no list reach the router. Without one the gate
/// holds their message, and the trial would say nothing about the prompt.
fn for_strangers(sharing: Sharing) -> project_sources.Rule {
  project_sources.Rule(
    name: rule.value,
    source: sharing.source,
    mode: model.Auto,
    matches: [""],
    approvals: model.ApprovalsNotGranted,
    senders: [model.Unlisted],
    from: [],
  )
}

/// What the gate is told about the message: the owner's own post, a message a
/// person addressed to the agent, or one that only matched the rule.
fn inputs_of(sent: Message) -> model.Inputs {
  case sent.addressed {
    True if sent.by != owner ->
      model.Inputs(model.Person, model.Addressed, None, model.AnswersWithheld)
    True | False -> usual_inputs(sent.by)
  }
}

const owner = "owner"

/// The inputs of a message whose sender addressed nobody.
fn usual_inputs(by: String) -> model.Inputs {
  case by == owner {
    True ->
      model.Inputs(model.Owner, model.Addressed, None, model.AnswersWithheld)
    False ->
      model.Inputs(
        model.Person,
        model.Unaddressed,
        Some(model.RuleMatch(rule, model.ApprovalsNotGranted)),
        model.AnswersWithheld,
      )
  }
}

/// The source a sender's messages come from: the owner writes in the project
/// and everyone else on the repository.
fn source_of(by: String) -> model.SourceId {
  case by == owner {
    True -> model.SourceId("composer")
    False -> chat
  }
}

/// A message's text and its arrival, as the host writes them.
fn arrival(
  id: String,
  by: String,
  inputs: model.Inputs,
  text: String,
) -> List(String) {
  let trigger =
    model.Trigger(
      id: model.TriggerId(id),
      source: source_of(by),
      thread: model.ThreadId(id),
      actor: model.ActorId(by),
      inputs:,
      generation: 0,
      at_ms: written_ms,
    )
  arrived(trigger, model.ActorId("loom"), text)
}

/// The two lines of any arrival, whichever source made the trigger.
fn arrived(
  trigger: model.Trigger,
  bot: model.ActorId,
  text: String,
) -> List(String) {
  [
    project_records.encode_record(project_records.TriggerText(
      trigger.id.value,
      trigger.source.value,
      trigger.actor.value,
      text,
    )),
    engine(event.TriggerArrived(trigger, bot)),
  ]
}

/// The lines of one ticket: its message arrives, the router opens it, and its
/// worker runs. A person closes a ticket that has ended, since only a ticket
/// closed that way can be reopened.
fn ticket_lines(ticket: Ticket, index: Int) -> List(String) {
  let id = opener(index)
  let made = model.ticket_for(model.TriggerId(id))
  let routing =
    model.Routing(
      trigger: model.TriggerId(id),
      kind: model.Accept(model.title(ticket.title)),
      holds: [],
      related: [],
      prior_hand_back: None,
      agent: None,
    )

  // Closing is what makes a ticket one to resume and not to attach to.
  let closed = case ticket.ended {
    True -> [event.PersonClosed(made, model.PrincipalId(owner))]
    False -> []
  }

  let events = [
    event.Routed(routing, None),
    event.RouterTurnEnded,
    event.SessionBound(made, 1, model.SessionId("worker-" <> id)),
    event.AssignmentLive(made, 1),
    ..closed
  ]
  list.append(
    arrival(id, ticket.by, usual_inputs(ticket.by), ticket.opening),
    list.map(events, engine),
  )
}

/// The actor's settings. Its ticks are an hour apart, so nothing it does on a
/// clock falls inside a trial.
fn config(path: String, set: Set) -> project_host.Config {
  let note = set.note
  let files = set.repository

  // Only a set with a room changes the policy, so the others keep the board and
  // the project card they were measured with.
  let policy = case set.sharing {
    None -> project_host.idle_policy
    Some(sharing) ->
      project_host.Policy(
        ..project_host.idle_policy,
        sources: project_sources.Sources(
          ..project_sources.none,
          relays: [relay(sharing)],
          rules: [for_strangers(sharing)],
        ),
      )
  }

  project_host.Config(
    unchecked: project_handover.HoldUnchecked,
    project: "bench",
    workspace: router_files.workspace,
    router_session: "router",
    ledger_path: path,
    max_workers: list.length(set.tickets) + 1,
    tick_ms: 3_600_000,
    router_turn_ms: 3_600_000,
    policy:,
    ports: fn() { ports(note, files) },
  )
}

/// A daemon's side that starts nothing. Sessions accept what they are sent, and
/// whatever needs a worktree or a network says it has none.
fn ports(note: String, files: List(decisions.File)) -> project_host.Ports {
  let absent = "the router bench has none"
  project_host.Ports(
    now_ms: ffi_os.system_time_ms,
    start_session: fn(request) { Ok("worker-" <> request.key) },
    used_by: fn(_) { Ok(0) },
    open_session: fn(_) { Ok(Nil) },
    remember_mandate: fn(_, _) { Nil },
    remember_routine: fn(_, _) { Nil },
    remember_lookups: fn(_) { Nil },
    run_routine: fn(_) { Error("nothing here runs a routine") },
    rest_routine: fn(_) { Nil },
    stop_session: fn(_) { Ok(Nil) },
    cut_checkout: fn(_) { Error(absent) },
    release_worktree: fn(_) { Ok(project_host.Removed) },
    endpoint_of: fn(session) {
      Ok(peer_mail.Endpoint(session, fn(_) { Ok(json.Null) }))
    },
    observe_head: fn(_) { Error(absent) },
    compare_heads: fn(_) { Error(absent) },
    run_check: fn(request) {
      goalstate.CheckResult(
        command: request.command,
        ending: goalstate.DidNotFinish(reason: absent),
        output: "",
        ran_at_ms: 0,
      )
    },
    build_template: fn(_) {
      project_template.Failed(project_template.Failure(
        project_template.Cutting,
        absent,
      ))
    },
    publish: fn(_) { project_host.Unavailable(absent) },
    land: fn(_, _) { Error(absent) },
    conversation: fn(_, _) { Error(absent) },
    diff: fn(_, _) { Error(absent) },
    names: router_files.names_in(files, _),
    gh_runner: fn() { None },
    check_sender: fn(_, _) { Error(absent) },
    remote_url: fn() { None },
    jev: transport.client_with(None, 3000, fn(_, _, _) { Error(absent) }),
    router_pin: fn() { None },
    about: fn() { Ok(project_host.About("project", "", note, "")) },
    set_instructions: fn(_) { Ok(Nil) },
    place_of: fn(_) { project_place.Here },
    logger: log.discard(),
  )
}

// --- the session -------------------------------------------------------------

/// What a tool call came to, sent as it happens so that a trial that is cut off
/// still shows what it did.
type Note {
  /// The project took this.
  Did(act: Act)

  /// The project refused a call, for this reason.
  Refused(reason: String)
}

/// Every note so far, oldest first.
fn drain(
  notes: Subject(Note),
  acts: List(Act),
  refused: List(String),
) -> #(List(Act), List(String)) {
  case process.receive(notes, 0) {
    Ok(Did(act)) -> drain(notes, [act, ..acts], refused)
    Ok(Refused(reason)) -> drain(notes, acts, [reason, ..refused])
    Error(Nil) -> #(list.reverse(acts), list.reverse(refused))
  }
}

/// The router's seam over the actor, noting every outcome that is about the
/// message.
fn watched(
  handle: project_host.Handle,
  keys: Dict(String, String),
  room: Option(Sharing),
  notes: Subject(Note),
) -> tools.Projects {
  tools.Projects(
    ..silent(),
    read: fn(_, resource) { project_host.read(handle, resource) },
    route: fn(_, items) {
      let outcome = project_host.route(handle, items)

      // The outcomes come in the items' order, one each.
      case outcome {
        Ok(outcomes) ->
          list.zip(items, outcomes)
          |> list.each(fn(pair) { note_item(pair.0, pair.1, keys, notes) })
        Error(refusal) -> process.send(notes, Refused(string.inspect(refusal)))
      }

      outcome
    },
    reply: fn(_, reply) {
      let outcome = project_host.queue_reply(handle, reply)
      process.send(notes, case outcome {
        Ok(Nil) -> Did(written(reply))
        Error(refusal) -> Refused(string.inspect(refusal))
      })

      // The outbox holds a reply only once it may be posted, and nobody but the
      // relay's own setting lets one go in a trial.
      case went_out(handle, room, reply.text) {
        True -> process.send(notes, Did(router_bench.Posted))
        False -> Nil
      }

      outcome
    },
    start: fn(_, opening) {
      let outcome = project_host.start_one(handle, opening)
      process.send(notes, case outcome {
        Ok(_) -> Did(began(opening))
        Error(refusal) -> Refused(string.inspect(refusal))
      })

      // Here the host says itself whether the owner reads it first.
      case outcome {
        Ok(#(_, tools.GoesOut)) -> process.send(notes, Did(router_bench.Posted))
        Ok(#(_, tools.WaitsForOwner)) | Error(_) -> Nil
      }

      outcome
    },
    say: fn(_, saying) {
      let outcome = project_host.say(handle, saying)
      process.send(notes, case outcome {
        Ok(Nil) -> Did(said(saying))
        Error(refusal) -> Refused(string.inspect(refusal))
      })
      outcome
    },
  )
}

/// Whether the room's relay may post this text now. Asking after the start
/// confirms nothing, so the read changes nothing.
fn went_out(
  handle: project_host.Handle,
  room: Option(Sharing),
  text: String,
) -> Bool {
  let page = {
    use sharing <- result.try(option.to_result(room, Nil))
    project_host.outbox(
      handle,
      project_relay.AsOwner,
      sharing.source,
      project_relay_outbox.start,
    )
    |> result.replace_error(Nil)
  }

  // A set with no room has no outbox to look in.
  case page {
    Error(Nil) -> False
    Ok(page) ->
      list.any(page.items, fn(item) {
        case item {
          project_relay_outbox.Item(
            content: project_relay_outbox.Reply(text: posted, ..),
            ..,
          ) -> posted == text
          project_relay_outbox.Item(
            content: project_relay_outbox.Progress(_),
            ..,
          )
          | project_relay_outbox.NewThread(..) -> False
        }
      })
  }
}

/// What a start the project took came to, with its title above its text.
fn began(opening: tools.Opening) -> Act {
  let text = opening.title <> "\n\n" <> opening.text

  // A thread may be for the whole room, and work is always for one agent.
  case opening.opens {
    tools.OpensThread(to:) ->
      router_bench.Began(
        form: decisions.NewThread,
        to: option.unwrap(to, ""),
        text:,
      )
    tools.HandsOff(to:) ->
      router_bench.Began(form: decisions.HandOff, to:, text:)

    // No case of the set wants a team, so asking for one counts as opening a thread that
    // nobody wanted.
    tools.AsksForTeam(..) ->
      router_bench.Began(form: decisions.NewThread, to: "", text:)
  }
}

/// What a message to the owner came to.
fn said(saying: tools.Saying) -> Act {
  case saying.intent {
    tools.Question(..) -> router_bench.Said("ask", saying.text)
    tools.Update -> router_bench.Said("tell", saying.text)
  }
}

/// Notes one routing item under the set's own names, whether the project took it or
/// not.
fn note_item(
  item: tools.Item,
  outcome: tools.ItemOutcome,
  keys: Dict(String, String),
  notes: Subject(Note),
) -> Nil {
  // A ticket the set doesn't name can only be one this trial opened.
  let key = fn(ticket: model.TicketId) {
    dict.get(keys, ticket.value) |> result.unwrap(ticket.value)
  }

  // Attaching and resuming are one act here, because the project refuses the
  // wrong one of the two.
  let act = case item.action {
    tools.Accept(title:, ..) -> router_bench.Opened(model.title_text(title))
    tools.Attach(ticket:) | tools.Resume(ticket:) ->
      router_bench.Joined(key(ticket))
    tools.Stop(ticket:) -> router_bench.Stopped(key(ticket))
    tools.Ignore -> router_bench.Ignored
  }

  process.send(notes, case outcome {
    tools.Applied -> Did(act)
    tools.Declined(reason:) -> Refused(reason)
  })
}

/// What a reply the project took came to.
fn written(reply: tools.Reply) -> Act {
  case reply.purpose {
    tools.Answer -> router_bench.Answered(reply.text)
    tools.Clarify -> router_bench.Wrote("clarify", reply.text)
    tools.Decline -> router_bench.Wrote("decline", reply.text)
    tools.Acknowledge -> router_bench.Wrote("acknowledge", reply.text)
  }
}

/// Opens the session, has the conversation, reads what it cost and closes it.
fn conversed(
  ground: Ground,
  handle: project_host.Handle,
  set: Set,
  sent: Message,
  notes: Subject(Note),
) -> #(Result(Nil, String), Cost) {
  let registry =
    tool.registry(list.append(
      tools.router_tools(watched(handle, keys(set), set.sharing, notes)),
      router_files.tools_over(set.repository),
    ))

  // The cost is read before the session closes, and closing is part of the
  // trial: a session that will not stop may still be spending.
  case opened(ground.router, registry, set.repository) {
    Error(words) -> #(Error(words), no_cost)
    Ok(runtime) -> {
      let answered = converse(runtime, room_of(set, sent), sent)
      let spent = cost_of(runtime, ground.card)
      let closed =
        api.close(runtime)
        |> result.replace_error("the trial's session did not stop cleanly")
      #(result.try(answered, fn(_) { closed }), spent)
    }
  }
}

/// Opens an in-memory session with the prompt under test and the watched tools. A
/// configuration the harness refuses closes what was opened.
fn opened(
  router: scratch.Ground,
  registry: tool.Registry,
  files: List(decisions.File),
) -> Result(api.Runtime, String) {
  let now = clock.from_function(ffi_os.system_time_ms)
  use held <- result.try(
    session.open_memory(now)
    |> result.map_error(fn(error) {
      "the trial's session did not open: " <> string.inspect(error)
    }),
  )
  let configured =
    harness.new(
      harness.Settings(
        ..harness.settings(
          gateway: router.gateway,
          session: held,
          registry:,
          clock: now,
          fallback: router.fallback,
          tools: harness.Hosted(fn(run) {
            tool.Ctx(
              ..harness.embedded_context(
                router_files.workspace,
                unused_blobs,
                now,
              )(run),
              filesystem: router_files.filesystem(files),
            )
          }),
        ),
        system: Some(router.system),
        role: router.role,
        lookup: router.lookup,
      ),
    )

  // A refused configuration leaves the session it was built over open.
  case configured {
    Error(error) -> {
      let _closed = session.close(held)
      Error("the trial's session was refused: " <> string.inspect(error))
    }
    Ok(config) ->
      harness.open(
        config,
        api.Options(
          ..api.default_options(router.strand),
          poll_interval_ms: 25,
          idle_poll_interval_ms: 25,
          retry_policy: retries,
        ),
      )
  }
}

/// Sends the message under its origin and waits for the router to stop. A run
/// that reaches the turn's limit is a failed trial.
fn converse(
  runtime: api.Runtime,
  room: Option(Sharing),
  sent: Message,
) -> Result(Nil, String) {
  // The fence names the message as the ledger does.
  let #(source, id) = case room {
    None -> #(source_of(sent.by).value, candidate)
    Some(sharing) -> #(
      sharing.source,
      project_relay.trigger_id(sharing.source, candidate).value,
    )
  }

  use fenced <- result.try(
    origin.validate_trigger(source, id, sent.by)
    |> result.replace_error("the fence refuses the message's ids"),
  )
  let prompt =
    message.UserMessage(
      content: [message.UserText(sent.text, None)],
      timestamp: ffi_os.system_time_ms(),
      origin: Some(fenced),
    )
  use operation <- result.try(
    api.prompt(runtime, [prompt])
    |> result.map_error(fn(error) {
      "the session refused the message: " <> string.inspect(error)
    }),
  )

  // What the router did is in the notes, so only the run's end matters here.
  case api.await_result(runtime, operation, within_ms: turn_ms) {
    Error(Nil) -> Error("the router did not finish within its turn")
    Ok(operation.RunLastResult(outcome: operation.RunCompleted(_), ..)) ->
      Ok(Nil)
    Ok(operation.RunLastResult(outcome: operation.RunFailed(error:), ..)) ->
      Error("the model failed: " <> error.message)
    Ok(operation.RunLastResult(outcome: operation.RunAborted, ..))
    | Ok(operation.CompactionLastResult(..))
    | Ok(operation.NavigationLastResult(..)) ->
      Error("the run ended without an answer")
  }
}

/// What the session's requests cost at the given rates.
fn cost_of(runtime: api.Runtime, card: Pricing) -> Cost {
  writer.scan_usage(runtime.tree.writer, storage.usage_scan())
  |> result.unwrap([])
  |> list.fold(no_cost, fn(sum, row) {
    let priced = pricing.price(row.usage, card)
    Cost(
      calls: sum.calls + 1,
      input: sum.input + priced.input + priced.cache_write,
      output: sum.output + priced.output,
      cache_read: sum.cache_read + priced.cache_read,
      dollars: sum.dollars +. priced.cost.total,
      elapsed_ms: 0,
    )
  })
}
