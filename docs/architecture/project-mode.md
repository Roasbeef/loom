# Project mode

Project mode lets one long-lived router session decide what becomes work for a repository, and runs each piece of work in its own ordinary session. This document describes who owns which state, which process touches it, and how a request moves from a post or a GitHub comment to a durable result. It reflects the code on `project/super-agent-mode` as of draft PR #1164, and what [protocol-change/138](../../protocol-change/138-first-class-projects.md) added since.

For why the design has this shape, see the [design note](../design-notes/project-mode.md). For the wire formats, see [protocol-change/106](../../protocol-change/106-project-mode.md), 138 and section 3.32 of [client-protocol.md](../client-protocol.md). For the sessions a project is built from, see [sessions.md](sessions.md), and for the instrument behind a verdict, see [evaluation.md](evaluation.md).

## Components

All decisions live in the pure package `packages/project`, and one actor per project performs them. The engine takes an event and returns the next state and a list of effects as data, or a refusal that changes nothing. The actor writes the event and its effect rows to the ledger in one transaction, and only then performs the effects. Everything that touches a process, a file or a network is reached through the actor's `Ports`, so the engine runs under a model-based test with no processes.

```mermaid
flowchart TB
    subgraph Server["client/daemon/server.gleam"]
        Cmd["projects.* commands<br/>through project_start.Control"]
    end

    subgraph Book["project_book"]
        Table["table actor<br/>handles, mandates, crash history"]
        Sup["factory_supervisor<br/>restart Temporary"]
    end

    subgraph Actor["project_host"]
        Host["Host<br/>engine state, Watcher, runs"]
        Ports["Ports<br/>closures from project_start.ports_for"]
    end

    subgraph Pure["packages/project"]
        Engine["engine.apply"]
        Gate["gate.classify, gate.acceptance"]
    end

    Ledger[("project_ledger<br/>ledger.db")]
    Registry["manager registry<br/>catalogue_projects and its workers,<br/>details and members"]
    Router["router session<br/>route, project_read, reply,<br/>ticket, say, note,<br/>propose_setting,<br/>and reads the code"]
    Worker["worker session<br/>workspace tickets/name"]
    Scan["project_scan<br/>one per worker"]

    Cmd -- "project_book.get, then ask" --> Host
    Cmd -- "project_places, with_catalogue" --> Registry
    Sup -- "start_child" --> Host
    Host -- "Event" --> Engine
    Engine --> Gate
    Engine -- "#(State, List(Effect))" --> Host
    Host -- "append_with_effects" --> Ledger
    Host --> Ports
    Ports -- "create_scoped, stop_session" --> Registry
    Registry --> Router
    Registry --> Worker
    Router -- "RouteItems" --> Host
    Worker -- "report" --> Host
    Scan -- "HumanTurn, ReplayReport" --> Host
    Registry -- "on_session_ended, then SessionGone" --> Table
    Table -- "SessionGone" --> Host
```

A project is a catalogue row and a role over ordinary sessions, with no session kind of its own. `client/project_standing` lifts a session's catalogue row to `Ordinary`, `Router(project)`, `Worker(project, ticket, seq)` or `Member(project)`, and `serve.seat_project` applies the `Seat` that goes with it: prompt pack, tool ceiling, jail and scan feed. A member has no `Seat`: it is an ordinary session the owner put in the project, and only its prompt differs.

| Type or module | Owns | Does not own |
| --- | --- | --- |
| `project/engine`, `intake`, `queue`, `route`, `schedule`, `work` | Every transition of `State`, and the effects each one owes | Persistence, execution of effects, any clock |
| `project/gate` | A trigger's strength, and whether a rule's mode lets inferred work proceed | Any model output, which it never reads |
| `project/asking` | Whom the router may answer besides the owner, how often in a thread, and when again; and whether a run may begin something nobody asked for | What may be told, which is the owner's text and the router's to keep to |
| `project/readiness`, `project/host` | The `Ready` state, buildable only from the opaque `CheckPassed` | Running a check |
| `project/policy` | `WorkerPolicy` derived from a `Mandate` by type | The broker policy, which `client/project_jail` maps it onto |
| `project/overlap` | Which open tickets' commits to compare, when, and what the board may say of the answer | Git, which `project_repo.compare_heads` runs, and any effect on a ticket |
| `project_host` (`Host`) | The engine state in memory, the ledger connection, `Watcher`, the in-memory `runs` | The catalogue, sessions, Git and GitHub, reached through `Ports` |
| `project_book` | A table of each project's `Handle` and each ticket's `Mandate` | Any decision: the table never calls into an actor |
| `project_start` | Making a project, `ports_for`, `seat`, `instructions`, `reopen` | Ticket state |
| `project_places` | The project record, the list, `update`, `archive`, `restore` and membership, over a `Reach` of closures | Tickets, and the catalogue connection, which it borrows for a turn |
| `client/project_overrides`, `project_presets`, `project_proposal` | The ten keys a project holds (five settings, the GitHub source switch, its allow list, the rule presets, what happens to a reply and where workers run), their precedence over `[project]`, and the table that proposes `setup` and `check` | Persistence, which `project_host` does, and any command run |
| `storage/project_ledger` | The SQLite file's schema and its transactions | A process: it runs in the actor |
| `client/project_repo`, `project_publish` | `host.git`, the template, per-ticket clones, check trees, the push and the pull request | Whether a commit may be published, which the engine decides |
| `client/project_template`, `template_state` | A template build (cut, `setup`, base check, swap) and the pure state of where the template stands | When a build runs, which the actor decides, and the sandbox, which `worktrees` provides |
| `client/project_poller`, `project_watcher`, `project_github` | One bounded pass over GitHub, its schedule, and translation to triggers | Admission, which the gate decides |
| `project/tape`, `judge`, `standing`, `client/project_judge`, `project_judge_session` | Recorded tapes, verdict arithmetic, scratch judgement sessions | The `auto` decision, which `state.verdict_of` reads from the engine |

## A project as a place to work

Beside its tickets a project has a name, a description, instructions and member sessions (protocol-change/138). They live in the catalogue and not in the ledger, for two reasons. A session's builder runs while the project's actor waits for it, so it can't ask the actor for the instructions, and the catalogue still answers for a project whose actor is down or archived.

- **Details.** `catalogue_project_details` has a row only once something was said about the project. Without one, the project reads as the last component of its workspace path at revision 0. `projects.create` writes the name it is given, so such a project starts at revision 1. `projects.update` echoes the revision it read, and a stale one is `conflict` and writes nothing.
- **Routing note.** `routing_note` says what belongs in the project (protocol-change/139). The router reads it in the `project` resource. The record's `decision_service` says whether a decision service is asked before the router, from `[project] router`.
- **Members.** `catalogue_project_sessions` is keyed by session, so a session is in at most one project, and adding it to another moves it in one transaction. A router or a worker can't be a member. A member may work in any folder, and membership changes no tool, jail, approval, model or memory scope. A listed member carries `project` and never `standing`, because a client leaves a session with a standing out of the list a person picks from.
- **Joining at creation.** `sessions.create` with a `project` checks that the project is active, reserves the session, adds the membership and only then opens it, so the first prompt has the instructions. An unknown or archived project is refused before anything is reserved.
- **Model profile.** `projects.create` takes an optional `profile`, which the router's registration stores. Nothing else records it: the project's profile is whatever its router's registration names, so `/profile` in the router's session changes it. `project_start.worker_roles` gives a new worker its agent's profile, or else the router's. An assignment that already has a registration repeats that one, because the router may have switched between an interrupted start and its retry. `serve.seat_project` clears a profile's sandbox, tools and approval ceiling for both, so the profile only chooses models.
- **Instructions.** `project_start.instructions` reads them on every build of a member, a worker or the router, and [the prompt](prompt.md) carries them in an `origin=project` block. A prompt is pinned when a session first starts, so a change reaches only members and workers started afterwards. The router is one session for the life of its project, so it gets a new prompt: see *An older router* below.

- **Shared files.** A project's files (protocol-change/151) are in `<state>/projects/<id>/shared`, and no process owns them: `storage/project_files` records versions in one SQLite file, and `client/project_store` keeps the contents by digest and moves them into place inside the transaction that records them, so the immediate transaction is the lock. The owner reaches them through `daemon/project_shelf`, over the control socket and two HTTP routes, and a session through `daemon/project_desk`, which asks what the session is to a project on every call. Who saved a version therefore comes from the standing at that moment, and a session that left the project is refused by the tools it still holds. The directory is made before any session of the project opens, because a sandbox hides only what existed when its policy was built.

`projects.archive` and `projects.restore` cross the catalogue and the actor, and the order of their steps is what keeps a failure readable.

```mermaid
sequenceDiagram
    autonumber
    participant P as project_places
    participant Host as project_host
    participant Book as project_book
    participant Cat as catalogue

    P->>Book: take the project
    P->>Host: retire
    alt a ticket is being worked
        Host-->>P: refused in words, nothing changed
    else none is
        Host-->>P: the actor ends in the same turn
        P->>Book: drop, so the table does not restart it
        P->>Cat: archive_project
        alt the mark cannot be written
            P->>Host: start again from the ledger
        else marked
            P->>P: stop the router session
        end
    end
    P->>Book: let the project go
    Note over P,Cat: restore takes the project, marks it active, then starts it
```

Only the actor knows whether a ticket is being worked, so its answer and its end are one turn. An archived project has no handle in the table, so its board and its posts are `not_found`, and `reopen` starts only active projects. Members keep running and stay members. Creating over the workspace of an archived project answers that project with `state: "archived"` and starts nothing, and the web page and `loom project init` say so and name `loom project restore`. An actor that does not answer within the ask's 10 s has refused nothing, since it may read the request later and end, so the reply is `unavailable` and archiving again finishes it. A restore that starts the actor but can't open the router yet, such as one still closing, succeeds as a boot does, and the next offer opens the router. A restore whose start fails leaves the project active and not running, which the list shows and the next boot tries again.

**One request at a time.** Finding that a project has no actor and starting one are two steps, and an archive has a gap between the actor's end and the mark. So `create`, `restore`, `archive` and `reopen` each take the project first (`project_book.holding`) and read its state after they have it. The table grants a project to one process at a time and the rest wait in order, up to 20 s. It monitors the holder, so one that dies lets go. The held work runs in a process that outlives the request, because a request that ended during a start would leave an actor nobody recorded. Only requests for the same project wait: the table keeps answering lookups, and each project's actors run under a supervisor of their own, since a supervisor runs its child's initialiser, and so the replay, in its own turn.

**Archiving a project whose actor is down.** The ledger decides, as the actor would have. `project_host.working_at_rest` replays it without an actor, because starting one performs what fell due while the project was down, and that can open the router and the workers' sessions. If no ticket is being worked the project is archived and nothing was started. If one is, the archive is refused and the actor is started, because the refusal asks a person to stop or close the ticket and only the actor can. A ledger that can't be read, or an actor that won't start, doesn't keep the project: it is archived all the same, so that a project broken in either way can still be put away. An actor that starts and crashes later does not count: stop or close its tickets first. A worker session of such a project stays open until a person stops it. Archiving an archived project answers its record and starts nothing. If the registry was too busy to answer the mark in time, the project is started again and the mark may still land, which leaves an archived project with an actor; archiving it again ends that actor.

## Boot

Boot rebuilds each project's actor from its ledger before any session is opened, because a session's builder reads the actor's seam and the ticket's `Mandate`.

```mermaid
sequenceDiagram
    autonumber
    participant Main as main.reopen_projects
    participant Start as project_start.reopen
    participant Book as project_book
    participant Host as project_host.boot
    participant Ledger as project_ledger
    participant Reg as manager registry

    Main->>Reg: root.ready(daemon, within 20_000)
    Main->>Start: reopen(env)
    Start->>Reg: on_session_ended(fn -> project_book.session_ended)
    loop each ProjectActive project, by created_ms
        Start->>Book: launch(config)
        Book->>Host: start_child
        Host->>Ledger: open, restore_snapshot, replay in pages of 500
        alt a line fails to decode or the engine refuses it
            Host-->>Start: start fails, naming the line
            Note over Start: logs project.start_failed, skips this project
        else replayed
            Host->>Host: rearm_router_clock, recover_interrupted, queue_reopens
            Host->>Book: remember_mandates
            Host->>Host: configure_rules, pin_router_at_boot, perform_due
            Start->>Reg: open router, reopen each live worker
            opt manager.Catalogue(Missing) for a worker
                Start->>Host: session_gone
            end
        end
    end
```

Mandates reach the book before `perform_due` because performing can start or open a worker, and that worker's builder runs in the registry while the actor waits for it, so it can't ask the actor. `pin_router` writes nothing when the digest and model are unchanged, and a change returns any `auto` rule to `observe` in that same event.

The opens at the end of boot are one try each, and a session file can refuse them. A daemon killed with `kill -9` runs no release, so its writer lease on each session file lasts until it expires (60 seconds from the last renewal), and a daemon restarted inside that window is refused with `lease_held`. A second live daemon is refused the same way for as long as it lives, and nothing here weakens that. `queue_reopens` therefore writes a `reopen` row for the router and one for each session that holds a slot, due after the first tick, which is when the project's handle is in the table and a session builder can find it. The row calls `open_session`, which waits for the open to settle (`project_start.open_and_wait`) so that a refusal comes back with the registry's own words. A refusal defers the row under the usual back-off, and the ninth failure, about three minutes in, is final. A worker is then failed with `the worker's session did not reopen after 9 attempts: <reason>`, and the router, which the next offer opens on demand, is logged. A `reopen` row for a session whose assignment has since ended is settled without opening it. The `recover` row for the restart note goes through the same open and has the same nine attempts, so the note reaches the worker as soon as the lease is gone, with nobody to ask.

## A crashed actor

`project_book` starts each actor as a `Temporary` child of its factory supervisor and monitors it. A crash is therefore not the supervisor's to handle: a supervisor that gave up on a crash-looping child would end and, being linked to the daemon, take the daemon with it. The table decides instead, one project at a time. A project's state is its ledger, so a crashed actor is rebuilt by starting a new one from the same `Config`: `boot` replays the events, queues a `reopen` row for the router and each session that holds a slot, and performs what was left due. The router pin is applied by `boot` (`Ports.router_pin`), so a restarted actor is pinned as the first one was. A session's seat holds a lookup in the table and not a handle (`projectseam.Finder`), so a resident router or worker reaches the new actor, and a call made while the project is not running is refused as unavailable. The table starts it in a weft task, because the replay can take seconds and the table never waits on an actor, and replaces the handle when the new actor answers. Until then the stale handle stays, so a caller in the gap asks a dead address and is told so at once (the ask monitors it), and no request can start a second writer on the ledger.

A project that crashes more than `Restarts.budget` times (three) within `Restarts.window_ms` (five minutes), or whose restart fails because the ledger will not open or replay, is given up: the table logs `project.actor_given_up` at error level with the project and the reason, drops the handle, and the board reads the project as not running. The next boot, or the next request that starts the project, launches it afresh with an empty history. A worker session that ends while its project's actor is down is not lost either: its `reopen` row either opens it or fails the worker after the usual nine attempts.

A session that ends between `create_scoped` returning and `SessionBound` being recorded is noticed without a further mechanism. `start_session` runs inside one actor turn, so the registry's end bell, which reaches the actor as a `SessionGone` message, waits in the mailbox until the turn has bound the session and marked it live, and then fails the assignment with the bell's reason (`a_session_that_dies_before_it_is_bound_fails_its_assignment_test`).

## Commit, then perform

Every state change takes one path through `commit`, and an outside action is a ledger row before it happens. A crash anywhere leaves either nothing, or an event with its rows still due.

```mermaid
flowchart TD
    Msg["Message to the actor"] --> Commit["commit: engine.apply(state, event)"]
    Commit -- "Error(Refusal)" --> Refused["Refused: nothing written,<br/>the caller is told"]
    Commit -- "Ok(state, effects)" --> Drafts["project_records.drafts"]
    Drafts --> Append["append_with_effects<br/>BEGIN IMMEDIATE"]
    Append -- "write fails, rolled back" --> Kept["WriteFailed: memory keeps the old state"]
    Append -- "committed" --> Memory["memory takes the new state"]
    Memory --> Due["perform_due: up to 8 rounds,<br/>50 rows each"]
    Due --> Perform["perform_row by kind"]
    Perform -- "done" --> Settle["settle: row deleted"]
    Perform -- "not yet" --> Defer["defer: attempts + 1,<br/>due at min(60_000, 1000 * 2^attempts)"]
    Perform -- "attempts spent" --> GiveUp["commit the event that gives up,<br/>then settle"]
    Perform -- "long job" --> Task["in_task: weft task,<br/>row deferred past its deadline"]
    Task -- "answer message" --> Settle
    Task -- "killed with the actor" --> Due
```

The row's key makes a repeat harmless. `start` carries `request_key`, `project:<project>:<ticket>:<seq>`, so a repeated start finds the same reservation, registration and session. A delivery's receipt is `trigger:session`, and a pull request is looked up by branch before one is created. A task killed with the actor leaves its row, so the next boot performs it again.

| Kind | Performer | Gives up |
| --- | --- | --- |
| `start` | `start_worker` | 5 attempts, then `WorkerFailed` with the failure's text |
| `deliver` | `deliver_to_worker` | 9 attempts, the same as `reopen`, then `InputFailed` and stage `person/delivery`. A row whose assignment has no session stays due while the assignment is pending, and is settled once it failed to start or ended |
| `recover` | `recover_worker` | 9 attempts, then settled: the `reopen` row owns the ticket |
| `reopen` | `reopen_session` | 9 attempts, then `WorkerFailed` with the refusal's text for a worker, a log line for the router |
| `offer` | `offer_to_router` | 10 attempts, then `RouterTurnEnded` |
| `observe` | `observe_head` | 5 attempts |
| `check` | `start_check` | `max_task_attempts` of 3, then a review. With a template, the row is left untouched while the template is not ready |
| `publish` | `start_publish` | 3 failed pushes, or 5 starts of a task that never answers, then a review. A failed push counts two on the row, one for the start and one for the deferral that brings its time forward |
| `github_reply` | `start_reply` | Held at `never_ms` until the owner sends it, then `max_reply_attempts` of 5, after which it is held again |
| `stop` | `stop_worker` | 5 attempts to release the clone, leaving the tree |
| `reply` | none | A reply with no thread to go to. Due at `never_ms`, so it stays a draft on the board. An answer to the owner has no row |

Upserting a row that is still due resets its `attempts` to 0.

## From a trigger to a ticket

Each input is a `Trigger`, and the gate gives it a strength before any model sees it. A person's post arrives through `post_now`, a GitHub item through `poll_settled` and a relayed message through `relay_now`, each as a recorded `TriggerText` and then `TriggerArrived`.

```mermaid
flowchart TD
    Arrive["TriggerArrived: intake.arrive"] --> Known{"id stored?"}
    Known -- "yes" --> Noop["Ok, nothing changes"]
    Known -- "no" --> Own{"actor is the bot?"}
    Own -- "yes" --> OwnMsg["Decided(OwnMessage)"]
    Own -- "no" --> Classify["gate.classify"]
    Classify -- "NotAdmitted" --> Recorded["Decided(RecordedOnly)<br/>noted on the thread, never delivered"]
    Classify -- "Admitted" --> Sub{"a subscribed open ticket takes it?<br/>inferred text: only an inferred ticket"}
    Sub -- "yes" --> Delivered["Decided(Delivered)<br/>Deliver or inbox"]
    Sub -- "no" --> Consider["queue.consider"]
    Consider -- "gate refuses" --> HeldGate["Held(HeldByGate)"]
    Consider -- "attention or ceiling" --> HeldLoad["Held(HeldByAttention, HeldByCeiling)"]
    Consider -- "rate cap, or queue full and inferred" --> Shed["Decided(Shed)"]
    Consider -- "room" --> Offered["Offered: OfferCandidates to the router"]
    Offered --> Route["route.route, route.stop,<br/>route.ignore, route.answer"]
```

| Sender and relation | `gate.classify` | Needs `auto` |
| --- | --- | --- |
| `Owner` | `Explicit` | No |
| `Person`, addressing the agent or following up on a ticket they opened from the same source | `Explicit`, reaches that ticket's worker | No |
| `Person`, not addressing it | `Inferred`, goes to the router | Yes |
| `ListedBot`, `CiFailure` | `Inferred`, not past `max_generation` of 2, goes to the router | Yes |
| `Unlisted`, with a matching rule | `Inferred`, goes to the router | Yes |
| `Unlisted`, no rule | `NotAdmitted(SenderUnlisted)` | |

Inferred text never reaches a worker with wider authority than an inferred Mandate. `intake.takes` gives an inferred trigger to a subscribed ticket only when that ticket's own Mandate is inferred and the gate would accept it. A ticket with an explicit Mandate never takes one, in any mode, so the trigger goes to `queue.consider` and the router like any other inferred candidate. `route.route` enforces the same rule on the router's side: `attach` or `resume` of an inferred trigger onto an explicit ticket is refused with `InferredOntoExplicit`, which changes nothing, and `accept` opens an inferred ticket with its own jail and a person's publish. An explicit trigger is unaffected, so a person following up on their own ticket still reaches its worker. `work.retry` rebuilds the inbox from the origin thread's received entries and keeps only those a worker of that Mandate may take, so a retry on an explicit ticket does not queue an inferred entry either.

The other paths that put thread text in front of a worker were checked and hold the rule without a change. A worker is handed text by `Deliver` effects and by the inbox `schedule.run` emits when a session starts. The effects come from `work.deliver_to`, which only `intake` and `route.hand_over` call, and from `work.answered`, which carries a person's answer. The inbox is filled by `work.open`, `work.deliver_to`, `work.answered` and `work.retry`. The host's recovery note and its check-failure note are the host's own fixed or fenced text and not thread text, and a person's turn typed into a worker is an `Owner` trigger, which is explicit. `project_read` is one of the router's tools and a worker session does not hold it, and the board's thread view is the owner's. One consequence follows from the rule. A CI failure on an explicit ticket's pull request is inferred, so under `auto` it no longer reaches that ticket's worker through the thread and becomes a candidate for the router, which may accept it as a new inferred ticket. The worker still hears of its own failing check from the host's check-failure note.

1. **Offer.** `queue.offer` sends at most `max_offer` (20) candidates, explicit first, when the router is `RouterIdle`, and sets it `RouterBusy`. While any post of the owner's waits, the batch holds only the owner's (`queue.batch`), so no stranger's text is in the turn that answers one. That rule starts at the `OwnerPostsApart` line the host writes once at boot, because a replay makes the batches again and the routings before it came from mixed ones. `offer_to_router` delivers each under a receipt holding the key of its offer row, which is the number of the ledger line that made the offer, so a re-offer wakes the session, also after a person's requeue has started the count of offers again. From the second offer on, the text starts with a line that says the turn ended with the message unsettled and that plain text reached nobody (`project_news.again`), because a model that wrote its answer outside `reply` otherwise writes the same one three times and the owner reads that nobody could decide. A new offer means the turns of the earlier ones have ended, so only the newest offer row speaks: it settles any older one still queued, and a Jev answer for an older one is dropped.
2. **Route.** The router's `route` tool carries a trigger id, a capped title and typed relations, and no free text for a worker. An accept may name an `agent` of `[[project.agent]]`, which the host checks and the `routed` event carries. `route_now` commits each item alone, so a refused item doesn't undo the others. `route.route` refuses a trigger that isn't `Offered`, a reference it doesn't hold, and anything the gate refuses. One post that asks for several pieces of work is opened with the router's `ticket` tool instead (protocol-change/145), as are a message to a worker, a new title and a close. `act_now` writes the router's text as a **note**, a trigger whose source is `router`, with the owner's post copied under it, and commits `RouterOpened`, `RouterWrote`, `RouterRenamed` or `RouterClosed`. `project/direct` holds the limits: a ticket's Mandate comes from the cited post, eight tickets for a post, three notes before the worker reports, and no reopening without a post.
3. **Answer.** A post of the owner's that asks for information is settled by `reply` with the purpose `answer`. `answer_owner` writes the text and `RoutedAnswer` in one append, so a crash between them cannot have the post answered twice. `route.answer` refuses anyone else's message unless a relay's `share` lets the router answer it (Answers to the room, below). No ticket opens, no outbox row is written, and `projects.requeue` takes the post back when work was wanted. The router answers from `project_read`, whose `project` resource gives the name, the description and the agents, and from the code (see [What a router can read](#what-a-router-can-read)). It also reads a ticket's conversation, its diff and the names in a directory (protocol-change/144). For those three `serve_resource` answers a closure that `project_host.read` runs in the tool call's own process, so no file or Git read runs in the actor.
4. **Accept under `observe`.** `gate.acceptance` returns `RecordOnly`, the trigger settles `WouldAccept`, and no ticket opens. These fill the board's "would have done" list, which `would_limit` caps at 50.
5. **End the turn.** A router run that ends after the batch was delivered posts `RouterRunEnded`, and `tick` also ends a turn past `router_turn_ms` (15 minutes). A helper's run ends inside the turn, so `serve.project_run_end` asks the Agency whose run ended (`agency.runs_for`) and says nothing for a helper's, nor for an end that the Agency answered with a message. `queue.turn_ended` returns undecided candidates to the queue, and a candidate offered `max_offers` (3) times settles `Unrouted` for a person.
6. **Wake.** After each event `news.follow` compares where every ticket stood before and after, and keeps the ids of those that came to rest or whose worker asks something new (protocol-change/146). What a person or the router did is not kept. On its tick the host sends one wake for the kept tickets when `news` allows it: the router idle, nothing queued, a minute since the last, under twenty in the hour, fewer than six for a ticket since a person spoke, and no check, head read or publish of the ticket's running. `RouterTold` opens the router's turn as an offer does, and `tell_router` composes the text at delivery with `project_news.notice`, from the source `project`. The rule starts at the `RouterHears` line that the host writes once at boot, because a replay of older lines would otherwise find news in them.
7. **Say.** The router writes to the owner first with `say`. `say_now` writes the `told` record and `RouterSaid` in one append. An update is an entry of the conversation. A question also stands on the board and in the project's count of what needs a person, until the owner's next post.
8. **Propose.** `propose_now` writes a proposed setting that `project_notebook.proposable` lets through. The board shows it with the value in force, and `needing_now` counts it. `settle_proposal_now` applies the owner's approval first and records `ProposalSettled` second, and `waiting_proposals` hides a proposal whose value is already in force, so a crash between the two leaves nothing to rule on twice. `project_notebook` is the pure value behind notes and proposals, and a compaction writes it back as the records it came from.
9. **Schedule.** `work.open` builds the immutable `Mandate`, and `schedule.run` gives a worker slot, with one reserved slot that only a person's demand can take. `start_worker` tells the book the Mandate, cuts or adopts the clone, reserves, binds and calls `manager.create_scoped`. `project_jail.jail_for` then derives the worker's base policy, approval seam and tool ceiling while its session is built.

A worker moves its ticket only by `project_report`. Its session's run-end hook posts `WorkerRunEnded`, and a ticket whose latest report is progress, or that has none, is recorded as blocked, so the router and the board hear of a worker that stopped. The assignment and its session stay, and the worker's next report replaces it. A run that ends in an error runs no run-end hook and is not covered by this.

### What a router can read

A router holds five built-in tools beside its seven project tools and the two that read the project's shared files (`project_standing.router_builtins`): `fs_read` and `grep`, which read, `agent_spawn` and `agent_wait`, which start and join helpers, and `history_search`. `serve.project_shaped` takes them from the session's own registry and leaves everything else out, so there is no `bash`, no `code_mode` and no extension to reach.

- **Where it reads.** `serve.router_sandbox` narrows the owner's policy to the workspace with no network, and keeps the masks and the mounts an operator wrote. `project_approvals` settles a refused read in band, so no approval reaches the owner.
- **Helpers.** A helper is a child strand of the router's session with `fs_read` and `grep`. `agency.Config.withheld` keeps the other five tools from it, by default and when asked for by name. The limits are four at once and one deep, with no other orchestrator. A helper reads the router's own prompt, which says how to tell that you are a helper.
- **Its own history.** `serve.project_history` narrows the session's history seam with `history.of_one_session`, so `history_search` finds the router's own conversation whatever scope it asks for, and never the owner's other sessions in the same workspace. A helper has no `history_search`.
- **Other systems.** A router has no `code_mode`, so an MCP server's tools do not reach it, except the ones that `[[project.lookup]]` names for its project (protocol-change/165). `project_lookup.read_form` reads a tool's schema and refuses one with an argument that could carry any text. The form it reads is what the router is shown and what a call is checked against. The project's ledger pins it (`lookup_seen`, `lookup_accepted`), and a form that changed waits for the owner. A session build reads the pins from the project table, because it can't ask the actor, which may be waiting for that build. `project_host.admit_lookup` counts a run's calls and marks the run as having read somebody else's words, before the server is asked.
- **Its programs.** `run_program` runs a Gleam program in a session of its own, as a run of a routine with no hosts and no agents, and answers with what it reported (protocol-change/173, "The router's programs" below). The tool is not called `code_mode`, because a session runs that one beside its workspace by its name alone.
- **Its notes.** `note` keeps what the owner said that holds for later work (protocol-change/147), and `project_read` of `project` gives the notes back with the three settings the router may propose. `note_now` asks `direct.cited` for the owner's post first, and failing that `asking.heard_from`, which takes a message that a relay brought from a listed sender and that the router was shown (protocol-change/175). The second kind is stored and shown as what that sender said, is bounded apart from the owner's, and can't drop an owner's note. A stranger's message and a GitHub comment are ground for neither. The words are stored beside the router's.
- **An older router.** `serve.renew_router` compares the pinned pack's version with `project_packs.router_version` when the session opens. A router of an earlier build gets this build's tools and loses its pinned prompt in one write (`session.reseat_strand`), and the render that follows pins the new one. The same happens when the pinned prompt doesn't hold the project's current instructions. `project_host.current_router` makes that take effect without a restart: before a batch under changed instructions it stops a resting router's session, and the delivery opens it again. A change of the pinned files' names alone waits for the next open.

`projects.conversation` reads all of this back for the owner (`client/project_conversation`). A post comes from the engine's trigger, its text and its arrival line. The router's replies to the owner, what it wrote with `say`, and each time a ticket comes to need a person or ends, are in `Host.said`, which `moved` and `keep_line` extend for every line that is committed or replayed. `project_conversation.changes` finds the ticket entries by comparing the tickets before and after an event, so no line records them. A compaction deletes the lines, so the snapshot document carries `said`.

An inferred Mandate gets `NetworkOff`, since the broker refuses every allowlist, and approvals are refused with `escalate.none` unless its rule grants them. No worker holds a credential at either strength, and `set_config` takes no key that names a network, an approval route or a sandbox.

## Done means verified

A worker's report says what it did, and nothing a worker sends can produce `Ready`. The host reads the commit from the clone into `host.git`, tests the changed paths, and runs the check itself.

```mermaid
stateDiagram-v2
    [*] --> InProgress
    InProgress --> Ready: CheckFinished(CheckOk(proof)), head and last_checked match
    InProgress --> AwaitingReview: ProtectedPathsTouched, or ReviewRequested
    InProgress --> Published: PersonPublished(by, commit)
    AwaitingReview --> Published: PersonPublished(by, commit)
    Ready --> Ready: PersonPublished at the proof's commit
    Ready --> Published: PersonPublished at another commit
    InProgress --> Published: PublishedUnchecked, no check and a handover that publishes
    AwaitingReview --> InProgress: new_commit
    Ready --> InProgress: new_commit
    Published --> InProgress: new_commit
```

`check_passed` from any state but `InProgress` is an error that `work` maps to `Stale`, and a rejected check changes no readiness. It sets `rejected` and leaves `last_checked` at that commit, so only a new commit or a retry runs the check again. A person's publish of the commit a pass vouches for leaves the ticket `Ready`, so the board still says `passed` and the host publishes it as verified, not as overridden. `PublishBranch` follows a pass on an explicit Mandate, or a person's publish, and the host turns it into a `PublishingOff` review when `[project].publish` is off. A pass on an inferred Mandate makes the ticket `Ready` and asks the host for nothing: `work.vouched` sets the `InferredWork` review reason, and only `PersonPublished` publishes the commit. The host publishes with the owner's credentials, and a worker that a stranger's text steered can commit anything its sandbox reads, so a passing check is not enough to send that commit outward.

```mermaid
flowchart TD
    Report["Reported(Waiting(NoQuestion))"] --> Obs["ObserveHead: observe_head"]
    Obs --> Fetch["project_repo.intake: fetch_commit with fsckObjects<br/>into refs/tickets/ticket/commit"]
    Fetch -- "before the fetch: HEAD unreadable" --> Retry["observe_failed: defer, 5 attempts"]
    Fetch -- "fetch, status or diff fails" --> Declined["NotTaken: ReviewRequested"]
    Fetch -- "0 commits ahead" --> NoCommits["Withheld(NoCommits): review, no check"]
    Fetch -- "dirty clone" --> Dirty["Withheld(UncommittedChanges): review, no check"]
    Fetch -- "Accepted(commit, changed)" --> Scope["protect.scope"]
    Scope -- "ProtectedPathsTouched" --> Review["AwaitingReview, no check runs"]
    Scope -- "ProtectedPathsUntouched" --> Check["RequestCheck: start_check"]
    Check -- "template not ready" --> Wait["row left untouched, ticket check: waiting"]
    Check -- "no check configured" --> NoCheck["NoCheckConfigured review"]
    Check -- "exit 0" --> Pass["CheckRecorded, then CheckOk(host.passed)"]
    Check -- "nonzero" --> Class["failure_cause: test or environment"]
    Class -- "test, live worker, 3 heads or fewer" --> Fail["CheckRejected(WorkerTold), failure_note to the worker"]
    Class -- "environment, or the fourth head, or no worker" --> Person["CheckRejected(PersonNeeded), person/check, no note"]
    Check -- "DidNotFinish twice" --> Unfinished["review"]
    Pass --> Publish["PublishBranch: start_publish"]
```

1. **Intake.** `project_repo.intake` reads the commit id from the clone, fetches exactly that id into `host.git`, and requires `host.git` to report the same id. The diff is `base...commit`, read in `host.git`, with `base` fetched from the owner just now.
2. **Protected paths.** `protected_patterns` joins `[project]` settings, `protect.default_paths` (`Makefile`, `GNUmakefile`, `makefile`, `.github/**`) and every word of the check command that isn't a flag or an assignment. A match sends the ticket to a person and runs no check, so an edit to a named file is decided by a person and not by the check. It does not make the check's commands fixed: `make test` still runs an included `.mk` file, the scripts its recipes call and the worker's own tests, none of which is named. Worker code can run in a check, and what contains it is the check jail: no network, one writable root, and the host files masked.
3. **Check.** `check_tree` builds a new repository under `checks/`, fetches the commit from `host.git`, and runs `bash -o pipefail -c <command>` through `worktrees.check_runner`. The network is off and the tree is its only writable root. The jail masks every project's `host.git`, `ledger.db` and its side files, and not `checks/`, which holds the tree. The tree is removed afterwards whatever happened.
4. **Record.** A pass writes `CheckRecorded` first, because `CheckPassed` names the ledger entry that holds the result.
5. **Publish.** A ticket with an explicit Mandate reaches this step on a pass, and an inferred one only after a person publishes it. `project_publish.publish` runs `git -C host.git push --no-verify` with hooks off and no force, to the URL pinned in `loom-origin-url` when the project was created. It then looks for an open pull request on `project/<ticket>` and creates one only if there's none, so a crash between the two doesn't open a second. The push and `gh` run in the daemon process, outside any jail, and the owner's global Git config applies to them, because that's where the owner's credentials are configured. Only a pinned GitHub URL is published: for any other origin the publish is unavailable and neither the push nor `gh` runs.

   A project with a `[[project.handover]]` table is published by an MCP server's tool instead (protocol-change/170). `project_publish.take_apart` reads the commit as its base, its tree's id and a diff, and `project_handover.publish` sends them in one call, over a client that lives for that call. The server builds the commit again, so no key that can push is on this machine. A failure never falls back to the push above.

6. **Land.** `projects.land` is a way out that needs no remote (protocol-change/143). The owner asks, and `project_repo.land` fetches the ticket's commit from `host.git` into the branch `project/<ticket>` of the owner's own repository. It is never forced, Git refuses a branch that is checked out, and the owner's hooks don't run. It doesn't wait for the check or read `[project].publish`. It is the only code that writes the owner's repository, and the engine knows nothing of it: a `Landed` record in the ledger is what the board shows.

A failed check has two readers, and the engine decides which. The host classifies the failure (`failure_cause`) and hands the engine `CheckRejected(commit, digest, cause)`. The engine keeps a `Rejection` on the ticket with the cause and a `handling`: `WorkerTold` for a test failure while a worker is live and no more than `work.max_failing_heads` (3) different heads have failed in a row, `PersonNeeded` otherwise. The host sends the worker its `failure_note` only on `WorkerTold`, and the note says whether the same check passed on the clean base (a ready template), that it runs offline, and that the environment is not the worker's to mend. A worker's first report ends `WorkerTold`, so a worker that comes back idle at the same commit leaves the ticket at `person/check`. The same commit is not checked again by itself. A person re-runs it with `projects.recheck` after mending the cause, publishes past it, closes or stops.

```mermaid
stateDiagram-v2
    [*] --> InProgress
    InProgress --> Working: CheckRejected(WorkerTold), worker handles it
    InProgress --> PersonCheck: CheckRejected(PersonNeeded)
    Working --> PersonCheck: worker idle at the same commit
    PersonCheck --> InProgress: RecheckRequested, RequestCheck at the head
    PersonCheck --> Published: PersonPublished past the check
    InProgress --> Ready: CheckOk
    PersonCheck --> [*]: close or stop
```

A later report with no head goes through `ObserveHead` again, and a new commit returns readiness to `InProgress`.

## Tickets that change the same files

Two workers can't see each other's clones, so only the host can tell that they rewrite one file (protocol-change/140). On each `Tick` the actor asks `overlap.next` whether the open tickets' latest commits are the ones it last compared. When they aren't, it runs `Ports.compare_heads` in a weft task and keeps the answer in memory.

`project_repo.compare_heads` works only in `host.git`, which holds every commit `intake` accepted. It diffs each commit from where it left `refs/base/head`, pairs the tickets that share a path, and tries each pair's merge with `git merge-tree`, which needs no working tree. It fetches nothing, so it can't contend with an `intake` for the base ref.

- **One comparison at a time.** Commits that arrive while one runs are compared when it ends. A task that dies counts as a failure when its lease of three minutes is over, and a failure is tried again ten minutes after it began.
- **A finding is about two commits.** `overlap.visible` drops it as soon as either ticket ends or its commit moves, without waiting for the next comparison.
- **Nothing acts on it.** It isn't an engine event, isn't in the ledger and reaches no worker. A restart compares again.

A finding comes when a worker stops, because that is when the host takes its commit in. Work in progress isn't compared.

## A ticket's life

A ticket's stage is computed from its facts, never stored, and the board reads only that. An assignment is one binding of a ticket to a session, and a ticket can have several.

```mermaid
stateDiagram-v2
    [*] --> AssignmentPending: schedule.start_assignment, StartSession
    AssignmentPending --> AssignmentRunning: AssignmentLive, or Reported
    AssignmentPending --> Crashed: WorkerFailed
    AssignmentRunning --> Crashed: WorkerFailed, or AssignmentEnded(SessionCrashed)
    AssignmentRunning --> Rested: work.rest, when at_rest
    AssignmentRunning --> Exited: released by end_ticket or withdraw
    AssignmentPending --> Exited: released by end_ticket or withdraw
    Rested --> Exited: released by end_ticket or withdraw
    Crashed --> [*]
    Exited --> [*]
```

`Rested`, `Exited` and `Crashed` are `AssignmentDone(SessionRested)`, `(SessionExited)` and `(SessionCrashed)`. Only pending and running assignments hold a slot. A rested assignment gives its slot back when its work waits for a person and the worker is idle, while its session and clone stay. `rested_session` binds the next assignment to the same session, and `tree_seq` keeps naming the original clone.

`stage.of` takes the first match: `ended/<outcome>`, `person/delivery`, `person/answer`, `person/review`, `person/blocked`, `person/failed`, `person/check`, `queued`, then `idle` or `working`.

| Row | Stage | Condition |
| --- | --- | --- |
| 1 | `ended/<outcome>` | The ticket ended |
| 2 | `person/delivery` | An input failed to reach the worker |
| 3 | `person/answer` | An open question for a person |
| 4 | `person/review` | Awaiting review, or a pull request open on a ready or published ticket, unless a running assignment's worker is at work |
| 5 | `person/blocked`, `person/failed` | The latest report says so and no person has spoken since |
| 6 | `person/check` | The check failed at the head and nobody is handling it: no worker is at work, none was sent back to it, and no session is on its way |
| 7 | `queued` | Never assigned, the assignment is pending, or a session is wanted |
| 8 | `idle` | The latest report is `waiting` and no person has spoken since, or the latest assignment ended |
| 9 | `working` | Otherwise |

A worker is at work when its latest assignment is running and a person has spoken since its latest report, or it has reported nothing or only progress. A resumed assignment starts with no report, so a ticket that was in review reads `working` for as long as the new worker changes the work, and `person/review` again when that worker reports `waiting`. A pending assignment, an ended one and a worker whose latest report is `waiting`, `blocked`, `failed` or `dropped` leave the review row in force, and a question or a failed input still outranks it.

| Event | `outcome` | `authority` | Can resume |
| --- | --- | --- | --- |
| `PersonClosed` | `Closed` | `Granted` | Yes, by a router `resume` |
| `Concluded(Merged)`, `Concluded(Closed)` | `Merged`, `Closed` | `Granted` | Yes |
| `Reported(Dropped)` | `Abandoned` | `Granted` | Yes |
| `PersonStopped`, `RoutedStop` | `StoppedByPerson` | `Withdrawn` | No, never |

All four stop the newest session and free the slot. A resume starts a new assignment. Its clone starts from the ticket's recorded head, fetched from `host.git`, unless the owner's `HEAD` already contains that commit, and a later push then fast-forwards.

A session that ends unreported ends the assignment too. The registry's `on_session_ended` reaches every actor as `SessionGone`, and `session_lost` commits `WorkerFailed` for an assignment that still holds its slot and is bound to that session. It ignores rested workers and sessions the host stopped, and the registry doesn't ring during its own shutdown. The registry rings only for a session that was running: a build that was refused, such as an open that finds the writer lease still held, retires its slot without a ring, because that is the end of an attempt and not of a session.

## The GitHub source

One `[[project.source]]` is read by polling, and each pass runs outside the actor. `tick` calls `poll_when_due`, which runs `project_poller.poll` in a weft task with a `poll_wall_ms` of 300 s, and the answer returns as `PollSettled`.

```mermaid
flowchart TD
    Tick["tick: project_watcher.is_due"] --> Task["start_poll: weft task"]
    Task --> Account["resolve_account: configured, or GET user"]
    Account --> Streams["issues, issues/comments, pulls/comments,<br/>default branch CI, up to 20 watched pulls"]
    Streams -- "403 or 429 with a limit header" --> Limited["Limited(until_ms): later streams skipped"]
    Streams -- "other failure" --> Note["a note, that cursor unchanged"]
    Streams -- "page" --> Decode["project_github.page: total decoders"]
    Decode --> Settled["poll_settled"]
    Limited --> Settled
    Note --> Settled
    Settled --> Arrive["take_arrival: TriggerText, TriggerArrived"]
    Arrive -- "a write fails" --> Stop["fold stops, cursors not stored"]
    Arrive --> Conc["Concluded for merged or closed pulls"]
    Conc --> Cursors["store_cursors: scanner_cursor src:key"]
```

- **Scope.** It reads the repository the pinned URL names and nothing else. Only a GitHub URL names one: `https://github.com/o/n`, `git@github.com:o/n` and `ssh://git@github.com/o/n`, each with an optional `.git`, and with the host in any letter case (`project_publish.repository_of`). A local path, another host, a user, a port or an extra path part names none, and the board's source note says `the project's origin is not a GitHub URL, so its source is not read`. Nothing is polled and no pull request is opened for such an origin, and the push still goes to the pinned URL. GitHub Enterprise hosts aren't recognised. A stream with no cursor stores the present and fetches nothing, so earlier history is never read. The query asks for the oldest `page_size` (100) items since the cursor, and a repeat of an equal timestamp is dropped by the engine's id check.
- **Senders.** A login in `allow` is `Person`, in `bots` is `ListedBot`, and anything else is `Unlisted`. GitHub never produces `Owner`. Addressing needs an exact `@account` token, and the agent's own account is dropped at the poller and again at `intake.arrive`.
- **Text.** The body is stored up to `stored_chars` (32768), delivered up to `inline_chars` (4000) with a pointer to `project_read`, and delivered under `TriggerOrigin`, whose fence the body can't close.
- **Back-off.** `limit_until` honours `retry-after`, then `x-ratelimit-reset`, clamped by `longest_wait_ms`. A remaining allowance at or below `low_remaining` (5) defers the next pass, and a broken pass doubles the wait up to `longest_backoff_ms` (one hour).
- **Conditional requests.** The three conversation streams and the check-run reads (the default branch's and each watched pull request's head) send the `ETag` of their last page as `If-None-Match`, through `get_conditional`, and a 304 is `Unchanged`: nothing is read, the cursor stays, and GitHub does not count the call against the rate limit. The repository description and a pull request's state are not conditional, because the pass needs their bodies (the default branch's name, the head). The `ETag` is durable, stored as a cursor named `etag:<stream key>` (`src:etag:...` in the ledger) beside its stream's cursor and in the same batch, which `poll_settled` writes only after every trigger of the pass was taken. That ordering is the reason: a 304 can only follow a page whose triggers the engine already has, whereas an in-memory `ETag` would be lost at each restart and cost one full pass per stream, and one kept apart from the cursor could outlive a failed write. Only the opaque part between the quotes is stored, because GitHub's tags are 64 hex digits inside `W/"..."` (68 bytes) and a ledger cursor holds 64; the header is rebuilt in the weak form, which `If-None-Match` compares weakly anyway. A stored value that is not 1 to 64 bytes of visible ASCII without a quote (`plain_etag`) is never sent, and a 304 to a request that carried none is a failure. A stale or mismatched `ETag` only gets a full page. `gh` is run with `--include`, so the 304 is read from the status line whatever the exit status. aegis's `gh` package makes the same choice (`-H "If-None-Match: ..."` through `gh api -i`, 304 as `NotModified`), and nothing was shared with it.
- **Load.** `queue_limit` (100) and `attention_limit` (5) bound a source, and `actor_cap` (20 per hour) bounds one actor. Shed work counts on the board, and an explicit trigger is never shed.
- **Replies.** A reply on a GitHub thread becomes a `github_reply` row that is held for the owner (protocol-change/142), because the router has read the project's code. The board's `held` lists the rows at `never_ms`, and `projects.settle_reply` makes one due or drops it. The terminal's project page (`w`) and the web project page show each whole with the two rulings. A project whose `github_replies` is `allowed` writes the row due at once when its sender is a person on the allow list in force (`goes_unread`), and holds the rest. Sending is refused while publishing is off. `reply_body` replaces `@ < > #` and strips invisible characters, and a marker in the comment makes a repeated row post once.
- **Retention.** `compact_now` runs at most daily after at least `min_events` (200) events. `snapshot.retire` drops ended tickets and settled triggers older than 30 days that nothing remaining names, keeping each dropped trigger's decision up to `max_gone` (20000), and never drops a labelled trigger. An ended ticket older than that can't be resumed.

## Relays

A relay is a program outside the daemon that brings messages from a room where several people or agents write, and names the writer of each (protocol-change/156). The daemon polls nothing for it. `projects.relay` reaches `project_host.relay`, and `relay_now` does the rest in the actor:

```mermaid
flowchart TD
    Cmd["projects.relay: owner or member"] --> Auth{"project_relay.authorized:<br/>owner, or the table's principal"}
    Auth -- "a member it doesn't name" --> No["forbidden, whatever exists"]
    Auth -- "yes, and a checker is set" --> Ask["project_checker.ask, in the caller's process"]
    Ask -- "0 or 3" --> Read
    Ask -- "anything else" --> Again
    Auth -- "yes" --> Read["project_relay.arrival: names checked,<br/>class from allow and bots"]
    Read -- "not plain" --> Bad["bad_request, in words"]
    Read -- "ok" --> Known{"id in the engine,<br/>or kept by retention?"}
    Known -- "yes" --> Rep["repeated, nothing written"]
    Known -- "no" --> Arrive["take_arrival: TriggerText, TriggerArrived"]
    Arrive -- "written" --> Posted["answered"]
    Arrive -- "a write fails" --> Again["unavailable: the relay sends it again"]
```

- **Trust.** The daemon believes the relay about the name, the thread and whether the agent was addressed. `class_of` gives the name its class from the owner's lists, and no path gives it `Owner`. So a relay that lies speaks as somebody on its own lists.
- **A checked name.** With `checker` in the table that is no longer enough (protocol-change/163). `project_host.relay` asks the actor for the check (`RelayCheck`), runs the owner's program in its own process, and brings the `Standing` back with the message. `project_relay.writer` believes only an answer from the command the table has at that moment. A name that is not shown is kept with `?` before it, so every later look at the lists finds a stranger.
- **Scope.** `rebuilt` cuts the configuration down to the relays of the project's workspace before anything else reads it (`project_sources.for_workspace`). Ids and threads are `r~<source>~<id>`, which no other source writes, so a relay can't take a post's id or reach a ticket through a GitHub thread.
- **A name belongs to its source.** `state.same_sender` compares the source with the name wherever the engine asks whose ticket it is. A ticket from a room follows its pull request's GitHub thread, where the same name may be someone else's.
- **Text.** Stored, cut and fenced as GitHub's is. `delivered_text` knows a relayed body by its trigger's id, so it stays cut after its relay has left the configuration.
- **Repeats.** The relay sends until it is answered. The write comes before the answer, so a message the actor died on is either not there, and taken when it comes again, or there, and `repeated`. The project simulation kills the actor inside a delivery and requires each message once, under its writer's name.

### Answers to the room

With a relay's `share` the router may answer its listed senders and not the owner alone (protocol-change/158). `project/asking` holds the rule, and `route.answer`, `queue.consider` and `intake` read it. A run that has read somebody else's message sets no reminder unless a message of the owner's is on offer too (`asking.may_begin`, protocol-change/159). The host keeps whose messages the run has read until the run ends, because the text stays in front of the router after the batch settles.

```mermaid
flowchart TD
    Mark["project_relay.answers_to: share set,<br/>sender listed, message addressed"] --> In["inputs.answers, stored with the trigger"]
    In --> Queue{"gate refuses it as work,<br/>and the thread had its answers?"}
    Queue -- "yes" --> Held["held: answers"]
    Queue -- "no" --> Offer["offered to the router"]
    Offer --> Host{"may_be_told: does the table<br/>still allow it?"}
    Host -- "no" --> Refused["refused, still on the table"]
    Host -- "yes" --> Engine{"asking.may_answer"}
    Engine -- "AnsweredEnough" --> Refused
    Engine -- "ok" --> Line["ReplyQueued, a ruling if replies = allowed,<br/>RoutedAnswer: one append"]
```

- **Reading along.** With a relay's `overheard = "read"` (protocol-change/175), a listed person's unaddressed message is marked `Overheard`, or `OverheardMayAnswer` with a `share`. `queue.consider` offers it without a rule, the host heads it with a line that says nobody said it to the agent, and `queue.turn_ended` settles it as ignored when the router said nothing. Its strength is what it was before, so the gate admits no work by it. A follow-up on the sender's own ticket is explicit and is not treated so.
- **No authority.** The gate does not read `answers`. An agent's question is offered without a rule, and `route.authorize` still refuses to make work of it.
- **The loop ends.** `room_left` counts the agents' messages answered in a thread since a person's last one, and stops at `max_unattended`. The count is a function of the thread, so a replay finds the same.
- **A later answer.** `answer_settled` takes one for a message off the table only while a post of the owner's is on it. A message that became work is the exception (protocol-change/171): a wake about its ticket opens it to one answer, which `news.report` counts in `news.reported` and the wake's text offers by id. The newest message of each thread is the one, and it stays the ticket's.
- **Threads of tickets.** `follow_or_route` sends a message that may be answered to the router and not to the ticket's worker, which can't reply.
- **Jev.** `candidates_under` leaves such a message out, so the router decides it.
- **Checks.** `machine_test` runs the engine's rules over random events and over a script of agents that only ask. The project simulation asks from a room whose `share` comes and goes with each restart, and requires each answer to have its words in the ledger, a listed asker, and a table that allowed it.

### The way back

The daemon can't post in a room it does not know, so the relay reads what there is to post (protocol-change/157). `client/project_relay_outbox` is that outbox as a value, folded from the ledger's lines like the conversation.

```mermaid
flowchart TD
    Event["an engine event"] --> Follow["follow: states before and after compared"]
    Follow --> Item["item under the id line-place"]
    Reply["the router's reply"] --> Draft["replied: a draft on the board"]
    Draft -- "settle_reply send, or replies = allowed" --> Settled["RelayReplySettled"]
    Draft -- "settle_reply discard" --> Gone["dropped"]
    Settled --> Item
    Item --> Page["projects.relay_outbox: what is after the cursor"]
    Page -- "the relay stores it and asks after its last id" --> Read["RelayRead: forgotten"]
    Page -- "the relay dies first" --> Page
```

- **Order.** An id is the ledger line that made the item and a place in it. A reply has none until it is released, so one the owner sends a day late comes after whatever the relay had read by then.
- **Crashes.** An item is there exactly when its line is. The cursor a relay sends is also its receipt, and the relay's own copy is what keeps it from posting twice. The project's `RelayRead` only lets it forget.
- **Progress.** `follow` compares where each relayed message stood with where it stands: undecided, declined, answered, or on a ticket that is open or over. An answer makes no step until the owner has ruled on it: `settled` then writes `answered` behind the reply, or `declined` if it was discarded. It reports messages said to the agent, and those that opened a ticket.
- **The owner's hold.** A draft is in the board's `held` beside the GitHub replies, and `rule_on_reply` sends its key to the outbox. A reply that need not wait is written with its ruling in one append, so a replay never asks what the setting was.
- **Compaction.** The snapshot document carries the unread items and the drafts, thirty days and 1000 of each at most.
- **Checks.** The project simulation runs a relay that loses pages and an owner who rules late, with the actor dying between any two commits and the relay's setting changing at each restart. In the end the relay has stored each released reply once, in order, and the steps of each message say where the engine has it.

### What the router starts

A third kind of item is about no message (protocol-change/160): a thread the router opens, or a hand-off to one agent. `client/project_starts` is the list of them as a value, held in the outbox and folded from the same lines.

| Stage | How it is reached | What may follow |
|---|---|---|
| `Held` | the router's `start` under `starts = "held"` | `Sent` or `Dropped`, by the owner |
| `Sent` | the owner's ruling, or the one written with it under `allowed` or `open` | any report |
| `Posted`, `Accepted` | the relay's `projects.relay_outcome` | a later report |
| `Over` | a report of its end, or that it was not posted | the router is told, once |

- **On whose word.** `start_now` asks `asking.may_begin`, as `remind` does, so nobody in the room can have the router write to a third. Under `starts = "open"` (protocol-change/168) a run that fails that test asks `project_starts.open_to_others`, which lets a thread for a listed name or a hand-off through while the relay has had fewer than `max_open_a_day` (20) in 24 hours, and never a team.
- **Reports.** A relay reports at least once, and `moved` counts only what goes forward, so a repeat or a late report writes nothing. The words are closed.
- **Answers.** A delivery that names the start, from the one it was meant for, counts as addressed. `StartHeard` links the two, and the message's card and first line say so.
- **Checks.** The simulation has the router start things under a table that changes with every restart, and the relay report twice and out of order while the actor dies. What the relay stored is what was let go, reports only go forward, and each end is told once.

### A team that the owner signed for

A project's agent can ask for up to eight more (protocol-change/166). Asking is a fourth thing the router's `start` can do, and goes the way of a thread. What comes back is a list with the owner's signature, which the relay brings with `projects.bring_team`.

```mermaid
flowchart LR
  R[router: start team] --> H[board: held]
  H --> O[relay_outbox: post, purpose team]
  O --> S[the owner signs in the room]
  S --> B[projects.bring_team]
  B --> C[checker: exit 0]
  C --> T[project_teams: the record]
  T --> M[a project for each member]
```

| Module | What it holds |
|---|---|
| `client/project_team` | the team as a value: what may be taken, what is next, who may run, and the file |
| `client/daemon/project_teams` | the one process that writes a team's file and does what is next, one step at a time |
| `client/daemon/project_start` | what a step does: a clone, a project, the first message, and the end of all three |

- **The record comes first.** A team is `<state>/relay-teams/<id>.json`. It is written before a step and behind it. A step finds what an earlier try left, so a daemon that died in the middle does it again and makes nothing twice. A file that can't be read stops everything about its team.
- **An end wins.** Both words are messages to the one process. One for a team it never had is written down as well, so the order in which they arrive changes nothing.
- **Nothing starts a member again.** A member's workspace has the team's id and the member's place in its last folder. `ensure_running` and `Reach.may_run` read them there and ask the record before any actor starts.
- **A forced end.** `project_host.end` stops each ticket that holds a slot and then the actor, in one turn. `put_down` archives the row and stops every session of the catalogue's list.
- **Limits.** `sqlite.usage_at` reads what a session has used from its own row, without a lease. Each round adds them up for every member.
- **Checks.** `project_team_test` runs 2000 generated histories, in which steps fail and the daemon dies between a step and its record. `project_teams_test` has the process over real files. `project_daemon_test` has a real daemon make a team in the sandbox, end it with a worker in the middle of a turn, and start again without it.

## Code routines

A reminder repeats a prompt. A routine repeats a program the owner approved, with no model (protocol-change/161). It pays for a model only when it starts an agent or asks a question with `cap/infer`, which one permission covers, or when it has something to tell the router.

```mermaid
flowchart LR
    Owner["owner<br/>create, approve, drop"] --> List["project_routines<br/>the list and its rules"]
    Router["router<br/>proposes, withdraws"] --> List
    List -- "due, and nothing in the way" --> Start["RoutineStarted<br/>in the ledger"]
    Start --> Session["the routine's session"]
    Session --> Script["routine_script<br/>one code_mode call, then an end"]
    Script --> Jail["vet, build, jail"]
    Jail --> Ended["RoutineEnded"]
    Ended -- "it said something" --> Told["RoutineTold, then<br/>the router wakes"]
    Ended -- "quiet" --> List
```

- **The list.** `client/project_routines` is the list as a value, folded from six host records, and every rule about it. `Program` is opaque and nothing changes one, so what runs is what was read. `Waiting` becomes `Active` on the owner's word and `Stopped` after five failures in a row.
- **No model.** `client/routine_script.over` wraps the session's provider and answers requests that name the identity `loom/routine`. It reads where the run stands from the conversation alone, so a session that comes back after a crash goes on from the same step. Requests that name any other model, which only an agent's strand makes, go to the provider.
- **The session.** Its standing is `Routine`. `project_standing.routine_tools` is its ceiling, `serve.routine_sandbox` lets it write to `<state>/projects/<p>/routines/<id>` and read the project's folder, and its network is the approved hosts or nothing. It does no side work, such as titles and summaries, and the actor stops it when no run goes.
- **`run.json`.** The daemon writes it beside the directory and renames it in, because the directory belongs to a program that could have left a link in its place.
- **On another machine.** With `local_work = "refused"` the session is at `workers_on`, in one worktree that it keeps from run to run (protocol-change/172). `project_start.run_routine_elsewhere` opens it, `project_remote.renew` brings the tree to the commit the owner's checkout is at and leaves the files the program added, and the run's message carries `run.json`, which `routine_script` saves with an `fs_write` call before the `code_mode` one. It has no network there, so `project_host.routine_fits` refuses a program that names hosts. The place is the one of the first run.
- **On whose word.** `propose_routine` asks `asking.may_begin`, as `remind` does. What a routine says counts as somebody else's words in the router's run.
- **Checks.** `project_routines_test` runs random orders of the rules and replays them, `project_routine_host_test` drives the real actor, and `a_routine_runs_an_approved_program_without_a_model_test` runs three real programs in real jails and counts the requests a model gets.

### The router's programs

`run_program` (protocol-change/173) reuses a routine's session for a program that nobody approved and that runs once. `client/project_program` is the one place they run in, as a value: `Opening`, `Running`, then `Closing` until the session is stopped, and the next one waits for that. `project_host.start_program` tells the book the program under the id `program`, stops what may be left of an earlier session and starts a run numbered by the time, at `routine_place`. `routine_script.end_of` reads the whole of what the call showed, `RoutineFinished` carries it, and `program_ended` answers the tool call that waited. `mind_program` gives up a run that is late or whose caller is gone, which is what stopping the router's turn leaves. Nothing of it is in the ledger.

## Modes and the verdict

A rule's mode decides what inferred work may do, and only a current live pass lets a rule reach `auto`. Explicit work reads none of this.

```mermaid
stateDiagram-v2
    [*] --> Off: no ModeSet recorded
    Off --> Observe: ModeSet
    Observe --> Off: ModeSet
    Observe --> Auto: ModeSet, verdict_of is VerdictCurrent
    Off --> Auto: ModeSet, verdict_of is VerdictCurrent
    Auto --> Observe: demote_stale, on VerdictRecorded, RouterPinSet, PolicyVersionSet
    Auto --> Off: ModeSet
    Auto --> Observe: ModeSet
```

`Limited` is the fourth mode (protocol-change/169). It can be set from any other and back, needs no verdict, and nothing demotes it. `state.pair` counts the pair's inferred triggers of the 24 hours before this one that were accepted, attached, resumed or delivered, and at `gate.max_limited_a_day` (5) `gate.acceptance` refuses with `EnoughToday`. The rule must name its senders in `from`. The work stays inferred, so it is published only by a person, and its worker gets no approvals and no network. The tickets it opens have an allowance (`gate.allowance`): `project_host.weigh_when_due` reads every ten seconds what their sessions used and stops the workers of one that is past 3,000,000 tokens (a cached one counts a tenth, `gate.charged`) or an hour, and `start_worker` and `deliver_to_worker` ask the same question first.

`verdict_of` is `VerdictCurrent` only for a pass with `Covers.lane == Live` whose pin equals the policy version, prompt revision and model in force. A rule configured as `auto` starts in `observe` unless that already holds. `standing.of` turns this into the words on the board: `Unmeasured`, `Failing`, `Stale`, `ReplayOnly` or `Current`.

A verdict needs `needed_labels` (30) triggers labelled by the owner, through `projects.label`. `tape.record` then captures each trigger with the thread as it stood at that trigger, and `judge.judge` builds `evalstat` rows in which a trial passes when the decision matches the label.

| Lane | Candidate | Claim | Unlocks `auto` |
| --- | --- | --- | --- |
| `Replay` | The current gate, serving the router's recorded answers back | The same inputs give these decisions | No: an unchanged gate agrees with its own recording whatever the labels say |
| `Live` | A scratch session, `live_trials` (3) per trigger | How that router judged these triggers, to the bound the finding carries | Yes |

```mermaid
flowchart TD
    Start["projects.verdict lane live"] --> Count{"30 labels?"}
    Count -- "no" --> Refuse["refused in words"]
    Count -- "yes" --> Going{"a run Going for this rule?"}
    Going -- "yes" --> Refuse
    Going -- "no" --> Run["begin_live: weft task, replies state running"]
    Run --> Measure["project_judge.measure: 4 at a time, wall 1_200_000 ms"]
    Measure --> Trial["project_judge_session.trial: route tool only,<br/>custodian holds the session"]
    Trial -- "a trial fails" --> Cancel["CancelSiblings"]
    Trial -- "each ends" --> Progress["VerdictProgress: run row on the board"]
    Measure -- "wall limit" --> Over["Over(incomplete): nothing recorded"]
    Cancel --> Over
    Measure -- "samples" --> Conclude{"engine pin equals plan.pin?"}
    Conclude -- "no" --> Over
    Conclude -- "yes" --> Record["VerdictRecorded, lane Live"]
```

`judge.outcome_of` passes when the instrument's verdict is neither `Harmed` nor `Incomplete`, the interval's lower bound stays within `max_bound_points` (30), and agreement with the labels reaches `min_agreement_points` (75), taken among the triggers labelled accept and among those labelled reject, whichever is lower. The bound rules out a large drop against the recording, and the floor rules out a router that was already wrong on both arms, or that declines everything when most labels are rejects. A label set with no accept or no reject is refused before the run (`judge.check_labels`), with words naming the missing kind. A pass doesn't show parity with the recording.

With `router = "jev"` asked of `projects.verdict`, the candidate is `project_jev_judge.judge`: each trial asks Jev first, under one of three rotations of the ticket order, and hands the trial to the router's own decider when Jev abstains or the service fails. `judge.judge` gates that composed decider. `project/jev_verdict` reports what only a decider that can abstain needs reported and gates nothing: how the trials ended (the service-health bar counts only `unavailable` and `invalid`), coverage and agreement at each attach bar from the recorded answers, and agreement with what the router recorded, with the disagreements listed. The tickets are the ones at run time. The run announces the Jev form of the router pin with the model Jev reported, so the verdict is recorded under it, and it is live only. It is recorded only on a daemon that routes with Jev: on one that routes with the model it is reported as `measured` and records nothing, and a model verdict on a Jev daemon is refused, so no verdict is ever recorded under the pin of a decider it did not measure.

The scratch session's `route` tool has the router's schema, and its executor records the items and applies nothing, so a run writes no routing, ticket or assignment. Each trial's session is held by a custodian actor that closes it when the run cancels or the trial process goes down. A restart forgets a running run, since `runs` lives in memory, and starts nothing.

## Git layout

A worker's clone is under the state root, not a linked worktree, because a linked worktree would give it write access to the owner's `.git`. A project with a `setup` command has a template, and every clone and check tree is a copy of it.

| Path under `<state>/projects/<id>` | Written by | Read by |
| --- | --- | --- |
| `ledger.db` | The project actor | Masked from worker sessions |
| `host.git` | Jailed Git run by host code, for `refresh_base` and `fetch_commit` | Jailed Git, and the push outside the jail. Masked from worker sessions |
| `host.git/loom-origin-url` | The daemon, once, from the owner's checkout | The daemon |
| `template` | Jailed `setup` and check, then renamed into place by the daemon. Built under `.template.making`, with the replaced one waiting in `.template.old` for a moment | The daemon, which copies it. Masked from sessions and checks like `host.git` |
| `tickets/<name>` | The worker. The daemon on release | Its worker, and other workers, which can read it and not write it |
| `checks/chk-<ticket>-<hex>` | Jailed Git, then the check. The daemon deletes it | The check |

`project_repo.clone_from` builds under `tickets/.<name>.making` and renames, so the final name exists only for a whole clone, and a clone on disk is adopted and never replaced. With a warm seed the clone is a copy of the template (`git-cow copy`, or `cp -RPp` when no binary is found or it fails for a reason other than refusing the template, which is an error), then a fetch of the commit from `host.git` and `git checkout -b`, which leaves the template's ignored files in place. A copy's `.git/config` holds only what `git init` wrote: no remote, URL or credential helper. `FromOwner` clones the owner's checkout with `--no-hardlinks` and removes `origin`. `FromCommit` runs `git init --template=` and fetches one commit from `host.git` by path, so nothing in its config names `host.git`. `release` removes a clone only when `status` is clean and every ref's commit is in `host.git`, and otherwise records `TreeKept`.

## Workers on another machine

`workers_on` puts a project's workers on an executor or in a pool of them (protocol-change/149). The session's model loop, conversation and approvals stay in this daemon, and its tools run in a worktree the executor made. `client/project_place` is the setting's three forms. `client/project_remote` is the two crossings, over the bundles of protocol-change/107. A session elsewhere is registered with the `SessionOnly` memory domain, because it names a workspace and has no path here.

`[project] local_work = "refused"` (protocol-change/167) keeps project work off this machine. `project_start.seat` refuses the session of a worker or a routine here, which is the check that no other path can miss. `project_host` refuses earlier where it can say why: the `ticket` tool's `runs: here`, a held `check`, `setup` or `workers_on = here`, and a worker whose place is this machine, which is failed at once and not tried again. A `check` or `setup` already in a ledger is masked by `in_force`.

```mermaid
sequenceDiagram
    participant Host as project_host
    participant Task as task
    participant Exec as executor
    Host->>Task: start_session (place)
    Task->>Task: cut the clone here
    Task->>Exec: open the session
    Task->>Exec: put: the clone's history, then check it out
    Task->>Host: StartSettled(session)
    Note over Host,Exec: the worker works and rests
    Host->>Task: observe_head (session)
    Task->>Exec: bring: commits on top of the start
    Task->>Task: move the clone's HEAD, then the usual intake
    Task->>Host: HeadSettled(intake)
```

The clone under `tickets/` is still cut and no session works in it. Its branch stays at the commit the worker was given, and `HEAD` is detached at the newest commit brought back, so everything after intake reads the same path for either kind of worker. Where a session runs is read from its registration (`Ports.place_of`), because the setting may have changed since.

A ticket whose worker is elsewhere says so (`runs_on`) on the board, in the web ticket and in the terminal.

Both crossings run in a task of fifteen minutes and are safe to repeat. `elsewhere_failed` tries a row ten times over about eight minutes and then fails the worker with the reason. A worker started by somebody other than the owner has no network there either, because its seat's limit travels with the attach (protocol-change/148).

## The template

A check runs worker-authored code with the network off, and a real repository's build needs its dependencies first. The template is where the two meet. The host cuts a clean checkout of the recorded base commit from `host.git`, runs `[project].setup` in it with the network on, runs `check` once on it with the network off to show the clean base passes, and only then renames it to `<state>/projects/<id>/template`. `setup` never runs on anything a worker wrote. A project without `setup` has no template and keeps the behaviour of the sections above.

```mermaid
stateDiagram-v2
    [*] --> Unmanaged: no setup command
    [*] --> Preparing: setup command, first build queued
    Preparing --> Ready: Built, TemplateBuilt recorded
    Preparing --> Broken: Failed, TemplateFailed recorded
    Broken --> Preparing: retry setup, or the next look
    Ready --> Ready: look at the base, Unchanged
    Ready --> Rebuilding: base moved, or retry setup
    Rebuilding --> Ready: Built, swapped in
    Rebuilding --> Stale: Failed, the last good template stays
    Stale --> Rebuilding: retry setup, or the next look
    Ready --> Preparing: the setup or check command changed
```

`Rebuilding` and `Stale` are the `upkeep` of a `Ready` state. `Broken` has two faces for a person: `failed` when `setup` failed (or the host could not cut the tree), and `base_check_red` when `check` failed on the clean base. A person reads them on the board's sources list, in a row whose `source` is `setup`, with the sentence that names the project's setup and not any ticket, and the last 4000 characters of the output. `template_state` holds the states and the moves; the actor holds one value and persists two records.

```mermaid
flowchart TD
    Row["template row, key build"] --> Start["start_template: weft task"]
    Start --> Base["base_commit: fetch the owner's HEAD"]
    Base -- "equals the ready commit" --> Same["Unchanged"]
    Base -- "moved, or no template" --> Cut["cut_template_tree under .template.making"]
    Cut --> Setup["run_setup: network on, HOME in the tree"]
    Setup -- "nonzero" --> Fail["Failed(Setup)"]
    Setup --> Check["run_check: network off"]
    Check -- "nonzero" --> Red["Failed(BaseCheck)"]
    Check --> Seal["sound_template, exclude_untracked"]
    Seal --> Probe["probe_copy: git-cow copy to a scratch name, removed"]
    Probe -- "exit 2, the copier refuses the tree" --> Refused["Failed(Setup), last good template stays"]
    Probe --> Swap["swap_template: two renames"]
    Swap --> Built["Built(commit)"]
```

A `start` row for a new session is left untouched while the state is `Preparing` or `Broken`: it is neither settled nor deferred, so its attempts do not count and the ticket stays `queued`. A restart replays the two records and queues the build row again when no template is ready. The build removes `.template.making` before it cuts, so a half-built tree is never the template, and `restore_interrupted_swap` puts back a template that a swap left under its waiting name. The base is looked at every ten minutes (`template_look_ms`) and rebuilt only if it moved. A person retries with `projects.retry` and the ticket name `setup`.

`setup` and `check` see the daemon's own `PATH`, read once when the machine is read (`executor_plane.Machine.check_path`). `erlexec` starts the VM with the running ERTS `bin` and the release root `bin` first on that `PATH`, so a release's bundled `erl`, `escript` and `gleam` resolve there and the check names no toolchain directory of its own. Their jails are the check's: the host readable with the state-root, credential and project-file masks, one writable root, and `HOME` at `<tree>/.loom-check-home` with `TMPDIR` under it. The host makes both directories in the sandbox before a command runs (`worktrees.prepare_home`), because the jail leaves `/tmp` unwritable and Go fails there. A setup's limits are lifted (`worktree_git.setup_runner`): the base leaves the wall to the caller's timeout, and memory and processes are 8 GiB and 4096.

## Settings

`[project]` is the daemon's default. A project holds its own `check`, `setup`, `publish`, `max_workers`, `protected_paths`, `github`, `github_allow`, `presets`, `github_replies` and `workers_on` in its ledger, and the value in force is the project's own, else the file's, else the built-in default. `client/project_overrides` is the pure part: the ten keys, `parse` (which calls the same functions `client/project_settings` validates the file with), the precedence, and `source_of`. `project_host` holds the rest, in four fields of `Host`: `file_values` (what the file gave at boot), `held` (what the project holds), `changed` (who and when, by key) and `revision`. `config.policy` (its `sources` too, through `sources_in_force`) and the engine's `max_workers` are always the values in force, recomputed by `in_force` whenever a `SettingChanged` record is folded, whether that is at replay or at a write.

```mermaid
flowchart TD
    Cmd["projects.set_settings<br/>owner, per request"] --> Parse["project_overrides.parse<br/>the file's rules, the file's words"]
    Parse --> Rev{"revision echoed<br/>equals the project's?"}
    Rev -- "no" --> Conflict["conflict, nothing written"]
    Rev -- "yes" --> Pub{"publish off to pull_request?"}
    Pub -- "publish_to is not the remote's URL" --> Refuse["bad_request, states the URL, the whole write refused"]
    Pub -- "named, or not turned on" --> Rec["one SettingChanged record per key that moves"]
    Rec --> Fold["keep_record: hold_setting, in_force"]
    Fold --> Digest{"template digest<br/>of setup + check moved?"}
    Digest -- "no" --> Done["reply the settings in force"]
    Digest -- "yes, no build running" --> Ask["Preparing, ask_for_build"]
    Digest -- "yes, a build is running" --> Mark["Preparing, the stale answer re-asks"]
    Ask --> Done
    Mark --> Done
```

| Question | Answer |
| --- | --- |
| Where is a setting stored? | A `{"host":"setting","key","values","by","at_ms"}` line in the project's ledger. No schema, catalogue or SQL change: a host record is a JSON line, and retention keeps every one. |
| What does replay do with a line it cannot use? | It depends. A `setting` line whose key this build does not know, or whose value it would now refuse, is skipped: it is history and must not stop a project from starting. A line that does not decode (an unknown `host` word, a `setting` line of the wrong shape) stops the project's boot, so a build that predates the record refuses the ledger. |
| What happens to a build in flight when `setup` changes? | `TemplateSettled` carries the digest the build started with. A different digest is dropped without being recorded, `building` clears, and the build that is wanted is queued. The row is not requeued while one runs, so two builds never share `.template.making`. |
| What does a running worker see? | Nothing. Its session, clone and jail are untouched. A changed `max_workers` changes only how many new workers are scheduled. |
| Who can reach a setting? | The owner, through three commands that `project_command_in_words` checks on every request. The router's project tools are `route`, `project_read`, `reply`, `ticket`, `say`, `note`, `propose_setting`, `remind`, `routine`, `react` and `run_program`, and the built-ins beside them read; a worker's are `project_report`, `project_handback` and `react`. `propose_setting` writes a proposal for `check`, `setup` or `max_workers`, which changes nothing until the owner's `projects.settle_proposal` sends it through `change_settings_now` (protocol-change/147). |
| Why must a publish turn-on name its URL? | So a write that is about something else cannot start sending branches outward. The sentence that refuses it states the URL, and the check is on the whole write. |

`client/project_proposal` is the derive-before-asking half. It reads at most twelve named files in the workspace root, as regular files, not through a link, within 256 KiB (`read`), then `propose` answers from a table that is pure over the files so that it is tested on fixtures. A `Makefile` is read for target names matching `[a-z][a-z0-9_-]{0,31}` in its first 5000 lines, and a `package.json` for script names; every command in a proposal is one of the module's own strings, picked by the presence of an allow-listed name. Repository text is untrusted and never reaches a proposal. `projects.propose` is a read: the owner confirms by sending `projects.set_settings`.

## Storage

One SQLite file per project holds the ledger, and the catalogue holds a project's row and each worker's standing. There are no foreign keys between the two, since they are separate files.

```mermaid
erDiagram
    ledger_event {
        INTEGER seq PK "1 past the newest, never reused"
        INTEGER at_ms
        TEXT event_json "engine event or host record"
    }
    effect_row {
        TEXT kind PK
        TEXT key PK
        TEXT payload_json
        INTEGER attempts
        INTEGER due_ms "indexed by effect_row_due"
    }
    scanner_cursor {
        TEXT session_id PK "or src:stream for a source"
        TEXT entry_id
    }
    ledger_snapshot {
        INTEGER slot PK "always 1"
        INTEGER before_seq
        INTEGER at_ms
        TEXT snapshot_json
    }
    catalogue_projects {
        TEXT project_id PK "p- and 12 hex of the workspace digest"
        TEXT workspace UK
        TEXT router_session UK
        TEXT ledger_path
        TEXT state "active or archived"
        INTEGER created_ms
    }
    catalogue_project_workers {
        TEXT session_id PK
        TEXT project_id FK
        TEXT ticket_id
        INTEGER assignment_seq
    }
    catalogue_project_details {
        TEXT project_id PK
        TEXT name "1 to 256 bytes"
        TEXT description "at most 2048 bytes"
        TEXT instructions "at most 16384 bytes"
        TEXT routing_note "at most 500 bytes"
        INTEGER revision "counts changes, from 1"
    }
    catalogue_project_sessions {
        TEXT session_id PK
        TEXT project_id FK
        INTEGER added_ms
    }
    catalogue_projects ||--o{ catalogue_project_workers : holds
    catalogue_projects ||--o| catalogue_project_details : describes
    catalogue_projects ||--o{ catalogue_project_sessions : gathers
```

`append_with_effects` and `compact_before` each run in one `BEGIN IMMEDIATE` transaction with `synchronous = FULL`, and single-row `settle`, `defer` and `set_cursor` each run as their own. Some pairs are two writes on purpose: `TriggerText` then `TriggerArrived`, and `CheckRecorded` then `CheckFinished`. A crash between them leaves a harmless record, and the same key repeats the rest. `catalogue_project_workers` holds `UNIQUE(project_id, ticket_id, assignment_seq)`. The engine state isn't stored apart from its events, except that `compact_before` writes a snapshot and deletes the events below it, keeping the newest so `seq` never repeats.

## Concurrency

Everything mutable in a project has one owning process, and every other process reaches it by message.

| Process | Owns | Reached by |
| --- | --- | --- |
| Project actor (`project_host`) | Engine state, ledger connection, `Watcher`, `runs`, `replying` | `ask` with a 10 s wait, casts, a `Tick` every `tick_ms` (2 s) |
| `project_book` table | `handles`, `mandates` | Calls with a 2 s wait, casts |
| Registry (`manager`) | Catalogue connection, sessions | `manager.with_catalogue`, run in the registry's turn |
| Check, publish, reply, poll, comparison tasks | A subprocess or an HTTP call | Each answers the actor by message and never touches the ledger |
| `project_scan`, one per worker | Its read position | Sends `HumanTurn`, `ReplayReport`, `ScanCheckpoint` to the actor |
| Live run task and custodians | Trial sessions | Sends `VerdictProgress`, `VerdictMeasured` to the actor |

Three rules follow from the table.

- **The session builder can't call the actor.** The actor waits for a build when it starts or opens a worker, and the builder runs in the registry. So the builder reads the `Mandate` from the book, and the actor tells the book first.
- **A timed-out `ask` says nothing about the outcome.** The caller sees "the project is not answering" after 10 s, and the actor may still commit the request. A dead actor is different: `ask` monitors it, so the call fails at once. A repeat of a post with the same request id replies `Repeated`.
- **A person's message can race a worker's rest.** A report sent by a worker whose assignment already rested is refused as stale, and the scanner creates the next assignment.

## Known gaps

This document rests on four reader summaries against `be5a7b58e`. Its constants were checked by grep, and its flows were spot-checked and not re-derived line by line.

- `project_settings` parses `token_ceiling`, and no reader found a consumer of it. The engine handles `CeilingChanged`, and nothing in the daemon emits it, so the ceiling never engages outside tests.
- A router's `clarify` or `decline` reply to an inferred trigger is posted to that trigger's GitHub thread when the owner sends it. Its text is the router's, which has read the stranger's text, and `reply_body` removes `@ < > #` and invisible characters and nothing else, so it can carry a link. It goes to one thread, under the owner's account. The router can read the repository, so the owner's reading is what keeps code out of it.
- The check runner's policy has `readable_roots ["/"]`, with the state-root masks and each project's `host.git`, `ledger.db` and its SQLite side files masked (`protecting_project_files`). Worker-authored code in a check can still read what is not masked, such as the other clones, and up to 4000 characters of its failing output go back to the worker. Like `protecting_projects`, the mask covers what exists when the check starts.
- `protecting_projects` masks only what exists when a session's policy is built, so a `checks/` directory made later isn't masked for that session.
- `fetch_commit` runs against a worker-writable clone with `host.git` writable to that jailed Git. Whether the clone's repository config can affect `upload-pack` there wasn't verified.
- `release` excludes `.codemode` from its clean test, so a clone with changes only there is removed.
- The live lane asks the router directly and doesn't apply `gate.classify`, so its trials can differ from what `auto` would admit.
- A person stopping a worker session from outside the project fails its ticket.
- The restart note is queued once per assignment, so a second restart of the same assignment reopens its session through the `reopen` row and doesn't tell the worker again.
- One worker whose session had last been attached by a terminal read `worker_failed` after a graceful restart in a live drive. A graceful stop with terminals attached to two workers records no loss in `project_daemon_test`, and no cause is established. A refused build no longer rings, which closes one way a client's open of a project session could have failed an assignment. The control command `sessions.stop`, a page's stop and a session being made shareable each write a `daemon.session_stop` line with the principal, the session and the route (`control`, `page`, `shareable`), so the next occurrence can be attributed to a stop or ruled out. Stops by `top_host`, the session mover and the restart path write no such line.
- A template that `git-cow` refuses (a socket or a link that `setup` left under `.git`, say) is found when the template is built: `probe_copy` copies the sealed tree once, with the copier the project's workers will use, to a scratch name before the swap, and exit 2 fails the build as a setup failure. A development tree with no `git-cow` has no copier to ask, and a plain copy accepts any tree.
- `token_ceiling`, `queue_limit`, `attention_limit`, a relay's whole table, a source's `bots`, `account` and `interval_s`, and rules written in `loom.toml` are daemon-wide and need the file and a restart. Ten keys are held per project: the five settings, `github` (the source on or off, off unless the file has one), `github_allow` (who may start work, the credentials' own login when unset) and `presets` (rules from `client/project_presets`, each starting in `observe` and applying to named classes of sender, so a preset never admits a stranger) and `github_replies` (`held`, the default, or `allowed`, which sends a reply to somebody on the allow list without waiting) and `workers_on` (see [Workers on another machine](#workers-on-another-machine)). The web page sets them through `projects.set_settings`, and its rule controls ask the actor what `projects.set_mode`, `projects.labels`, `projects.label` and `projects.verdict` ask (`ui_projects.governed`), so a refusal of `auto` is the same sentence in both clients.
- Two clients that read the settings and write in the same moment get a `conflict` for the second. A write the ledger takes only in part (a failure after the first record) leaves the earlier records in force and the actor's memory at the state before the write, until the next restart replays them.
- A project whose `setup` is cleared has no template, but the directory a former setup built stays on disk until the project is removed.
- A copy that is reading the old template while a rebuild swaps it in can fail. The ticket's start retries, and a check's `DidNotFinish` is run again once. The window is the two renames of one swap, at most every ten minutes.
- The session policy masks the template only if it exists when the policy is built (`protecting_projects` masks what is on disk), and the swap leaves `template` absent for the time between its two renames. A jailed call that starts in that window is refused with the mask error and the model sees a failed command.
- `setup` has the network and the whole host readable minus the masks, and writes only the template. It runs the repository's scripts, so a malicious base commit can read what the host reads and send it anywhere. The recorded base is the owner's own `HEAD`, which is what makes this the owner's code and not a worker's.
- Build output that the repository does not ignore is written to the template's `.git/info/exclude`, so `git status` in a clone does not report it. A worker file at one of those paths is invisible to the host's clean test (`uncommitted`, `unrecorded_work`).
- A worker's tools and the check see the same `PATH`: the owner's `[tools] path`, then the daemon's, then the system directories (`workspace_policy.tool_environment`, pinned by `project_worker_path_test`). A worker's jail still cannot read a directory the policy masks, and the heuristic below says nothing of that.
- The environment heuristic (`project_host.failure_cause`) reaches only what a check prints in words: status 126 or 127, `command not found` and `executable file not found`. A missing library, a refused network call, a wrong tool version and output in another language read as a test failure and go back to the worker. A test that prints `command not found` for its own reasons goes to a person.
- A re-run (`projects.recheck`) while another client's re-run is in flight starts a second check, and the second verdict is stale. The engine cannot see the host's pending check row.
- A session that ended with `AssignmentEnded` as exited or crashed, with nothing owed, reads `idle`. The host never sends that event (a session that dies is `WorkerFailed`), so the state is reachable only from a ledger written by another producer, and the `stuck` invariant of the model-based test exempts it.
- `git-cow` is built from a pinned commit by `make release` (`scripts/build-git-cow.sh`) and lands at `bin/git-cow`; the ladder looks there first (`install.git_cow`) and then on `PATH`. A release is built with the network, as it already is for the Go module cache.
- A worker on another machine starts without `setup`, its checks still run here, and its repository must fit one bundle (256 MiB). The router itself always runs here.
- A routine on another machine loses a file that its program committed there, because the tree is set to the project's commit again. Files it only wrote stay. An edit to one of the repository's own files stays until the project's next commit. The same holds for the router's programs, which share one such tree.
