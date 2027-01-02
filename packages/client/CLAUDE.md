# A second machine beside a session (protocol-change/150)

`client/also_machine` lets a session that works here also run `bash`, `grep`,
`fs_read`, `fs_write` and `fs_edit` on a configured executor, named by the `on`
argument. `serve.assemble_in` starts its holder for a `Here` home with
`Settings.machines` set and no project seat, adds `on` to those schemas
(`offer`), wraps `plane.run` (`route`), hands the hub `admin` for
`set_config.machine` (owner only) and publishes the holder's close as the
custody part `Machine`. The holder attaches on the first call with
`remote_workspace.Alongside`: its own scope record, no stored authority,
escalations settled. `daemon/main.attachable` fills `Settings.machines` from the
executor roster. Tests: `also_machine_test`.

A session offered one also gets the `request_machine` tool
(protocol-change/153): `attention.request_machine` records an owner ask carrying
`core/attention.MachineRequest`, `attention.settle` writes the attachment cell
(`client/also_cell`, its own module to avoid an import cycle) in the commit that
records a yes, and `attention_door.answer` keeps that yes to the owner.

`serve.second_machine` says which seats are offered one (protocol-change/155): an
ordinary session, the router, and the worker of the owner's own ticket, told apart by
`project_jail.inferred_worker_tools`. `confinement_of` sends `WorkspaceOnly` for the
router, which `executor_plane.confined` turns into no network and a workspace read
scope, and `remote/workspace.within_confinement` checks.

# Host-defined code-mode seam (protocol-change/111)

`client/host_seam` is a seam a host that embeds Loom defines for its sessions:
`HostSeam(imports, withheld, module)`, where `module` is a `HostModule(name,
functions)` and each `HostFunction(tool, output)` is a `tool.Tool` the host also
offers directly. `build` checks it (known imports, a lower-case name that
shadows no shipped `cap/*` module, no tool twice) and generates `cap/<name>`
through `mcp/codegen.generate_host`. `codemode.over_host(config, Some(layer))`
applies it: `seam_allowlist` narrows `cap/*` to the imports and adds the module
and `cap/mcp`, `seam_caps_on` drops withheld and unimported names and adds
`host.<name>`, the surface and source join the extra surfaces and generated
modules, and `surface_router` puts `host_seam.routing` outermost. The arm
refuses a withheld name, and for `host.<name>` decodes `{tool, arguments}`, asks
`tool_gate.holding` for that tool, runs the tool's `run` and renders the outcome
with `mcp.tool_result`.

Remote: `serve.Settings.code_mode_host` is built once in `assemble_in`
(`host_layer_of`); a bad declaration refuses the session. The local plane gets
`over_host`; a remote session's owner side gets `OwnerSide.host`
(`codemode.OwnerHost(layer, clock, holds)`, the Agency's check even on a
workspace-only owner) and the plan gets `McpPlan.host`
(`owner_codemode.host_plan`, `protocol.HostPlan`, version 7). The executor
applies it with `owner_codemode.hosting` (`host_seam.elsewhere`, no tools), and
`cap_placement` makes `host.` owner-bound. `owner_answering` runs
`host_seam.owner_admits` first, refusing any owner-bound code-mode family whose
module the seam excludes, then answers `host.` from the arm under a context of
the call's coordinates. `untrusted_link.from_a_program` refuses a `host.`
callback unless the matching in-flight `run` is `code_mode`. Tests:
`host_seam_test`, `remote/untrusted_host_seam_test` (real link, hand-driven
executor), `untrusted_host_codemode_test` (real executor plane behind the
gateway; needs `make sandbox codemode-seed` and `gleam`).

# Untrusted executors (protocol-change/109)

An `[executors.<name>]` row with `trust = "untrusted"` (`executors.Trust`,
`Untrusted(host, port, pin)`, `node` empty) is reached over a TLS link and never
over distribution. `remote/workspace.candidate` branches on the trust: an
untrusted executor's `Reach` addresses `untrusted_link.name_for(name)` on this node
and its `connect` is `untrusted_link.running`. `daemon/main.start_untrusted` starts
one link per untrusted row (credentials from `[executor_link]`) and, on a daemon
with `[executor_listener]`, the gateway in front of its host; `untrusted_settings`
refuses an untrusted row without `[executor_link]`, and `untrusted_config` refuses
`[executor_listener]` beside `[distribution]`.

- `remote/untrusted_wire` is the frames (`Hello`, `Welcome`, `Request`, `Cancel`,
  `Response`, `Callback`, `Answer`, `Oversized`, `CallEvent`), 078's requests and owner messages without
  their subjects, and the reply kinds. `remote/untrusted_codec` is their total JSON
  codec: `decode_envelope` first, then the body against the kind the receiver
  expects. Its lossy encodings are listed in its module doc.
- `remote/untrusted_bridge` translates at both ends: `outbound`, `deliver`,
  `refuse`, `owner_answer` and `refused_answer` on the orchestrator; `ask_host`,
  `callback_of`, `answer_owner` and `fail_owner` on the executor.
- `remote/untrusted_link` is a `weft/state_machine` (`Idle`, `Dialing`,
  `Greeting`, `Open`, `Resting`). It keeps outstanding requests with their bytes
  and re-sends them on each new connection, monitors each asker and sends `cancel`
  on its death, mints a binding per attach (reused for a re-sent attach with the
  same port), and checks every callback in `admitted`. Accepted callbacks run in
  weft tasks relayed to per-callback sinks. Background code mode (slice 2) rides
  the same machinery: `StartExecutionRequest` is an outstanding request whose
  asker is the record's worker, `StopExecutionRequest` a cast like `AckRequest`,
  and `about_work` admits a capability or `Holds` at an outstanding start's site
  (`at_work`) and a `LaunchExecutionCall` or `InteractExecutionCall` only from a
  `code_mode` run in flight. A `Run` or a `StartExecution` for a session the link
  holds no binding for (a link started in place of a dead one) is answered
  `NoPlane` by `answered_unbound` and never sent, so the surface attaches again
  and mints one (protocol-change/116); no other message is held to a binding.
- `remote/untrusted_gateway` is the acceptor, one `weft/state_machine` per
  connection (the handshake runs there, not in the acceptor), a waiter per request
  (unlinked, and exiting with `noconnection` when its connection dies, so a
  partition never cancels and a cancel after a re-send still does), the book
  (`weft/actor`: current connection and proxies per orchestrator pin), and one
  proxy `weft/actor` per binding.
- `internal/ffi_tls_stream` and `client_tls_stream_ffi.erl` are the only TLS
  socket code: TLS 1.3, `{packet, 4}` with `packet_size`, `{active, once}`, PKIX
  plus a SHA-256 pin, no hostname check.

Placed blobs and outcomes larger than a frame (protocol-change/110, wire
version 3). `remote/blob_transfer` is the blob vocabulary (`Blob` is a hex
SHA-256 and a size, `Piece`, `Verdict`, `Stage`) and the orchestrator's sender
(`describe`, `place`, bounded by `max_resyncs`). `untrusted_link.start_placing`
answers `Started(pid, blobs)`: a process holds one registered name, which the
`HostMessage`s take, so blob questions (`untrusted_bridge.BlobAsk`) go to the
returned subject; `blob_link` and `place_blob` drive it for a session, and the
link names the session's current binding (`blob_outbound`). On the executor,
`untrusted_gateway.Config.blobs` is an optional `remote/blob_service` (one
`weft/actor` over `remote/blob_store`, `<state root>/placed-blobs`, masked in
`workspace_policy.lazy_masks`); a blob request's waiter asks the book
`HolderOf(pin, binding)` for the session, and the keeper claims blobs per
binding under `Bounds` (binding and per-orchestrator counts and bytes) and
`blob_store.Limits` (one blob, the directory; a piece that would pass the
directory's cap first evicts unclaimed finished blobs, oldest first, and only if that makes it fit). `blob_service.open(session,
digest)` is a plane's handle: a claimed blob, hashed again on first open after a
start. The book retires a binding (and releases its claims) on re-attach and on
a close the host carried out for the same incarnation (`Closed`). A response
whose frame would pass `max_frame_bytes` goes out as `Oversized(id, size,
digest)` (`untrusted_bridge.oversized`); the link fetches the outcome with
`OutcomePieceRequest(key, offset)`, which the gateway answers from `Query`
(`untrusted_bridge.outcome_piece`), keeps piece ids connection-scoped, resumes
from the re-sent request's next `Oversized`, runs at most `max_fetches` (2) at
once, and checks size and digest in `remote/outcome_fetch` before decoding.
Anything it cannot fetch answers the asker with `untrusted_bridge.lose`
(`RunLost`, `Unknown`), never a refusal that invites a re-run.

Wire version 5 (protocol-change/117). `untrusted_wire` adds `ClearCallRequest(binding, spec, waiting_ms)`, whose
`TunnelSpec` is a `broker.CallSpec` without `grants` and `demand`, its reply
`ClearedAnswered(Result(Nil, broker.Refusal))` (`ClearedKind`), and the
executor's frame `CallEvent(call, TunnelOutput(stream, data) |
TunnelSettled(broker.CallOutcome))`. The codec carries every `ExecResult`
field, every `ExecFailure` and every `broker.Refusal`; it refuses a spec with a
`grants` or `demand` member, an `argv` over 4,096 entries, an `env` over 1,024
pairs, a `waiting_ms` outside 0 to 2^32 - 1 (`max_call_wait_ms`, a receive's
longest timeout), and a `deadline_ms` outside 0 to 2^42 (the relay arms a timer for it); an
`actor.InitExited(Abnormal(_))` crosses as `InitFailed` with its printed reason.
`untrusted_wire.max_frame_values` (1,048,576) bounds the JSON values of every
frame (`decode_envelope`) and of a fetched outcome (`decode_outcome_bytes`)
through `core/json.parse_bounded`, which refuses during the parse. Each side
checks its own sends with `untrusted_codec.encode_fitting` (bytes and values;
the value walk runs only for a frame over 1,048,576 bytes): the link refuses an
unfit request `Invalid` and never keeps it, and an unfit owner answer with the
callback's refused answer; the gateway's `replied` sends an unfit response as
`Oversized`, so a fetched outcome over the value bound is answered lost and an
honest executor never loops. A `welcome` of other versions logs the event
`untrusted_link.version_mismatch` with both wire and both protocol numbers; when the
protocol versions agree the waiting requests are refused `Unreachable` with a
text naming both wire versions, otherwise `VersionMismatch(supported: theirs)`.

The broker tunnel (protocol-change/117). An untrusted placement's
`WorkspacePlane.clear_call` is `untrusted_link.tunnel(executor, session)`
(`remote/workspace.build`; a trusted one keeps `clear_call.over_broker`), and
its `hooks` is `HooksRefused`, so `serve.hook_clear_call` gives imported hooks a
function that answers `BrokerUnavailable`. The baseline probe clips a refusal to
512 characters before `session/git-start` stores it. **The door**: each link
starts a `weft/actor` linked to it and registered as `Config.door`
(`tunnel_name_for(executor)` in production) that forwards `Tunnel` messages
(`Clear`, `Withdraw`, `CancelCall`, each keyed by the asker's fresh reply
subject) to the link; `tunnel_through` looks the door up by name on every
call, monitors it, waits `waiting` plus two seconds and withdraws on its own
timeout. `untrusted_links` clears the door's name (`Links.door`) as it clears
the link's. **The call table** is `remote/tunnel_calls`, pure: `step(table,
event) -> #(table, effects)` over `Opened`, `Cleared`, `EventOutput`,
`EventSettled`, `WaitPassed`, `Withdrawn`, `Cancelled`, `AskerDied` and
`ConnectionDropped`, with effects `Answer`, `Deliver`, `SendClear`,
`SendCancel`, `Refuse`, `Released` and `Violation`; the link applies them
(`stepped_calls`, `effected`). Entries live apart from `outstanding`, so
nothing tunnelled is re-sent; a frame names an `Origin` (`Unissued`,
`OtherRequest`, `Issued`, from `origin_of`), and only an issued id the table no
longer holds is dropped. The link refuses a `Clear` at once with no open
connection, no binding for the session, grants, or a spec past the codec's
exported limits (`max_call_argv`, `max_call_env`, `max_call_ms`) or
`encode_fitting`; the table refuses an output limit of zero or over
`max_call_output_bytes` (1 MiB), a ninth entry on a binding
(`max_per_binding`) and a 65th on the link (`max_per_link`). **The buffer**:
output is held per stream with `<<buffer:bits, chunk:bits>>` and delivered at
settlement as one `CallOutput(truncated: False)` per stream with bytes, then
`CallSettled`; a stream past the spec's `output_bytes` is a violation. The wire
wait is the caller's less one second. **The gateway**: at attach,
`untrusted_bridge.ask_attach` answers the host's census beside the response,
and the attach's waiter records `Plane(broker, base_policy)` on the binding's
proxy with the book's `Recorded` call before replying; `PlaneOf` answers it, and
nothing for a binding not held or retired. Each `clear_call` runs in a **tunnel
waiter** run by weft under a scope linked to its connection (`tunnelled`, `tunnel_waiter`): it clears
with `broker.over` under `cleared_spec` (the meet of the plane's base, writable
roots also readable, with the spec's base; no grants; `Config.demand`), closes
stdin, sends `cleared` first, and forwards each non-empty chunk and the
settlement as `FromTunnel` messages. `tunnels` holds the `weft.Witnessed` of each; `cancelled`
cancels the one run, and a stopped connection's exit reaches every linked scope, which kills
its waiter, so no stop loop exists. **Tests**: `remote/tunnel_calls_model_test` (statem, hostile frames and
both bounds), `remote/untrusted_link_test` (hand-driven hostile executor over
TLS), `remote/untrusted_gateway_test` (production broker and helper),
`remote/untrusted_end_to_end_test` (goal check, baseline, diff after a jailed
edit, peer view, hook refused) and `remote/untrusted_reload_test` (a call in
flight across a replaced link).

Reloading the rows (protocol-change/116). `daemon/untrusted_links` is a
`weft/actor`, started by `prepare_startup` beside `project_book`, that holds the
untrusted `executors.Executor` rows and the pid of each row's link and unlinks
every link it starts (a reload reads each pid with `is_alive`, logs a dead one
and starts it again). `reconcile(registry, load)` runs `load` inside the actor,
checks `executor_reload.check_rows` and `check_names`, plans with
`executor_reload.plan` and performs each step before one three second deadline
(`reconcile_ms`) that starts before `load`; a row not reached is `Failed` and
stays as it was. A link start (one second of its own) is begun, and an old link
killed, only when that much of the deadline is left. Before it starts a link it
kills whatever holds the link's registered name and waits for the name with
`weft/poll`. The caller's wait and `rows`' wait are four seconds, above the
turn's bound, because the actor answers one message at a time. `rows` answers
the roster's untrusted rows, and `[]` when the actor does not answer.
`daemon/main.executor_roster` is a read at each use of the trusted rows from start
and `untrusted_links.rows`, sorted by name; in ledger mode it goes through
`ledger_rows.executor_roster_over`, so a derived row is unaffected. `start_untrusted`
is the registry's first reconcile. `executors.reload` is `protocol.ReloadExecutors`;
`server.Config.executors_reload` holds `main.executors_reload_for`, which reads and
decodes the file with `decode_startup`, applies `executor_reload.link_rule` to
canonical paths under `Config.vm_directories` (the vm directories that existed at
start, as `ensure_vm_homes` returned them) and dials with the table it checked, and
refuses an untrusted name the ledger enrols, answering `reload_invalid` with the
reason. `link_rule` lets a file drop the started table only when it holds no
untrusted row (`loom vm rm` of the last guest). `client/executor_reload` is the
pure part and owns the reply codec. Tests: `executor_reload_test`,
`daemon/untrusted_links_test`, `daemon_executors_reload_test` and
`remote/untrusted_reload_test`.

Invariants: nothing on either side calls `binary_to_term`; every response is
decoded against its request's kind; a callback reaches an owner port only through
`admitted`; a waiter's death is the only abort the host sees from this link; a
fetched outcome is decoded only after its size and SHA-256 match; only the
orchestrator sends blob bytes.
Tests: `remote/untrusted_codec_test`, `remote/untrusted_link_test` (a hostile
executor driven by hand over real TLS, `support/untrusted_rig`),
`remote/untrusted_gateway_test` (the gateway and a real host driven by hand),
`remote/untrusted_end_to_end_test` (surface and owner port, link, gateway, real
host; a background program launched, called back and stopped; a placed blob
and a 40 MiB outcome), `remote/blob_service_test`, `remote/outcome_fetch_test`,
`remote/untrusted_state_test` (a full then a thin bundle of a repository the
executor never saw, through the link, into the real plane) and
`untrusted_config_test`. The untrusted step of `daemon_shipped_microvm_test`
runs the tunnel against a live guest (see "Standing microVM guest").

# Evolution callback ownership

`serve.local_evolution_machine` projects the source snapshot capability before
wrapping its path check. `serve.open_evolution` projects snapshot, evaluation,
stage and program execution before constructing retained callbacks; recovery
and invocation helpers accept only the operation they use. The local snapshot
callback retains only its plane opener. `evolution/live.start` projects its clock
before spawning the notification runner, whose initialiser must not copy the
owner's stage or recovery closures.

`evolution_retention_test` counts exact marker-store occurrences through the
actual assembled door. Proposal, inspection, catalogue and trace retain none;
evaluation retains its native configuration and source trial settings, and
invocation retains one native configuration. `evolution/startup_capture_test`
measures the notice runner before state inspection can collect startup garbage,
using only new links of its own test process. Both regressions fail without
the corresponding projection. The measured evidence and limits are in
`docs/review/evolution-memory-2026-10-27.md`.

The TLS spike fixtures synchronize their verdict collector with Erlang trace
delivery before answering a read. `ledger_spike_pin_table_test` queues a read
ahead of a return trace to check that the verdict is included and then cleared.
Pin mutation, revocation and allow-list tests still use real TLS emulators.
Unexpected scenario failures also print their complete stack to stderr before
returning the existing error, because EUnit truncates a failed binary pattern.

# Launch preflight

`daemon/main` captures the canonical config and actual VM distribution options
before reading them. It publishes `host/launch_metadata.Record` under the
launch lock against the matching reservation before Ready. Unsupported CLI
choices or a changed options alias leave the daemon serving without usable
metadata. The canonical installed adjacent helper is reproducible.

`daemon/launch_preflight` is an exit-only staged validation command. It shares
startup's daemon decoders and distribution validation, including credential,
identity and cookie-home checks. `ledger_reference.inspect` replays and audits
ledger authority, membership and references without repair; only the owning
`membership_store.open` repairs a torn tail. Validation starts no daemon
listener, catalogue or ledger actor. It observes the files at one point in time;
actual startup repeats validation and can still fail on runtime resources.

# client

## Pairing another machine (`loomd pair`)

`client/pair_cli` publishes the running daemon with `tailscale serve` and
prints the line another machine's app pastes, which carries the owner token.
`plan` holds the decision: only a daemon on its fixed `[daemon] bind` is
published, a file with no `[daemon]` table is given one, and no line the owner
wrote is rewritten. `tailnet_name` reads `tailscale status --json`. Tests:
`pair_cli_test`. Running `tailscale` itself is not tested.

`client/pair_hands` is `loomd pair hands` and `loomd pair join`, which let one
machine's sessions run their tools on another over the untrusted executor link.
The dialling machine mints both leaves with `vm_link_pki` and appends
`[executor_link]` and an `[executors.<name>]` row; the other appends
`[executor_listener]` on its tailnet address and the workspaces its owner names.
The line between them holds the listener's private key. Both only append, and
refuse a table that is already there. Tests: `pair_hands_test`.

## Standing microVM guest (`loom vm`)

`client.gleam` dispatches `loomd vm setup | up | ensure | down | status | logs |
list | rm | sync` to `client/vm_cli`, and `loom vm …` forwards there (`tui.gleam`, `Forward(verb: "vm", …)`, with a
private copy of the usage text that `scripts/cli_help_test.sh` compares).
`client/vm_spec` holds every decision that needs no effect: argument parsing,
the artifact manifest decoder and revision check, the guest's `loom.toml`, the
`loom-vm run` and `cp` argument lists, `scrub_git_config`, the pid-file codec,
the daily verbs' decisions (`printable`, the checkouts record,
`fetch_arguments`, `bundle_arguments`, `unpushed_branches`,
`retired_leftovers`). `client/vm_link` holds the decisions of the
untrusted link, which every guest `up` and `ensure` make is on
(protocol-change/109; ADR-022, the addendum of 2026-11-17). `client/vm_cli`
performs them with `vm_link_pki`, `distribution_install` (the table merge),
`host/bootstrap` (`spawn_server`, `process_identity`, `reserve_loopback_port`),
`ffi_os.run_capture` for `cp`, `chmod`, `kill`, `ps`, `uname` and `git`,
`host/access` (`raw_request`, `execute`) for the daemon's `status`,
`executors.reload` and `daemon.shutdown`, and `weft/poll`. It adds no FFI.

**The link.** `bring_up` settles the link first, before the manifest is read or
anything is written (`vm_cli.link_of` over `vm_link.settle`, from the host-owned
record `<vm home>/<name>/link` and `vm_link.traces` of `link-credentials/` and
`deploy/`). A new guest, a guest recorded untrusted and one with a minted leaf
and no record are brought up on the untrusted link; one whose record says
`distribution`, or that has `deploy/` and no leaf and no record, was made by an
older loom as a distribution peer and is refused naming `loom vm sync --name
NAME` (with where uncommitted edits are), `loom vm down --name NAME` for a guest
that still runs, `loom vm rm --name NAME --yes` and `loom vm up --name NAME`, in
that order (`vm_link.retired_refusal`). An unreadable `link` record is named by
its file. `settle` never answers `Distribution`, so no command makes
a distribution guest or turns an untrusted one into one. `UpOptions` has no
link field: `--link untrusted` is accepted and changes nothing, and `--link
distribution` is refused by the parser (`vm_spec.link_flag`). The verbs that only
read a guest (`status`, `list`, `rm`) ask `vm_link.made` through
`vm_cli.recorded_kind` and `made_kind`, so an old guest is shown as
`distribution` and removed without undoing its enrolment; a directory with no
record and no traces reads as untrusted, and `other_kinds` does not count it.
`bring_up` calls `bring_up_linked` directly. The distribution half it once had
(`deployment`, `enroll`, `stage`, `boot`, the mint, join and seal helpers,
`vm_spec`'s `deployment_plan`, join decisions and `with_loopback_listener`) was
deleted on 2026-11-18, and the teardown `rm` ran for an old guest on 2026-11-19;
what remains of that path is the classifier that refuses one.

`bring_up_linked` chooses the port without recording it, works out the merge (a
refusal leaves no guest), records the kind and port, writes the file, then runs
`stage_with` and `launch_guest` (`vm_spec.Forward`, so `--forward` and no epmd
entry). `client/vm_link` is the pure part: the `link` and `link-port` record
codecs (total), `port_step`, `install` and `uninstall` of `[executor_link]` and
the guest's row (a table that differs is refused; only the guest's own row at
another port, identified by its pin, is replaced; nothing else in the file
changes), the guest's `[executor_listener]` configuration and `staging` (no
cookie, no ledger), and the daemon and status wording. `client/vm_link_pki`
mints the authority and leaves under `<vm home>/link/` and
`<vm home>/<name>/link-credentials/` with `ffi_pki`, each directory built as
`<dir>.minting` and renamed whole, and checks each leaf with `ffi_pki.inspect`
against the current authority. `bring_up_linked` runs the shared part
(`enroll_linked`: credentials, port, merge, records, file) under
`with_link_lock` (`<vm home>/link.lock`, after any guest lock), and `rm` plans
and applies under it.

A running default daemon is asked to reload (`executors.reload`,
protocol-change/116): `restart_of` and `untrusted_restart_check` ask
`vm_link.daemon_need` (from `deployment.status`'s `placements.executors`,
`vm_link.listed_executors`), send the command through `vm_cli.reload_daemon` and
read the reply with `vm_link.reload_result` and `reload_report`, which prints one
line for every entry that is not `unchanged`. Only a daemon that predates the
command, refuses it, does not answer, or reports the guest's own link `failed`,
`stopped` or absent gets the earlier path (`daemon_outcome`: an idle daemon is
stopped, a busy one is left and named). `rm` sends the reload after it rewrites
the file (`removal_daemon_lines`, `vm_link.removal_report`).
`host/access.refusal_code` keeps the message of a `reload_invalid` refusal. `rm`
plans an untrusted guest through `linked_removal_plan`: `vm_link.uninstall`
removes the guest's row only on its pin and reports whether `[executor_link]`
remains (`LinkTable`), which decides whether `rm` removes the credentials.
`ensure` reads the console's ready line in place of epmd
(`vm_link.registration`). The executor's jails mask the listener's key and the
link's key (`executor_plane.masked_files`), and `serve.link_secrets` masks the
link keys in every managed session's jail. `status` prints a `link:` line for
either kind (`vm_cli.link_lines`, `vm_link.status_lines`), and `list` a link
column. A command with no `--name` means the directory's guest when no guest is
named `vm` (`vm_cli.named`, `vm_spec.default_guest`).

Tests: `vm_cli_test`, which covers the pure decisions and the usage;
`vm_link_test` (the retired flag, the settled link over every record, leaf,
bundles and flag, the refusal's wording, codecs, merge properties against the
daemon's own readers, a pinned handshake with the minted credentials);
`vm_link_model_test` (a `statem` model of one home with three guests, the third
of which can start out as a distribution guest, stopped or running: `up` of it
changes nothing, and no command makes a distribution guest); and
`executor_mask_test`. `daemon_shipped_microvm_test` is the live boot, which
needs the built artifacts. It assembles a build tree of links, runs `loom-vm
setup --from-build` into a private `LOOM_VM_HOME`, and drives every step on
guests made with no `--link`: `vm up`, which writes `[executor_link]` and the
guest's row and no `[distribution]` table and stages no cookie, a scripted turn
through an orchestrator started on that file with no distribution options file,
`vm down`, `vm status` (the link and its port, no epmd line), `vm up` again with
the port and row unchanged and a second turn through the same orchestrator. It
checks that the first jailed call cannot read the listener's key while the
certificate beside it is readable, the GitHub placeholder, that a fake token
given as `LOOM_VM_GITHUB_TOKEN` is nowhere under the guest's files, that the
guest's root is a directory and not a link to the export, and, with
`LOOM_VM_GITHUB_LIVE=1`, that `api.github.com` answers `/zen` 200 and `/user` 401
through the proxy. The first `up` also gives `--allow deb.debian.org` and
`--provision` of a script that appends a line to a file in the guest root: a
jailed call reads it, reaches the host and is refused another, `up --provision`
on the provisioned guest is refused naming `--fresh`, and the resume (no flags)
keeps the allowed host and leaves one line in the file. The same run then drives
`vm list` (with the link column), `vm logs`, a commit made by a jailed call that
arrives through `vm sync` as `refs/remotes/vm/*` (in the checkout `up` recorded
and in a `--checkout` scratch one), a hostile `.git/config` and hook planted by a
jailed call whose marker never appears on the host after `vm sync` (with a
control repository showing the marker would be writable), `vm sync --to-guest`
read back by a jailed `git fetch`, a second workspace, the upgrade in place, a
killed launcher, and a failing `--provision` script whose guest `vm rm` then
removes after listing its workspaces. A second guest in a configuration of its
own serves the broker tunnel (protocol-change/117), each through the daemon's
own session assembly: the session's stored `session/git-start`
(`session_git.key`) is a `revision` and not `unavailable`; the `worktree_diff`
observation on the session socket is a `ready` board listing both edited paths;
and a `goal_set` with a check that tests for the new file records `last_check`
at exit status 0 carrying the guest's output and workspace path. It does not
wait for the goal to complete, and clears it before the session stops. A third
guest is brought up beside that daemon with `--link untrusted` spelled out,
read with `executors.reload`, and its jailed call sees its own leaf's digest. A
migration step fabricates the host-side traces of two distribution guests
(bundles only, and a `link` record saying `distribution`), and checks that `up`
and `ensure` refuse them naming the three commands and change no file, that
`status` and `list` call them distribution guests, and that `rm --yes` deletes
their directories, leaves the configuration byte-identical and names the
leftovers. A default-daemon step runs `vm ensure` with
no `--config` and the default vm home (`~/.loom/vm` of the isolated home)
beside a daemon on that home's default file with no `[executor_link]`, and
checks the answer line, that the reload was not refused, that the same daemon
process lists the guest after it, the fast path of a second `ensure`, and `rm`
of that vm home's last guest, which takes `[executor_link]` and the
credentials too, with the daemon running.
The first guest is removed last, and takes `[executor_link]` and
`<vm home>/link/` with it. It does not observe that hooks stay refused, which
needs a trust record fixture; `remote/untrusted_end_to_end_test` covers it.

`ensure` is what `loom --vm` runs (`tui/vm_ensure`). `vm_spec.guest_name_for`
names the guest of a workspace from its canonical path (slug, then six hex
digits of the SHA-256, at most `name_limit` bytes), so there is one guest per
workspace. `vm_cli.ensure` settles the link first (`ensure_facts` calls
`link_of`, so a distribution guest is refused with status 1 even when it
serves), then observes the guest's process (pid record plus birth marker), the
console's ready line and the manifest, and `vm_spec.ensure_step` returns
`AlreadyServing`, `Boot` or `Refuse`: a serving guest answers first and nothing
else is read or written; a manifest from another release gets
`loom vm setup` first (`vm_spec.manifest_action`, which `up` uses too);
otherwise `vm_cli.bring_up`, the code `up` runs, boots it. The last stdout line
is `executor=<guest> workspace=<registered name>` (`vm_spec.ensure_line`), and
progress goes to stderr one line per step. After a boot, `restart_check` asks a
running daemon to reload, and `vm_spec.restart_refusal` turns a daemon that
cannot reload and is left running into one error sentence. `up` records
`--github` in `<vm home>/<name>/github` (`vm_spec.effective_github`,
`encode_github`, `decode_github`); `UpOptions.github` is an `Option`, `None`
meaning not given. `--workspace-mode shared|worktree` is recorded the same way in
`<vm home>/<name>/workspace-mode` (`vm_spec.GuestWorkspaceMode`,
`effective_workspace_mode`, `encode_workspace_mode`, `decode_workspace_mode`;
`UpOptions.workspace_mode` is an `Option`), and `vm_spec.guest_config_with`
writes `mode = "worktree"` and `base = "HEAD"` into each `[workspaces.NAME]` for
`GuestWorktree` and nothing more for `GuestShared`, so a seeded child can be
placed on the guest (`remote/workspace.state_fitness`). `vm_cli.worktree_preflight` runs
before anything is written and refuses `worktree` (the effective mode, a
recorded one included) for a workspace that is not the top of a Git checkout, whose
`HEAD` names no commit, or whose name `worktrees.safe_component` refuses
(`vm_spec.worktree_refusal`), and on a resume checks every registered copy.
`resolve_workspace_mode` and `record_workspace_mode` are `@internal` so the record
is tested through its file. Tests: `vm_one_flag_test`, and `vm_lifecycle_model_test`, a
`statem` model over the pure decisions with a distribution guest in some
starting configurations.

`logs`, `list`, `rm` and `sync` read the guest's root, which model-influenced code
writes, so they treat it as untrusted: no `git` with a working directory in the
root (`sync` fetches into the developer's checkout with the copy as remote,
`vm_spec.fetch_arguments`), reads through `plain_chain` (each component a real
directory, no link), writes
through `make_inside` and a rename, and guest text printed through
`vm_spec.printable`. `up` records each copy's developer checkout in
`<vm home>/<name>/checkouts` (`vm_spec.decode_checkouts`), outside the root, for
`sync`; `--checkout PATH` overrides it and is required for a guest with no record.
`rm` removes an untrusted guest's row (above). For a guest made over
distribution `planned_removal` makes a plan that rewrites nothing, and
`apply_removal` prints `vm_spec.retired_leftovers`, the fixed lines naming what
the operator removes by hand (the row and an unused `[distribution]` table, the
cookie, `<vm home>/authority/`, `loom distribution revoke NAME`) and saying that
`up` refuses the name until the row is gone. `apply_removal` deletes the
roots and `state.img` before the rest of the directory, so the marker that
classifies a guest outlives them. `list` counts a directory as a guest when
`made_kind` is not `Ok(None)`, as `other_kinds` does. `rm` refuses a running
guest, and without `--yes` only lists the workspaces. `sync` needs a
Git release with upload-pack's lazy-fetch refusal, 2.45.1 or a backport
(`vm_spec.check_git_version`) and runs it with
`GIT_NO_LAZY_FETCH=1`, because the fetch's `-c` settings do not reach
upload-pack; `--to-guest` bundles `--branches`; `logs` caps its output at 4 MiB;
and `stage_linked_node` registers every workspace the `checkouts` record names.

`--allow HOST` and `--provision SCRIPT` are decided in `vm_spec`: `valid_host`
(the `machine.Spec` rule, refused in `parse`), `encode_allow`/`decode_allow` for
`<vm home>/<name>/allow`, `effective_allow` (given replaces recorded, `--fresh`
clears), `provision_plan` (stage, retry the staged script, skip, or refuse a
script on a provisioned resume) and `boot_budget_ms` (120 s, or 1800 s when a
script runs). `vm_cli` records the list in `stage`, copies the script to
`<root>/etc/loom-vm/provision` and reads the marker `<root>/etc/loom-vm/provisioned`.
`LOOM-PROVISION-FAILED` on the console fails `up`.

A kept root cloned from other artifacts than the manifest names is upgraded in
place (`vm_spec.root_step`, decided from `RootLayout`, the host's
`<vm home>/<name>/root-revision` record and the manifest revision; only a `dev`
manifest keeps a stale root, and a root recorded `dev` under a release manifest
upgrades). `vm_cli.build_next_root` clones into
`<vm home>/<name>/root.next`, then moves `srv/workspaces` with one `rename`
(refused naming `--fresh` when it or a parent is a link), the last fallible
step, refused naming `--fresh` when it fails; `clear_workspaces_slot` removes any
`srv/workspaces` the clone brought first. `swap_roots` then deletes the root and
renames `root.next` over it. `root.next/srv/workspaces` existing means the rename
completed and the next `up` finishes the swap (`FinishUpgrade`); the guest-written
old root is never consulted. `up` prints `upgrade_line` in `prepare_root`, just
before `build_next_root`. `state.img` is kept. The host keeps the `--provision` script at
`<vm home>/<name>/provision` (`record_provision_copy`; `--fresh` without the flag
clears it) and a new root is provisioned from it (`vm_spec.new_root_provision`),
never from the root; an unfinished script is retried from it too
(`provision_plan`'s `kept`), and the copy is written by temporary file and rename.
A clone (`replace_root`) is made as `root.building` and renamed to `root`, an
old root is renamed to `root.building` before it is deleted (`remove_root`),
and a workspace copy is made as `<vm home>/<name>/workspace.building`, given
its repository and scrubbed there, and renamed into the root (`copy_workspace`),
so a `root` or a copy that exists is whole. `vm_spec.carry_over` decides what an
upgrade moves from what `old_workspaces` finds and, only when the directory is
missing, the host's `checkouts` record: real `srv/workspaces` moves, a root with
none and no recorded copy is cloned again (an interrupted first `up`, announced
by `unfinished_line`), anything else is refused. `protocol/models/vm-root-upgrade` is the TLA+ model of both.
`stranded_in` lists processes; `refuse_stranded` refuses `up` and `rm`, `down`'s
not-running arm fails and `status` adds a `runner:` line when a runner survives
whose command starts with the manifest's runner path (`Some`; without a readable
manifest only the JSON matches and the text says "may be") and whose JSON names
the guest's root or state disk (`vm_spec.stranded_runners`); none stops anything.

`setup` runs `install.bundled_launcher()` (`bin/loom-vm` in the server tree)
with `setup --home <vm home> --release TAG` (or `--from-build`), where with no
flag the tags are `vm_spec.release_candidates`: `commit-<commit>` for a 40-hex
commit, then `v<version>`, each run with `--revision <commit>` so `loom-vm`
refuses an image of another commit before it writes anything (`vmm-release.yml`
does not publish `commit-*` tags yet). A failed attempt changes nothing, so
nothing is restored. A
development build (`build_identity` version `dev`) has no release and is
refused naming `make vmm-install-dev`; `up` with no manifest runs the same
setup first for a release build. A linked worktree (`.git` a file) is copied as
a plain tree, then `own_repository` clones it `--no-checkout --no-local`
into `<root>/srv/loom-node/git-staging`, moves that `.git` over the copy's,
restores `HEAD` and `origin` from the worktree (`vm_spec.head_target`,
`head_arguments`, `origin_arguments`), resets the index, and removes the copy if
any copy step fails. When a daemon cannot reload and the row is in the exact
default `loom.toml`, `up` asks that daemon how many sessions it holds and
`vm_spec.daemon_step` decides: a count of zero means `daemon.shutdown` and a note
that the next `loom` starts it; any session, or no count, means no stop and a
`kill -TERM <pid>` line.

Invariants that break things when violated:

- A guest's files all live under `<vm home>/<name>/`: `link`, `link-port`,
  `link-credentials/`, `root/`, `root.next/` (only during an upgrade),
  `root.building/` and `workspace.building/` (only while `up` makes a clone or
  a copy), `state.img`, `allow`, `github`, `checkouts`, `root-revision`,
  `workspace-mode`, `provision`, `loom-vm.pid` and `loom-vm.log`, and for a guest made over
  distribution `deploy/` and `orch/`. The vm home's `link/` holds what every
  guest shares. `LOOM_VM_HOME` overrides `~/.loom/vm`.
- `up` and `ensure` never bring a guest up over distribution: `vm_link.settle`
  refuses a guest made that way before anything is written, booted or sent,
  and answers `Untrusted` for every other.
- A table of the user's `loom.toml` that differs from what `up` would write is
  refused and never replaced; only the guest's own row, identified by its pin,
  moves to another port.
- The manifest's revision must be `dev` or the running build's commit; a
  release build installs the right one first, and only a development build
  refuses.
- `ensure` on a serving guest writes nothing: it reads the link record, the pid
  record, the console log, the manifest, `loom.toml` and the daemon record, and
  refuses a root of another release. Everything else runs under
  `<vm home>/<name>.lock` and decides again once it holds it.
- `up` never stops a daemon that holds a session, and never starts one.
- A linked worktree's copy never keeps a `.git` file or an `origin` that names
  a host path; any failed copy step removes the copy, because a resumed `up`
  keeps a copy that exists.
- The pid file holds the process's birth marker, and `down` signals a pid only
  while it still has that marker.
- The console log is truncated before each launch. It is appended to, and the
  `LOOM-EXECUTOR-READY` of an earlier run would satisfy the wait.
- `--timeout 0` is passed because `loom-vm run` stops a guest after ten
  minutes by default, and zero means until stopped.
- A guest that ran before keeps `root/`, its workspace copies and `state.img`
  unless `--fresh`. `up` clones the export from the manifest's path resolved
  through symbolic links, because `cp -R` copies a link as a link and the guest
  would otherwise boot the export itself.
- `--allow` never widens `--inject-host`: `launch_arguments` passes no
  `--inject-host`, and the allowed hosts are reachable, never credentialed.
- A host write under `root/` goes through `make_inside`, which checks each
  directory's canonical path against the canonical root and refuses a link the
  guest left (naming `--fresh`). Never `create_directory_all` under the root.
- A host write that moves workspaces between roots is one `rename` of `srv/workspaces`,
  after `plain_chain` found it and its parents real directories.
- Only `--provision` supplies a script. The workspace is never searched, and a
  script on a provisioned resume is refused rather than run again.
- Nothing the host runs after a guest has booted uses a directory inside `root/`
  as Git's working directory, and nothing reads `root/` through a link or prints
  its text without `vm_spec.printable`.
- A `checkouts` record names a copy made in the current root: replacing the root
  removes it, and a kept copy is not re-recorded.
- The workspace copy is made owner-writable. The guest's init cannot give a
  file to the `loom` user when the host user cannot write it, and Git's object
  files are read-only.

See `docs/architecture/microvm.md`, "A standing guest".

## Node credential masks on an executor

`executor_plane.machine` parses its own `[distribution]` table and keeps the
node's TLS key and cookie in `Machine.credentials`, and with the untrusted
link's tables the private keys of `[executor_listener]` and `[executor_link]`
too (`executor_plane.masked_files`; before it, a daemon with no `[distribution]`
masked nothing, and a microVM guest on the untrusted link held its key where
model code could read it). The executor's base policy
adds them through `workspace_policy.protecting_node_credentials`, beside the
state-root and blob masks, so a jailed child cannot print them into a tool
result (ADR-022 D2 and its 2026-11-01 addendum). `worktrees.Config` and
`worktree_git.Config` carry the same list, so the sandboxed Git that runs a
repository's hooks during `git worktree add` masks them too. Both also carry
`path`, the daemon's own `PATH` read once into `Machine.check_path`, which is the
`PATH` a project's `setup` and `check` see (the system directories stand in when it
is empty). Both live outside the state
root, which is why the state-root masks never covered them. An absent path is
skipped, as for every conditional mask. Every jail, a host session's
included, also masks the state root's `vm` directory, the home's `.loom/vm`
and the home's `.erlang.cookie` (`workspace_policy.lazy_masks`,
`node_home_masks`): `loom vm up` keeps each guest's bundles and its
executor's key and cookie there, and the cookie is every distributed
daemon's. The daemon creates the home's `.loom/vm` and the state root's `vm`
(mode 0700, only when missing, never changed when present) in `prepare_startup`
through `main.ensure_vm_homes`, before distribution, the states or any jail, so
a policy built later masks both even when the first guest comes after the
session began (`workspace_policy.vm_home_directories` names them as a
`VmHomes`; a failure to create the state root's stops the start, a failure to
create the home's only logs `daemon.vm_home_unavailable`, because a daemon with
a read-only `HOME` works today and `loom vm up` as the same user cannot make the
directory appear later; `LOOM_VM_HOME` elsewhere is not covered; tests in
`daemon_state_masks_test`). A node key `loom distribution install` places outside the state
root is still unmasked for host sessions. `loom vm up` no longer installs a
`[distribution]` table, so it writes no loopback listener line.
`daemon_shipped_microvm_test` proves the mask from
inside a libkrun guest it boots with `loom vm up` (see "Standing microVM guest");
it needs `LOOM_VM`, `LOOM_VM_GUEST_ROOT`, `LOOM_VM_RUNNER`, `LOOM_VM_LIB_DIR` and
`LOOM_VM_FIRMWARE_DIR`, and skips without them.

## Fresh history source pages

`daemon/manager.collect_sources` asks the catalogue owner for `DomainSources`,
one page at a time. The handler calls `storage/domain.source_records` and
projects canonical session identities and paths in the same turn, so a second
lookup cannot observe a different registration after membership was checked.
Each turn validates at most 100 saved records; the caller walks pages and
refuses totals over 511 rather than returning a prefix. The existing
cross-page and oversized-domain registry fixtures remain, and corrupt source
metadata refuses the entire enumeration through the same error channel.

## Configuration parsing on session open

`catalog.parse_with_document` validates the catalogue and returns its TOML
document for the remaining table readers. `serve.load_config` reads and parses
the file once per invocation, retaining the original order: strict catalogue,
profile then model selection, rules, schedules and their policy, jobs, retry,
memory, tools, secret declarations, workspace, and advisor. Each table's
`@internal` document reader shares its validation with the standalone text
parser, whose TOML error wording is unchanged.

A profile is also how a session starts narrow and is widened
(`[profiles.<name>]` `sandbox`, `tools`, `approval_ceiling`). `resolve`
records them on `serve.Settings` (`profile_sandbox`, `tool_ceiling`,
`approval_ceiling`) without applying the sandbox; `serve.under_profile`
applies it at the top of `assemble_in`, after `seat_project` has cleared all
three for a project's router and workers, whose mandate decides their jail. A
profile's tool ceiling names a tool this host did not register, the open is
refused (`serve.check_tool_ceiling`). `serve.with_profile_limits` hands both
ceilings to the hub: `gateway.with_tool_ceiling`, and
`gateway.with_approval_ceiling`, which bounds what an attached operator may
approve and sets `admitted` on the pending records it sends on the wire.
`admitted` is read by a page deciding a request filed from another
orchestrator (`session_view/approval.decode_remote`); a local review is drawn
from the stored record and does not read it, and the approval door is what
keeps a local approval inside the ceiling. Every ceiling door asks
`approval_ceiling.uncanonical_path` before the text comparison, so a symlink
under a listed root is refused, and a spawner's decision (`remote_decision`,
through the `also_within` argument) must be inside both ceilings. Every open
narrows the strands the session already holds to the profile's tools
(`session.clamp_strand_tools`, from `assemble_in`). `/add-dir` is held to
the approval ceiling through `directories.admin_over_within`, gated by
`serve.directory_admission` on the canonical path. The parser refuses a tool
name holding ASCII whitespace or a control character, and a profile whose
`tools` names a tool its own `sandbox.disabled` deactivates (`disjoint_tools`).
The profile's sandbox
reaches a session composed on this machine only: `executor_plane` reads the
file-level tables for a session placed on a registered executor.
This is reuse within one load, not a cache. Domain admission still validates
its own configuration before constructing shared services; every session open
rereads its file and reevaluates secret commands. The populated configuration,
refusal-order, same-path rewrite, and secret-rotation regressions live in
`client/config_document_test`.

## Responses service tier

`client/catalog.CatalogModel.service_tier` is an optional typed
`provider/model.ResponsesServiceTier`. Only `openai-responses` and
`codex-subscription` accept `[models.<name>].service_tier`, with `fast` or
`default`. Catalogue installation attaches the selection through
`provider/gateway.with_service_tier`, whose opaque per-provider map preserves
the frozen resolved-model and request contracts. Every attempt, including a
fallback, encodes its own entry's selection in the Responses request body.
An absent selection omits the field. Fast mode encodes the documented
`priority` wire alias for compatibility with native subscription inference.
Requesting Fast mode neither grants
eligibility nor proves the served tier, and does not change reasoning or
cybersecurity access. Operator pricing remains an estimate.

## Responses cybersecurity access

`client/catalog.CatalogModel.cyber_access` holds an optional typed
`provider/model.CyberAccessProgram` selected by `[models.<name>].cyber_access`.
Only `openai-responses` and `codex-subscription` accept the key. The catalogue
attaches it through `provider/gateway.with_cyber_access`; the opaque gateway
indexes selections by provider name, and each actual attempt passes that
entry's option into the Responses request encoder. API-key requests send an
explicit bounded `access_programs.cyber` value or omit the field when unset.
Subscription requests do the same, but a subscription entry should leave the key
unset: the endpoint has answered an explicit `daybreak_blue` with `standard`, and
an omitted program with the account's own (`docs/codex-subscription.md`).
A 403 denial remains terminal;
retryable fallback uses the target entry's dialect and options. The frozen
resolved identity and request types keep their existing shape.

## Per-strand shell directories

`client/working_directory` stores canonical shell defaults under reserved
`client/working_directory/<strand>` facts, through `owner_services.FactAccess`
(whose `cell` and `put` use the projected fact supplier from
`agency.fact_supplier`). Missing state means workspace; corruption,
unavailable storage, a deleted directory or a redirected canonical target is
an explicit error. An absolute setter path allows recovery. Writes compare the
previous sequence. `serve` installs the native tool and wraps the existing
code-mode router so `proc.run` shares the default and `proc.in_dir` overrides
one call. File/search/LSP paths remain workspace-relative. `jobs.Request.cwd`
passes through `jobseam.Door.start` into durable `JobSpec.cwd` before launch.

Finite LSP observation inference selects the first source's configured owner
and checks every remaining source against it before acquisition or text reads.
Explicit assertions remain exact, and mismatch errors name both owner pairs.
Installed Gleam inventories compare parsed contents with recursively ordered
table keys. A serializer-only reorder cannot evict a warm server; versions,
Git commits and every supported string value remain part of the stamp.
Unsupported values and excess table depth refuse reuse.
Project configurations and manifests retain their byte hashes.

## Governed evolution

`client/evolution/record` defines source-only candidates, content-addressed
evidence and complete generation-fenced selections. `store` owns a separate
native catalogue through existing generated storage transactions; caller scope,
operator authority, current build/seam/evaluator identity, approval sequence and
revocation sequence all participate in admission. Authored fact writes cannot
reach this authority. `candidate` captures sources through the caller's jailed
capability path, and `evaluate` attaches actual author-check observations.
Canonical catalogue borrowers contend on the existing fenced SQLite lease.
`store` waits only for typed pre-open lock-busy or held-lease refusal, using bounded `weft/poll`
and a short native busy timeout. It never replays admitted work or retirement.
Native selection admission rechecks expiry before CAS and recovers an existing
exact receipt before applying that check.

`machine` is the one seam between evolution's authority (catalogue, selection,
`live`, `hook`, the doors) and the machine that holds the workspace: a record of
`identity`, `snapshot`, `evaluate`, `stage` and `run_program`. It holds no
catalogue; each call that needs one is handed it. Its answers are plain data:
`evaluate` returns an `evaluate.Report` that `serve` writes with
`evaluate.record`, and `run_program` returns the `tool.ToolOutcome`
(`program.outcome`). `machine/local` is the former
`native` module and builds the record for a workspace in this VM. `machine/remote`
builds it for a workspace on an executor: `remote.Link` (session, executor name,
the attached `surface`, the census identity, a `fn() -> Result(wiring.Authority,
String)` and a logger) and `remote.new(link)` send the eight version 5 messages.
`serve` builds one machine per session and chooses it by placement:
`local_evolution_machine` for a local code-mode host, with the session's run
scratch; `remote.new(Half.evolution_link)` for a workspace on an executor whose
census says `Compiles`, with no scratch; none otherwise. The catalogue and the
live owner are this VM's in both cases. `open_evolution` takes an
`EvolutionScope`: `LocalScope` keeps naming the workspace by the context's path,
`ExecutorScope("executor:<executor>/<name>")` names it for the catalogue's scopes
and the operator's commands. Generations keep their own `tools`, `hooks`,
`inventory`, `mode` and `retire`, so the seam has no invoke or retire function.
Prompt trials and the core upgrade (`control.Seam`) stay outside it.

`machine/remote` sends `EvolutionSnapshot`, `EvolutionEvaluate`, `EvolutionStage`,
`EvolutionRun` (a promoted tool or a program), `EvolutionHook`,
`EvolutionTransition`, `EvolutionRetire` and `EvolutionInventory` through
`surface.ask` (waits for the reply, sent again after a repair) or
`surface.ask_within` (hooks, inventory and retire). `stage` retires every
`superseded` handle at once with `weft.map`, and a retire that did not confirm
becomes a `retirement.repeat` folded into the new generation's `retire`. A retire
the executor does not answer is `Ok` (the scope's close settles it); only
`UnknownCleanup` fails. A promoted tool's `run` reads the stored authority and
sends one `EvolutionRun`. An in-place successor gets a bus of its own (hooks reach
the serving generation by handle); `publish` closes the predecessor's bus, `abort`
the successor's, and a successor's `retire` also retires its predecessor's handle
and bus, because the live owner drops the predecessor once the successor is
published. A `Publish` answered `UnknownHandle` is the "migration lost" refusal.
`evaluate` refuses a candidate of another identity (`Changed`) before sending, and
reads the report with `executor_evolution.decode_report`; a lost or unreadable
answer is an `Inconclusive` report. `tool.from_result_message` is the inverse of
`to_result_message` that turns the `RunAnswer` back into a `ToolOutcome`. Tests:
`machine/remote_test` over `support/remote_orchestrator` and the scripted
`support/remote_evolution` plane, and the registered-session cases of
`remote_assembly_test`.

Evolution callbacks project their secret store, helper path, source session and
model gateway before closure construction. Trace callbacks still borrow the
native runtime and read its current model; prompt trials retain their required
source settings. `evolution_retention_test` assembles the real seeded plane and
checks that consumed startup diagnostics add no trace terms and at most one
copy to the complete capability door. The single-package client gate prepares
that seed rather than omitting the plane.

`live` leases the active generation to each complete promoted hook/tool fold,
which runs on the caller's own process, and holds activation and close until
every lease is returned or its holder has died (a `weft/state_machine`:
`Open` admits leases, `Draining` postpones them behind a waiting replacement).
Calls overlap, and the `waiting` argument bounds only admission. `hook`
leases every tool call except the subagent wait; the evolution operations run
inside a leased `code_mode` call and take their own lease from the doors. `hook`
stages a privately compiled jailed generation and publishes it after native
retirement of the predecessor. `machine/local` retains failed cleanup capabilities;
`retirement.Task` carries only the remaining native obligation, so successful
pool close is not replayed when directory deletion needs another attempt.
A report, actor exit or deadline is not a worker-exit witness. `control` admits
bounded queued transitions, while `queue` uses managed tasks and reconstructs
committed receipts from the durable selection before reporting failure.
`instance_owner` holds Evolution custody through session retirement. Legacy
`host.adopt_task` transfers one physical teardown to the host;
`retire_task` transfers an acknowledged failure's remaining task before HostDown.
Missing native reports remain unconfirmed.

A model reaches evolution through `cap/evolution` in `code_mode` and nowhere
else; no direct evolution tool exists, so none costs prompt bytes. A `Source`
session has the six operations. `client/codemode.Config.evolution` is the one
optional field that admits the module, renders its types, advertises the six
names and installs their router arm, on the workspace seam only. Because the
plane is opened after that configuration, the field holds a builder over a
name, and `evolution/capability` registers the cell `open_evolution` fills with
the finished doors; custody stops it with the live owner. `open_evolution`
hands the machine `codemode.without_evolution(host)`, so candidates are
vetted and run without the module. Each call runs under a `tool.Ctx` rebuilt
from the request, with a source index folded from its capability slot and
ordinal. `Settings.evolution_role`
is `Source` or `Trial(profiles)`; a trial runs exactly its profiles, masks no
evolution directory of its own, and assembles no evolution wiring, so it has no
doors, catalogue or upgrade controller, and its code mode does not admit the
module. Native
operator commands arrive through authenticated `protocol.Evolution` bindings;
payload fields cannot choose authority or principal. Observers can read only.
`loomd evolution` and the `loom evolution` forwarder reuse authenticated daemon
discovery and the resident session websocket; they never open a session.
`page` fragments large canonical inspections, preserving complete source and
evidence bytes within the existing control frame.

`board` is the read a panel draws (protocol-change 099). `store.read_board` reads
candidates, retained evidence (observation left out), approvals, selections and
the audit journal under one lease, filtered by the capability's visibility, and
`evolution/board.value` is the pure renderer that caps the reply at 48 KiB by
dropping the oldest history, then the oldest candidates, and counts both in
`omitted`. `Seam.command` takes the surface (`store.Via`: `Cli`, `Web`,
`Terminal`) between the principal and the action; `store.with_via` makes the
catalogue record it in the approval, revocation and selection audit text, and the
selection text is now an object (`store.event_from` still reads the old
`reason: selection` shape). `control.for_principal` is the one place a page's
authority is derived: an `Operator` whose principal is `OwnerPrincipal` reaches
the door as `Owner` for everything but `core_upgrade` and `core_downgrade`, and
`gateway.evolution_via` reads `web` first from `Binding.door` (`PageDoor` for
the `ui_socket` listener, `SocketDoor` for `session_socket`), so a `loom ui` page
with no sign-in records `web`, then from the sign-in or a browser credential.
`control.announcing` wraps
a door so a committed mutation publishes `bus.EvolutionChanged`;
`queue.start_notifying` publishes it when a staged request ends, and
`queue.pending` lists the transition in flight for the board.

`prompt` captures exact provider/model/API overlays and `system_prompt` pins
selected bytes at session assembly. A session pins a profile map only when it
made a choice: a trial (`evolution_role: Trial(profiles)`) always chooses, and a
`Source` session with no pin and no evolution wiring pins nothing, so a later boot
with wiring can still choose, while `Some([])` (wiring and nothing selected)
is a durable choice of none. `tasks` retains independently admitted
fixture and expected-file bytes. `rollout` and `rollout_host` run fresh ordinary
coding runtimes with native aggregate guards and actual composition digests;
unknown billing reservations remain debited across both comparison arms. The
guard debits the target's worst case before every attempt and, once the
gateway's settlement observer reports how the attempt ended, replaces it with
`rollout.attempt_charge` of that settlement; its pure `rollout_host.Ledger`
(`open_ledger`, `reserve`, `settle`, `remaining`, `charged`), keyed by the pump
process that asked, is the **one source of a trial's charge**: the step hands
the fold `charged` (the summed usage records and the clipped reservation of
every unmeasured attempt, open reservations included) and never a second figure
read from the transcript, so the fold's allowance after the step is the guard's
remaining allowance by construction. `reserve` pins each attempt's output
ceiling to what the allowance has left, so a target whose whole ceiling does
not fit the door's caps still runs. A request outside a turn, a response the
runtime never committed and an attempt that never settles are charged once,
there; `cross_check` reads the session's own usage ledger back as a tripwire
and fails the step when it exceeds the guard's charge. A `Trial(_)` session runs no side work at all (`serve.side_work`: no
glance loop, no block summarizer, no side-query machine), because side work is
not the task under comparison and its spend would move the verdict.
`rollout_host_test` runs the parity property through the real fold
(protocol-change/100, the refund addendum).
`rollout.Limits.samples` runs K independent samples of every task per arm
through the same budget, and `rollout.Trial.score` answers a `rollout.Grade`
(reward, sub-scores, side information, the verifier) that `verdict` reads against
`rollout.pass_threshold`; `fixture` grades files only after witnessed retirement
and names the first differing path. `serve.trial_settings` is the one trial
recipe, `@internal` so an evaluation instrument opens the same fresh jailed
session the governed opener does; it takes the trial tag as a parameter and the
governed opener mints that tag from production entropy. `trace` retains bounded,
scrubbed native branch observations and operator outcomes. Read
[the evolution architecture](../../docs/architecture/evolution.md) and
[protocol-change 068](../../protocol-change/068-runtime-evolution.md).


## State-preserving component upgrades

Staging is two halves. `machine/local.stage_candidate` takes an approved
`record.Candidate` and answers an `evolution/staged.Staged`: manifest name,
selection, declared tools, hook events, an `invoke` closure into the satellite,
`inventory`, `retire` (stop the host, then close the plane) and an optional
`Upgrade`. It holds no catalogue, no hook bus and no `live` type, so an executor
can hold one. `machine/local.generation_of` is the orchestrator's half: it
starts the hook bus over `invoke`, puts `store.authorized` in `validate` and
`store.approved` in front of an upgrade's `prepare`, and prepends the bus close
to `retire`, so retirement runs bus, host, plane. An upgrade's successor reuses
the predecessor's bus. `machine/local.open_plane` (moved from `serve`) opens a
check's effect plane, and `wiring.context_for` is the revalidate-and-widen half
of `run_workspace_tool`.

`evolution/live.Generation.mode` distinguishes `ReplacementOnly` from
`Stateful(prepare)`. A `PreparedUpgrade` carries the successor generation,
publication callback and unpublished compensation callback. The live owner
holds the selection transaction until every outstanding invocation lease is returned.
`evolution/stateful` attaches an `Upgrade` to a `Staged` value and takes the
candidate it is handed; it keeps the existing jailed hosting and retirement
capabilities while compiling the approved successor into an inactive fixed
namespace. Its reserved control calls prepare, publish or abort the exact
transition. A published downgrade migrates current state; it cannot restore
an old snapshot after new work has been acknowledged.

`extension/live_contract` decodes the optional `[live]` table and checks the
migration module's transitive pure import closure. `extension/install` builds
the trusted live entry point after normal source admission. Neither authored
source nor an extension approval grants access to the native core loader.

`upgrade/control` is a supervised sibling of `scratch`. Its native
`evolution/control.Seam` accepts only `access.Owner`, queues one managed
operation at a time, and exposes receipts through `core_status`. `serve`
composes this door with the optional authored-evolution door. Artifact fetching
and component suspension run outside the gateway actor; an acknowledged
operation survives the CLI connection that submitted it.

`upgrade/source.Artifact` is opaque. The production resolver accepts only the
fixed Loom release origin and verifies manifest identity, module size and
SHA-256 before constructing it. `upgrade/slots` owns the VM-wide fixed module
namespaces and tracks actual scratch actor PIDs. Different bytes cannot
replace a slot still used by another actor. `upgrade/controller` retains
suspend/resume custody and uses weft managed tasks for migration. The typed
`upgrade/state` ABI preserves scratch entry limits, accounting, mailbox and
inbox while replacing reviewed callbacks. A fresh `Permit` binds expected and
target identities to one transition and deadline.

The minimal `internal/ffi_upgrade` boundary supplies verified Gun transport,
BEAM module loading and OTP system calls that the Gleam libraries do not
expose. It accepts fixed component slots rather than arbitrary module names.
Read [component upgrades](../../docs/architecture/live-upgrades.md) and
[protocol 069](../../protocol-change/069-state-preserving-component-upgrades.md)
for the authority boundary, operator workflow and acceptance criteria.


## LSP query handle ownership

`lsp/manager.Manager` retains reachability, workspace/server identity,
search, protected paths, timing and display roots. Its caller-side handle
excludes `Backend.connect`; the manager actor and keeper retain the full
configuration and perform transport startup. Every query and stop still
resolves the same restartable address and uses the original bounds. The
capture regression grows only connect's environment and requires both the
handle and its eight door callbacks to remain the same flat size. The returned
server transport projects the abort callback and step identity before retaining
its abort closure; environment lookup stays with preparation, tested by growing
only its captured payload through the scripted enforcement probe.

## Context observation and router capture

`context_view.reader` projects the immutable tool registry into a private
name-keyed table containing only names, descriptions and schemas before
constructing the hub's session-lived reader. Every observation still captures
the current strand configuration and leaf together, then selects active tool
names from that configuration. Sorting, deduplication, missing-name omission
and duplicate registration replacement retain their existing semantics.
`serve` also projects the fallback context window and compaction settings
before retaining the reader. The public `read` and `inventory` adapters share
the projected implementation; the production reader projects once at boot.

`serve.with_code_mode_peers` retains the preceding `wrap_router` function
before composing the peer router. It calls that wrapper first and binds peer
access to the launching request's strand. The returned host still owns its
execution configuration, but the router callback no longer duplicates the
unrelated configuration in its environment. Capture-size regressions grow
unrelated executor or host payloads and require both readers to remain the
same size. Behavioral assertions independently pin observation and routing.

`codemode.serving` also fills `Config.strand_tools` from the Agency's `holds`
for every seam selection, and the execution configuration turns it into
`tool_gate.precheck` on the satellite host. The precheck runs in each call's
worker and refuses a capability whose authorizing tool (`codemode/tool_gate`'s
table: `bash`, `fs_write`, `fs_edit`, `job_*`, `schedule_*`, `agent_*`) the
calling strand's durable active list lacks. `None` means no messaging plane
and no check. The extension dispatch host is a separate configuration and
never installs it. `agency.holds` returns `ToolNotHeld` only for a tool
absent from a readable list and lets `AgencyUnavailable` and `PlaneFailed`
flow through.

`async_codemode.launch` likewise projects the preceding router before
constructing the execution's wrapper. Its admitted work closure retains the
prepared configuration once; the wrapper adds no path to the original host
configuration. The regression observes the actual `async_runs.Launch` message
after a process copy, grows an unrelated entropy payload, and requires exactly
one payload's growth while preserving the execution identity and deadline.

## Gateway membership and restart captures

The gateway projects `Options.registry` into a private name-keyed dictionary
before building its actor state. That state distinguishes an absent registry
from a configured empty registry, lists sorted registered names, and validates
operator selections and history-tool availability without keeping tool
executors in this slot. Public startup options still accept the same registry
used by the runtime effect surface; execution remains owned by that surface.

The async-run and hub child-start callbacks project their heartbeat, session,
workspace, catalogue, remote reach and code-mode refusal inputs before
constructing the restart specification. Those callbacks retain the runtime inputs they require,
but no longer add a path through the complete startup `Settings` record.
`owned_assembly_test` verifies this on actual service supervisor state while
preserving custody retirement and lease release. These memory regressions count
flattened reachable terms, not physical retained heap or resident memory.
The model-facts callback projects only model entries before closure construction,
so unused catalogue profiles and server configuration do not enter provider and
compaction-hook copies. owned_assembly_test varies valid unused profiles while
checking the real runtime Effects graph, model admission and missing-model fallback.

## Transfer captures and a slow storage actor

`begin_transfer` does not wait for storage. It starts a one-task weft run
whose task calls `snapshot_reader.capture`, so the run owns the reply subject
and the five-second deadline, and the answer returns to the hub as
`CaptureReported` through the pending entry in `State.captures`. The entry
holds the request's reply capability, because `request_frame` clears the
connection's own copy when it returns. A late reply goes to a task that has
already exited, so it is never an unexpected message in the hub's mailbox, and
the hub keeps serving every other attachment while one capture is outstanding.

`reader_failed` fences the hub (`ReaderPoisoned`, every attachment closed, the
incarnation's stop capability invoked) only for `snapshot.ReaderUnavailable`,
which `storage/internal/snapshot_call` reports when its monitor sees the
storage actor die. `ReadTimedOut` is only a deadline. It refuses the one
request in band as `snapshot_failed` ("retry the request"), drops that
transfer, and leaves the attachment open for the client's retry. The cost is
that a storage actor which is alive but never answers no longer retires its
session by itself; each retry queues one more capture behind it, bounded by
the one request a connection may have in flight. The goal, advisor, block
summary and notes reads still call `capture` from the hub's own process, so
they can still receive a late reply there; they take the same refusal.

## Provider observation capture

Admission checks the selected model's image-reading capability before asking
for image classification. Image-capable identities, including the existing
unknown-model fallback, need no operation or transcript reads for this routing
decision. Text-only identities retain the durable projection and admitted-batch
checks which keep image-bearing continuations on the vision route.

`wiring.request_image_classifier` projects the session before constructing
the callback used by `serve.summary_tap`. The dispatcher and the block summary
observer still classify the current context and immutable admitted prompt
batch with one implementation. The observer carries no tool registry or
executable tool callbacks. Its flat copy cost must stay unchanged when an
unrelated registration's run payload grows; `wiring_test` pins that property,
and `vision_test` covers held image batches and their continuations through
the classifier.

`wiring.build_effects` separately projects `ProviderRouting` and
`ProviderConfiguration` before retaining provider callbacks. The latter carries
the session, pinned system prompt and a name-keyed table of `model.ToolSpec`;
tool executors, requirements and environment remain in `Effects.tools.run`.
The table comes from the same immutable registry used for execution. Each
request's durable active names still control selection, sorting, deduplication
and omission of unknown names, so prompt cache prefixes and authorization
remain unchanged. Public request and target helpers retain their signatures and
use the same projected implementations as the production surface.

`Effects` is copied into every process and supervisor child specification
that holds a session's runtime, and a closure over `wiring.Config` puts a full
copy of the tool registry into each one. `client/serve` therefore builds its
effects with `wiring.build_effects_held`: the `run` slot captures only the
address of a `client/tool_holder` process, which keeps the one `Config` and
hands it back to each tool run (`run_tool_held`). A holder that is gone or does
not answer inside five seconds yields an in-band `ToolCompleted` failure, never
a crash. The holder is published to custody as `instance_owner.ToolConfig`
before `api.open_published` and retires directly after `Runtime`, because
tools run until the runtime drains. `build_effects(config)` keeps the capturing
closure for tests, the scripted demo and extension hooks.

## Layering on `harness` (issue #1030)

The provider-routing core of `client/wiring` lives in the `harness` package
(`packages/harness/CLAUDE.md`, `docs/design-notes/harness-extraction.md`), which
imports nothing from this package so a program can embed a session without the
daemon. `wiring` builds `harness/provider.Provider` and `harness/routing.Routing`
from its `Config` (`provider_configuration`, `provider_routing`) and keeps every
public name as a one-line delegation, so the suites that pin routing, fallback
order and admission run unchanged. What stays here is daemon-specific: `Config`,
the compaction hooks and the notes checkpoint they read, `run_tool` with its
`Authority` and `WorkspaceView` halves, `run_placed`, the escalation seams and
the holder.

- **The daemon builds the unchecked floor.** `harness.new` refuses a gateway
  which does not route the role and a non-positive fallback; `wiring` does not
  call it, because several fixtures assemble a gateway which routes only part of
  the roles and that is a runtime condition (`resolution` answers
  `ModelUnresolved`) here. Do not route the daemon through the checked door.
- **`catalog.ImageReading` stays the catalogue's.** `wiring.lookup_of` maps it
  onto `harness/model_facts.ImageReading` at the one place the facts closure is
  handed over, because a Gleam alias does not re-export constructors and
  `catalog.TextOnly` is the spelling of the `vision` key throughout the parser
  and the tests.
- **`client/notes.strand_of` delegates** to `harness/session_read`.
- **Compaction hooks call `harness/admission.admit` and
  `harness/routing.resolution`** where they called private copies, so admission
  cannot drift between a daemon session and an embedded one.

## Code-mode alternatives on direct tools

`contributions.built_in` appends a concrete capability call and result shape to
`fs_read`, `fs_write`, `fs_edit`, `grep` and `bash` descriptions when code mode
is wired. Each hint requires both the module in the default seam's import
allowlist and the call in its serviced capabilities. An alternate seam alone
cannot justify a call that omits the seam argument. The tool-index snippets
retain their direct contracts; the descriptions carry the alternatives once.
Text reads omit image blocks, windows and anchors; capability edits use unique
string replacements; `proc.run` is foreground argv execution without shell
expansion. The native tools' schemas and execution remain unchanged.

## Operator startup diagnostics

Protocol 055 records the bounded operator diagnostics contract. The manager's
`StartFailed(reason)` retains one line of at most 2048 UTF-8 bytes in the
existing capacity-capped operation memo. Both session builder errors and
failed domain construction memo the initiating session operation before
cleanup; `daemon/server.dispatch` sends that reason only after epoch and
session authority checks for `operations.get`. Exact failures precede live
`Stopping` status while retirement holds the reservation; next admission
clears the old memo before builder publication. The log retains the domain
failure class and adds the same bounded configuration reason. Retirement
still owns replacement permission; a diagnostic is never custody evidence.

`serve.extension_registrations` returns the successful registrations and
bounded refusal notices from the same discovery. `gateway.with_extension_refusals`
captures at most 32 notices of 2048 bytes in `Options` and actor state;
`captured_transfer` includes them in `tool_availability.extension_refusals`
for every authenticated snapshot. Assembly reports up to 32 refusals, or the first 31 and an
explicit `loom ext list` overflow notice. Reinstall guidance follows the
existing remove-then-install policy. Refused extensions register no tools.

`hookrunner.settled` preserves broker failure text in bounded stderr while
keeping exit 1 and empty stdout. A degraded execution includes the exact
enforcement entries; a timed-out or cancelled degraded execution instead
returns `WallCancelled` with both streams empty. `hook_diagnostic_test`
proves these outcomes through the real broker and helper wire protocol,
independent of host enforcement availability.
This proof ends at `hookrunner.Outcome`: existing compatibility consumers
may discard exit-1 stderr. Transcript or debug-log delivery through those
consumers is not established, and their decision policy is unchanged.


## Remembered permission decisions

`permissions` owns `fact.custom/client/permission_grants`, separate from the
existing-directory additions. It accepts canonical readable/writable paths,
including exact files that do not exist yet, and full network access. Every
other grant type remains once-only, except exact-action session wall consent
described below. `gateway` validates the displayed action,
sequence and echoed subset before preparing a union of those echoed grants.
The runtime atomically commits that fact and approval under both expectations.

`wiring.run_tool` is `read_authority` followed by `run_workspace_tool`.
`read_authority` reads the stored directory additions, standing grants and
exact-action consent from the session store and never touches the filesystem
(`directories.read_stored`, `permissions.read_for_stored`); the result is the
plain-data `wiring.Authority`. `run_workspace_tool` revalidates it against the
local filesystem (`directories.revalidate`, `permissions.revalidate`), then
widens the policy and dispatches, taking only a `WorkspaceView` of the `Config`
plus the two owner functions (`refused`, `output`). The fused `directories.read`
and `permissions.read_for` remain as compositions for other callers. The
split is what lets a workspace on another node run the second half. It
validates and snapshots remembered grants once. Their path
component joins explicit native access; their path and network component joins
the jail policy. Protected writes remain denied. Reopening the session restores
this authority, while a paused call resumes with its consumed call approval and
already-running jobs keep their earlier snapshot. A malformed fact or retargeted
canonical path refuses dispatch. See protocol 041.


## Session directory authority

Production retains a projected `api.FactHandle` in the directory supplier
before constructing the hub's restart callback. `directories.admin_with_facts`
owns only that supplier, workspace and protected paths for mutation; its
readback callback owns Storage alone. The gateway still owns Runtime for
execution. The existing `admin` constructor acquires its Runtime lazily after
filesystem validation and projects the handle when called, preserving its
unavailable behavior. Conditional commitment and authenticated origin follow
the same path for both constructors.

`directories` owns the reserved `fact.custom/client/directory_access` record.
The operator gateway accepts `set_config.add_directory`, validates the real
existing directory and enforces protected paths for write additions, and commits through
`api.put_reserved_fact_expecting`. The recorded origin attributes the change.
Observers cannot mutate it, and model fact writes cannot name the reserved
key. Directory additions survive reopening the session; unreadable, malformed
or retargeted state refuses tool execution.

`wiring.run_tool` captures additions once and derives the jail policy and
native `directory_access.Access` separately. Jobs receive the invocation's
captured policy through `jobseam.Door.start` and `jobs.Request`; they do not
change when later tools receive new access. Code-mode filesystem and search
closures capture explicit native roots plus consumed call grants. Installed
extensions retain their separate installation authority.


## Streamed response handoff

Provider observation identities include the reserved response entry for
generation and poll requests. The runtime supplies that ID from its durable
intent; `gateway.request_identity` never mints a replacement. This lets the
terminal distinguish provider completion from the delivery of its saved answer.
See `protocol-change/036-stream-response-handoff.md`.

## Web view (`loomd --ui`)

`protocol-change/051`, its operator addendum, and ADR-014. `daemon/main`
parses `--ui` into `Config.view` (`ViewOff | ViewOn(origins)`). With it, `run`
starts `daemon/ui_sessions` and passes `server.Ui(sessions, origins, upgrade)` to
`listen_serving`; without it `server.Config.ui` is `None`, every `/ui` path
is a 404, the control `hello` has no `ui` field and `ui.link` answers
`unavailable`.

Remote origins (protocol-change/052, as built in its addendum).
`daemon/ui_origin` parses `[daemon] ui_origins` into opaque `Origin`s
(`https` only, host and optional port, no path, query, user information or
loopback host; lowercased, port 443 dropped; at most `max_origins`), read
once by `prepare_startup` into `ViewOn(origins)`; a list without the view, or
a bad entry, refuses startup naming the entry, and `limits.from_fields` runs
the same parser for the catalogue. The listener stays loopback-only:
`daemon/listen_address` owns the one grammar (`127.0.0.1:port` or
`[::1]:port`) that `--bind` and `[daemon] bind` are both read with. `ui_http.page_origin(request, ui.origins)` is
the host check: `Loopback(host)` or `Remote(origin)` or `403`, never reading a
forwarded header. `server.web_view` hands that `PageOrigin` to every handler,
and it alone chooses the socket's `Origin` rule (`origin_matches`), the cookie
names (`loom_ui`/`loom_login` or `__Secure-loom_ui`/`__Secure-loom_login`,
`Secure` on remote, keyed paths kept on both), the policy's `ws://` or
`wss://` (`socket_origin`) and `PageGrant.address` (`ui_http.address`). The
`hello`'s `ui` object carries `origins` when any is listed. `ui.link` with
`"device": true` parses to `protocol.DeviceLink(page)` and mints with
`ui_sessions.mint_carried`: a `Home`, `Remembered`, `Fresh` ticket living
`device_ms`, with no page deadline and no parent login.

- `daemon/ui_project`: derives each workspace's project for the web view's
  lists, with no cache and no process. `locate(workspace)` reads
  `<workspace>/.git` through one `file_info` (which follows symlinks): a
  directory is a plain checkout (the workspace is its own project); a file of at
  most 4 KiB is a worktree's `gitdir: <repo>/.git/worktrees/<name>` pointer,
  followed to the main repository (a bare repository's common directory is its
  own project) and accepted only when git's backlink
  `<repo>/.git/worktrees/<name>/gitdir` (same size cap) names this workspace's
  `.git`, so a hostile `.git` cannot claim someone else's repository. Anything
  else is `None`. Plain Gleam and `simplifile`, no FFI. `ui_socket.with_projects`
  maps it over the entries: inside the session page's list task
  (`listed_task`), and, for now, beside `home_listing` in the home's `sessions`
  closure, which moves into the home's read task with it. The field is in
  process, not on a wire, so no protocol addendum.
- `daemon/ui_sessions`: one `weft/actor` owning the ticket table (60 s,
  single use) and the UI-session table (8 h), both keyed by the SHA-256 of
  the secret. A `Grant` carries a `Scope` (`Session(id)`, `Home` or `Admin`,
  protocol-change/065), the minting credential's digest, the principal, the
  page's `ceiling` (`Observer` unless `ui.link` named `page:"operator"`), a
  `Reach` (`OneSession | Workspace`), an `Origin` (`Fresh | Resumed`) and a
  `Remember` (`Remembered | Forgotten`) (protocol-change/065, PR 8). `ui.link` without
  `session_id` mints a `Home` grant; the home routes (`ui_http.HomeExchange`,
  `HomePage`, `HomeSocket`, `server.home_grant`/`home_socket`) and
  `ui_socket.upgrade_home` serve it, a home living `ui_sessions.session_ms`.
  The router hands each page's `grant.reach` to `ui_socket.upgrade` and
  `upgrade_home`, which build the page's `Standing`, and every ticket a page
  mints carries it. The admin page's three routes (`server.admin_grant`,
  `admin_socket`, `Ui.admin`, `AdminAttachment`) check the cookie's grant is of
  the `Admin` scope and its credential authenticates as the owner at every
  request, and `ui_socket.upgrade_admin` serves it.
  Redemption is one message: it spends
  the ticket, answers `UnknownTicket` or `OtherScope`, and mints three
  secrets, ending no other page except the principal's oldest when it
  already holds `max_pages` (four, `ending.max_pages`) live pages for the
  session (each `Page` carries a serial for the order, since the clock can
  tie; an expired page is not counted), the cookie, the page key and the nonce, keeping only their
  digests in an opaque `Page`. `keyed` and `admits` compare a presented
  key or nonce by digest in constant time. `still_open` is the check an
  open page runs with every frame. `actor.periodic` sweeps; every read
  checks the deadline itself. It also holds each page's reader of its images
  (`register_images`, `images`; protocol-change/051, the addendum on images):
  the page socket registers, under the page's cookie, a function that asks its
  own component, and the image route reads it back. It is found only through a
  live UI session, is replaced by a reload's new socket, and is dropped by the
  sweep with the page.
  The browser login (protocol-change/065, PR 8) rides on the same table. A
  `Remembered` ticket (`loom ui`'s home, a device link) sets a login when it is
  exchanged: `server.entered` is the one function that builds a redeemed ticket's
  response, and it asks `ui_login.issue` for a token and a catalogue row, sets the
  `loom_login` cookie and the login's key and nonce in the body, and attaches the
  login to the page (`attach_login`). Every ticket carries the `Issuer` (the
  login's fingerprint, expiry and key) of the context that minted it
  (`mint_in`, `mint_device`, `mint_resumed`), so a page knows its login
  (`login_of`), a device link inherits the issuing login's expiry, and a chain of
  switches neither loses the login nor becomes fresh: `Origin` is carried onto
  every ticket a page mints. A device link's ticket lives `device_ms` (ten
  minutes). `Exchange` (`SessionExchange(id) | HomeExchange | AdminExchange`) names which
  exchange a ticket is redeemed at. `ui_socket.fresh_home(reach, origin)` is the
  one rule for who may open the admin page and refuses a `Resumed` home; the
  admin page's sign-in reads and `RevokeSignin` run beside its other changes
  (`admin_logins`, `revoke_signin_for_admin`), and its ticket carries the
  pressing page's login so it marks "This browser".

  An `Admin` page (the fifth addendum) lives `admin_ms` (fifteen minutes, never
  more than `Settings.session_ms`) and is counted against `max_pages` apart from
  homes and sessions; its ticket redeems only at the admin exchange.
  The same actor keeps the page-minted
  invitations' allowance, which the admin page's invitations, rotations and raised
  roles share with the session page's invitation control: `reserve_invite` and `release_invite`, keyed by the
  credential's fingerprint and not by any page, at most `invite_limit` (three)
  in any `invite_window_ms` (an hour, the claim's own lifetime), counted and
  taken in one message. A refusal answers the wall-clock Unix time at which a place
  frees (`Error(free_at_ms)`, the `invite_limit`-th newest reservation's instant
  plus the window, carried from the monotonic clock to the wall clock), which the
  admin page words as the count and the UTC time (`grants.TooMany`).
- `daemon/ui_login`: the daemon's half of the browser login (protocol-change/065,
  PR 8). `root_key(state_root, registry)` reads `browser.key` through
  `host/login.probe_root` or, when it is missing, revokes every login row
  (`manager.revoke_all_logins`), logs `daemon.logins_revoked` and only then writes
  a new key (`write_root`); a key that is present and wrong refuses `--ui`.
  `issue(root, registry, grant, parent, now)` draws the login's identifier, key
  and nonce, signs the token, writes the row (`manager.issue_login`, whose digest
  is `access.browser_digest(login.row_digest(id))`) and answers `Minted`;
  `parent`'s expiry becomes the new login's, and `issued_by` its fingerprint.
  `resume(root, registry, cookies, key, nonce, now)` opens each cookie value in
  turn (`login.open`: parse, chain, caveats, key, nonce, clock) and only then
  asks the registry (`manager.resume_login`: the row is active, of kind
  `Browser`, and the token's principal). It logs `daemon.login_issued`,
  `login_resumed` and `login_revoked` with the fingerprint and never a token.
  `server.login_resume` is the `POST /ui/l/<key>/home` handler: sender
  (`ui_http.same_origin_post`), declared form (`form_declared`), a `Control`
  parser permit, the body's `nonce`, `ui_login.resume`, then a ticket minted and
  redeemed in the same request (`Resumed`, `Forgotten`); a login narrowed to a
  session mints a `Session` page of that session (`OneSession`) and never a home.
  `GET /ui/l/<key>/home` is `page.login_page`, served under `form-action 'self'`.
  `claim(root, registry, claim_digest, name, now)` is the browser claim's side
  (PR 9): it draws a login, binds its row to the claim with `manager.claim_login`
  (an `Operator` login ending thirty days out, the name in the same transaction),
  and only then signs the token for the principal the catalogue names. The route
  is `server.claim_submit`: `same_origin_post`, `form_declared`, the body
  (`ui_http.posted_claim`), the token's shape (`host/claim.validate_token` on the
  trimmed value, before any lookup or permit), `root.acquire_claim` (one
  reservation per claim, as `/v2/claim`; a second post in flight is 409),
  `ui_login.claim`, then a `Home`
  ticket (`Fresh`, `Operator`, `Workspace`, `Forgotten`) minted and redeemed in
  the request, the login attached to the page, and `server.enter_response` (the
  half of `entered` that writes the cookies and body) sets it. A refusal is the
  claim form again under `form-action 'self'` with one fixed paragraph
  (`page.ClaimNotice`); the success is under `form-action 'none'`.
  `ui_sessions.Settings.wall` is the wall clock a ticket's login expiry is
  compared with, since `now` is monotonic: a `Remembered` ticket whose login has
  ended is `UnknownTicket` before it makes room; a `Forgotten` one is not held to
  it.
- `daemon/passkey` (protocol-change/127): the WebAuthn checks as pure functions of
  bytes, with `kryptos` (a direct dependency of `client`, so `conformance` and
  `eval` list it in their manifests) for the P-256 key and the ECDSA verify and
  no `@external`. `challenge_of` reads the challenge out of client data;
  `verify_assertion` checks `webauthn.get`, the issued challenge, the page's
  origin byte for byte, the relying party hash, the user-present and
  user-verified flags, a counter that rose (zero beside zero is accepted) and the
  ES256 signature over `authData ++ sha256(clientData)`; `verify_registration`
  does the same for `webauthn.create` with the attested credential id compared
  and no signature (attestation `none`), and refuses any key that is not 91 bytes
  of P-256 `SubjectPublicKeyInfo`.
- `daemon/ui_passkey`: what the router does with a passkey form once the request
  is checked. `sign_in` spends the challenge (`ui_sessions.answer`, which must be
  a `SigningIn` one), finds the passkey (`manager.find_passkey`), requires the
  owner, verifies, records the counter and sets a login (`ui_login.passkey`);
  `register` spends this principal's `Registering` challenge, verifies, and
  writes the passkey through `manager.add_passkey`, which re-authenticates the
  caller as the owner. `may_register` is the router's test of a page: the owner's
  `Home`, `Operator`, `Fresh`. `server.signin_page` and `signin_submit`,
  `passkey_page` and `passkey_submit` are the four routes (`ui_http.SigninPage`,
  `SigninSubmit`, `PasskeyPage`, `PasskeySubmit`); a passkey sign-in opens a
  `ui_sessions.passkey_origin` (`Resumed`) home and sets the login cookie through
  `enter_response`. `ui_sessions` holds the challenges (`challenge`, `answer`,
  five minutes, at most 64, the oldest replaced at the bound). `ui_socket`'s
  `home_passkeys_capability`, `passkeys_read` and `remove_passkey_for` are the
  home's side: the capability is the owner's `Operator` home's and carries the
  registration link only for a `Fresh` one.
- `daemon/ui_http`: pure checks. `route` also routes the admin page's three
  (`AdminExchange` at `/ui/admin?ticket=`, `AdminPage`, `AdminSocket`) and the
  claim's two (`ClaimPage`, `ClaimSubmit` at `/ui/claim`); `posted_claim` reads
  the form's `token` and optional `name`, each once and no other field. `route` (the exchange at
  `/ui/sessions/<id>?ticket=`, the page at `/ui/p/<key>/sessions/<id>`,
  its socket at `.../ws` with the `csrf-token` query, and five assets),
  `page_origin` (over `loopback_host` and the listed origins),
  `exchange_allowed` and `navigation_allowed`
  (`Sec-Fetch-Site` is `none` or `same-origin`), `ConfirmedExchange(exchange)`
  for a `POST` to `/ui/sessions/<id>`, `/ui/home` or `/ui/admin` (the press on
  an exchange's confirmation) with `posted_ticket` reading its one `ticket`
  field, `origin_matches`, the
  `loom_ui` cookie (`HttpOnly`, `SameSite=Strict`, `Path=/ui/p/<key>`;
  `__Secure-loom_ui` and `Secure` on a listed origin) and
  `secured`, whose `Referrer-Policy: no-referrer` is load-bearing. Every
  origin-dependent function takes the `PageOrigin` the host check returned. `route`
  also routes `Image(key, id, ref, position)` for
  `/ui/p/<key>/sessions/<id>/image/<ref>/<position>` (a name of digits, `.`,
  `~` and `-` up to 48 characters, and a position below `max_position`;
  anything else is `Unknown`).
- `daemon/ui_assets`: the page's stylesheet, bootstrap scripts and client
  components' bundle (from `web_view`'s `priv/static`, `page.static_file`,
  built from `web_client` by `make gen-client`) and Lustre's client runtime
  (from `lustre`'s `priv`), read once by `main` when `--ui` is on and held
  in `server.Ui`. A release that lost one refuses `--ui` at startup; a
  request never touches the disk.
- `daemon/server`: routes in 051's order of checks. The exchange answers
  200 with the keyed path and the nonce in the body, never a redirect. All
  three exchanges go through `offered_exchange`: a `GET` whose
  `Sec-Fetch-Site` is `none` or `same-origin` redeems at once, and any other
  (a phone's camera, a QR scanner or a chat app opens links `cross-site` or
  with no header) gets `confirm_exchange`'s document instead, which
  `ui_sessions.preview` describes without spending the ticket and which holds
  one `OwnForms` form posting the ticket in a hidden field.
  `confirmed_exchange` accepts that post only under `same_origin_post` and
  `form_declared`, and both paths redeem through `redeem_ticket` and
  `entered`, so cookies and logins are set the same way (051, the addendum on
  links from another app).
  `page_grant` re-checks the cookie, its key, its session, and
  `manager.authenticate` and `session_authority` for the minting
  credential on every request. The socket also requires the nonce, then
  goes through `resident_upgrade` with `PageRole(ceiling)`, which caps the
  attachment's authority with `ui_relay.capped` and admits it with that
  role's parser permit. `UiLink` mints a ticket for a member of the
  session. The image route (`web_document`'s `Image` arm) requires a fetch
  site of `same-origin` or `none`, then `page_grant`, then the page's registered
  reader, and answers what `web_view/image.serve` allows: 200 with the checked
  type and the view's headers, 404 for an image the page did not draw or a page
  with no reader, 415 for a type or bytes that are not a raster image and 413 for
  one over 20 MiB. `Ui.upgrade` takes the registration function as its fourth
  argument, ahead of the ceiling.
- `daemon/upgrade_log`: the record of an upgrade the daemon itself slowed
  or refused. `server` times each root and registry question on the way to
  an upgrade (`ready`, `authenticate`, `session_authority`, `get`,
  `resolve_incarnation`, `acquire`) and writes `daemon.upgrade_slow` for a
  step of 250 ms or more and `daemon.upgrade_refused` when the daemon was
  the one that could not answer, including a session that is not resident
  (the 409). A socket closed before its first frame writes
  `daemon.socket_closed_early`. Lines carry a route class, a step and a
  fixed reason, never a credential, key, nonce or ticket.
  The `component_start` step distinguishes an initializer timeout, refusal or
  exit before callers reduce it to a retryable page ending. Free-form startup
  errors are omitted because they may contain application data.
  `page_request_failed` additionally writes `daemon.page_request_failed` with
  session/connection identifiers, elapsed request time, request bytes, the
  gateway reason and diagnosed ending. `page_ended` writes
  `daemon.page_connection_ended` with the boundary that ended the relay. Neither
  contains a command frame. Gateway request timeouts and dead processes have
  distinct reasons (protocol-change/097).
- `principals.rename` (protocol-change/065, the tenth addendum): `protocol.RenamePrincipal`
  decodes an optional principal, an unjudged name of at most 1024 bytes and the
  epoch; `server.dispatch` answers it through `manager.rename_principal`, one
  registry turn that authenticates the caller and epoch, lets a member name only itself
  (the owner any principal), applies `storage/access.rename`'s claim-time name rule and
  drops the authority memo. A refused name is `invalid_name`. `ui_socket.rename_self_for`
  and `rename_for_admin` are the home's and the admin page's daemon checks;
  `home_rename_self_capability` hands the home its capability, and `home_event` admits a
  `submit` beneath `home.signins_path`.
- `daemon/ui_wait`: how a live relayed page waits out a dropped link without ending its
  socket. `ui_socket.report_ending` turns a `Retry` ending (`web_view/ending.close`) into a
  `Held` signal after the quarter-second grace. The socket stays open, so the component keeps
  its last cut, and `ui_wait.start` runs one weft run (`poll.until_on`, `Doubling` from 1 s to
  8 s, bounded by `max_wait_ms`, the eight hours of a UI session) that asks
  `top_relay.placements` through `reach_of`, after `checked` has tested the page's own
  standing (`still_open`, so a revoked page closes at the next ask), and a page whose attach
  was refused as a wait pauses first (`Lead.PauseFirst`). It sends `Stop(Retry)` once, when the box
  answers, so an outage makes one abnormal socket exit (mist closes with 4000 only from
  `stop_abnormal`) and not one per browser retry. `ui_wait_test` pins when `done` is called.
- **The Insights pane's events** (protocol-change/051, the addendum "the Insights pane's keys and menu"). `ui_socket.home_admission(rename, creating, administering, insights)` chooses a home's frame check from the capabilities the page is handed, and `upgrade_home` hands `admit_home` the same `Option(insights_pane.Insights)` for `Start.insights`, so the socket and the page cannot differ; the value is `ui_socket.home_insights_capability`, `None` while `[insights] development` is off. A home that holds it takes `home_accepts_with_insights`, `home_owner_accepts_with_insights` or `home_admin_accepts_with_insights`: what the plain one takes, and at a path beneath `home.insights_prefix` (`insights_path` and a carriage return, the separator Lustre puts at a `Map` boundary) a `click`, a `keydown` (a frame of exactly `kind`, `path`, `name` and `event`, and an `event` of exactly the seven `insights_view.key_fields`, the key and tag name at most 32 bytes) and a `change` (an `event` of exactly `target.value`, at most 136 bytes). Any other member, type or event name there drops the frame, and a batch holds at most one `keydown` and one `change` (`Verdict`). `ui_socket_test` pins each shape and refusal.
- **The home's Insights capability** (protocol-change/051, "Connecting the daemon"). `server.home_insights` builds `HomeAttachment.insights`, an `insight_home.Daemon`, only with the flag on: closures over the Insights door for the page's credential, plus the activity rows' approval counts. `ui_socket.home_insights_capability` joins it to the page's standing, session list, attention and saved reads and hands `insight_home.capability` to `admit_home`. The capability's `inbox` closure is the same load as `read`, for the inbox's threads and Updates rows (`web_view` section "Insights in the inbox's threads"). `insight_home.load` makes at most 11 heads requests and rows for the places left of the 12 reads, lists unread wanted rows as failed, and says a session is not checked when its needs are not whole. `mark` and `caught_up` take one place of a second per-credential book (`insight_door.reserve_page_mark`, 12 in 4,000 ms); socket commands take none. `source` answers a failed read. `daemon_insight_home_test` and two `ui_route_test` cases hold it.
- `daemon/ui_socket`: the page's mist socket. Its pending phase owns the
  admission callback until the component starts; the serving handler retains
  no copy of that callback or its resolved runtime. The relay's repeated
  authorization callback captures only the registry, epoch, session,
  incarnation and credential digest. The real-upgrade regression in
  `session_socket_test` varies an unused runtime hook, bounds the owned
  socket's collected process capacity, the gateway attachment's flattened
  state growth and the observer component model's transport-callback growth,
  and witnesses relay admission and close cleanup. The pinned Lustre model
  excludes renderer caches whose startup sizes vary independently. The
  memory probe honors a retryable startup close through a bounded fresh
  connection, with a forced initial 4000 close on every measurement; final
  closes and malformed frames fail. Its memory bounds and deadlines are
  unchanged. A blocked-initializer test proves Lustre still reaps a timed-out
  component under its original start budget. The component's session-list and
  sign-in
  callbacks project registry and identity fields before construction, so they
  retain no attachment runtime. Each read still authenticates with the original
  credential. It transfers
  the permit in its first handler turn and starts `web_view/component` for an observer's
  attachment or `web_view/operator_page` for an operator's, with a
  transport over `ui_relay` whose `connect` returns at once, and with the
  session's catalogue name and workspace for the page's heading, from the
  registration the route read when it resolved the session
  (`server.Attachment.registration`), and a digest of that workspace path
  (`component.Start.workspace_digest`, the lower-case SHA-256 in hex) that
  the browser keys the reader's saved layout by, so a path is never an
  attribute or a storage key. An observer's
  socket forwards only the "Load older" click at `component.older_path`, the
  context breakdown's Refresh click at `component.context_refresh_path`
  (protocol-change/075), the chips, the Home button and a fold's divider
  and drops every other browser message (`observer_accepts`,
  protocol-change/051, the addendum on history paging); an operator's
  forwards only the
  click and submit events its page attaches (`operator_accepts`) and takes
  frames up to `operator_frame_limit` (12 MiB, which holds a draft and 8 MiB of
  images at their base64 size; an operator's page is admitted as
  `root.PageOperator`, charged `root.operator_peak`, 64 MiB, for a submit's five-copy peak; an observer's stays 64 KiB). It registers the page's image reader with
  `register` when its component starts (`Page.images`: a `lustre.dispatch` of
  `ImageRequested`, answered on the asking handler's subject within two
  seconds, and refused at once when the socket's process is gone). It closes on the relay's
  `Ended`, with the close code `web_view/ending.close` gives that reason (1000
  after a quarter second for an ending the person resolves, 4000, through
  `mist.stop_abnormal`, for one that may clear), and shuts the component down
  on close. The two failures in `admit` that are the daemon's alone (the
  permit's transfer, the component's start) also close with 4000, which
  Lustre's client runtime retries; a 1000 there left the tab empty for good.
  `upgrade` takes the ticket table's handle (`ui_sessions.Sessions`, which
  `daemon/main` holds), so an operator page can open another session
  (protocol-change/051, the addendum on switching sessions): the transport's
  `open` is `opened_for(role, ..)`, which declines an observer's page without
  asking, and otherwise `ticket_for(standing, tickets, open, target)` (a
  `Standing` is the registry, credential digest, principal, ceiling and reach of
  the asking page, from `page_standing` or, for a home, `home_standing`),
  which checks with the page's credential digest that the identity is a
  canonical session's (after `open()` says the asking page is still open, which
  also yields its deadline, carried onto the ticket by
  `ui_sessions.mint_before`, so a chain of switches never outlives the page it
  began from; `ui.link` tickets keep eight hours), that `manager.session_authority` finds the principal's
  membership in it and that `manager.get` reports it resident, then mints a
  ticket into the same table with the page's own principal, ceiling and reach
  (`sessions.Ticketed(path)`, else `Declined(NotHeld | NotRunning |
  Unavailable)`). `observer_accepts` still drops a click beneath
  `component.sidebar_path` and now also admits one at exactly
  `component.home_path`; `operator_accepts` admits any click, as before. A page
  of `Workspace` reach is handed `Transport.home` (`home_capability`), whose
  `home_ticket_for` checks the page is open and the credential still
  authenticates as its principal, then mints a `Home` ticket (`Workspace`
  reach, the page's deadline and ceiling, never remembered, `Declined(NoHome)`
  on any refusal). The home's socket takes a click beneath `home.table_path` or
  `home.sidebar_path` (`home_accepts`) and its `Start.open` is `ticket_for` with
  the home's `Standing`. A home also manages its principal's browser logins
  (protocol-change/065, PR 8): `signins_read`, `sign_out_for` and
  `sign_out_all_for` read and end the principal's own logins through
  `manager.signins`, `revoke_login` and `revoke_logins` (the registry applies the
  own-or-owner rule, drops its frame memo and answers the digest the page logs).
  Each revoke site then calls `ui_sessions.end_login(tickets, fingerprint)` (or
  `end_logins(tickets, principal)` for "sign out everywhere"): `sign_out_for`,
  `sign_out_all_for`, the admin page's `revoke_signin_for_admin` and the control
  command `credentials.revoke_login` in `server.gleam`. The table drops every
  page and ticket whose `Page.login` names the login (for the all form, whose
  principal matches and whose login is `Some`) and the call returns once it has,
  so the page's next check finds nothing and it ends as `PageEnded`. A page's
  own mints (`mint_in`, `mint_device`, `mint_before`, `Minter = ByPage`) are
  refused in the table's turn when the login they carry is held by no live page
  opened under the ticket's own credential (a page of the login bound to another
  credential, such as a resume redeemed after the revocation, does not count),
  so a revocation landing between a page's check and its mint leaves no ticket;
  `mint`, `mint_carried` and `mint_resumed` (`ByLauncher`) are not held to a page.
  `access.issue_login` also refuses a child login whose issuing login is on
  record as revoked. A page a
  `loom ui` exchange opened is bound to the bearer that asked for the link, so
  the row's revocation alone would not end it; a page with no login
  (`--no-remember`) is the bearer's and is not touched. `ui_feed.pump` also makes
  the page's check before it sends a piece, so a relayed page that ended during a
  held poll sends nothing (protocol-change/065, addendum of 2026-11-18). The
  home also has `device_link_for`, which mints the ten-minute `Remembered` device ticket for a
  `Fresh` home only, after `reserve_invite` mints the ten-minute `Remembered` device ticket for a
  `Fresh` home only, after `reserve_invite`; `device_capability` hands the control
  to a fresh home alone and the daemon refuses from a resumed one regardless.
  `home_accepts` also takes a click beneath `home.signins_path`. `Standing` carries
  the page's `origin` and `login`, from `server.PageGrant`, which the router builds
  from the grant and hands to both `upgrade` and `upgrade_home`.
  A saved session opens through `resume_for(standing, tickets, open, target,
  within:)` (protocol-change/065, the third addendum): the page open, ceiling
  Operator, a canonical identity, `session_authority` Owner or Operator
  (`NotOperator` for an observer member), `manager.open` (any refusal is
  `NotOpened`), a `weft/poll` over `manager.get` until `Resident` for at most
  `resume_wait_ms` (30 s), then `ticket_for`. `resume_task` runs it in a weft
  run of its own (one task, no deadline, `start_witnessed`, linked
  to the Lustre runtime that called) and returns at once; the task's last act
  is `deliver(answer)`, which the component dispatches as `Linked`. `resumed_for`
  is the socket's gate: an observer role is refused `NotHeld` before any task.
  `listed_entry` maps `Reserved` and `RecoveryBlocked` to `sessions.Blocked`
  and a `FailedStart` to `sessions.FailedStart(reason)`, which the home draws as
  "failed to start: <reason>" with the same Archive and Delete a blocked row has.
  The home and the sidebar list through `held_entries`, which reads the page's
  custody once (`manager.custodies`) and applies `with_moves`: a session in a
  move becomes `sessions.Moving(to)` and a tombstone is left out
  (protocol-change/085); a failed custody read leaves the rows as the catalogue
  says them. The admin drawer lists through `admin_rows`, the same `held_entries`
  plus the views it draws, so it reads no summary for a tombstone.
  The owner's home creates a session (protocol-change/065, the fourth addendum).
  `home_create_capability(principal, ceiling, ask)` is `Some` for the owner at
  Operator ceiling only, `upgrade_home` passes it as `Start.create` beside
  `Start.rename`, and a home that holds either gets `home_owner_accepts` (a
  `submit` beneath `home.table_path`, plus the clicks `home_accepts` takes), one
  rule for both forms; every other home gets `home_accepts`.
  The owner's home also messages a session it holds from the inbox
  (protocol-change/118). `home_thread_send_capability` is built as the creation
  capability is and passed as `Start.thread_send`; `thread_send_for` re-derives
  the page (`authorized_owner`) and the bound (`thread_send.sendable`) at the
  press, and `thread_send_task` runs it in a weft run with a 20 s inner
  deadline, delivering `NotAccepted` if the send misses it. The send is
  `message_to(attachment, gateway_of)`: `manager.session_authority` (`NotHeld`),
  a resident incarnation and its gateway (`NotResident`), a binding capped at
  Operator, then `send_message`, the old `first_prompt` generalised to `Prompt`
  or `Steer` on strand `main`, which answers a closed `thread_send.Answer`
  (`admitted` is `Admitted`, `queued` is `Queued`, the `conflict` carrying
  `gateway.queue_full_message` is `QueueFull`, anything else `NotAccepted`).
  A new session's first message from the home composer goes through the same
  function with `Prompt` (`first_message_for` wraps it).
  `create_for(standing, tickets, open, create, folder, place, name, sharing,
  within:)` re-derives the page from the grant: `authorized_owner` (open, the
  epoch check, Operator ceiling, the credential authenticates as the page's
  principal and that is the owner), `placed` (a `creations.Place`: a typed path
  is judged by `folder`, which is `new_folder.check` in production; a drawn
  workspace is one the owner's `authorized_page` lists, or one of the owner's
  remembered folders, judged again by `folder`; protocol-change/074),
  `creations.chosen_name` against that workspace, `ui_sessions.reserve_creation` (10 an hour per credential, apart from
  invitations, not given back), then `create` (`HomeAttachment.create`, which is
  `server.create_session`, the control command's own function) under a key
  `web-<hex>`, a `daemon.session_created` line, and `opened_ticket` (the open,
  wait and mint `resume_for` shares). `create_task` runs it in a weft run linked
  to the Lustre runtime and returns at once.
  A folder with no session (protocol-change/074). `client/daemon/new_folder` is
  the filesystem half of the rule for a typed path: `check_in(typed, home)` types
  the text (`creations.typed_path`), expands `~` (`creations.expanded`), makes it
  canonical with `bootstrap.canonical_directory`, requires the canonical folder
  to lie strictly inside the canonical home with no hidden segment
  (`creations.inside`), and requires the folder's owner to be the home's owner
  with owner rwx; `check` reads `HOME`. `server.create_session` ends by
  `manager.remember_folder`, a cast to the registry that writes the catalogue's
  recent-folders table (`catalogue.remember_folder`), so every surface feeds it;
  `manager.recent_folders` and `forget_folder` read and edit it. `recent_for` and
  `forget_for` run `authorized_owner` first and list only entries inside home;
  `home_folders_capability` gives `Start.folders` on the creation capability's
  condition, and `upgrade_home` builds its three functions (`recent`, `forget`, `browse`) with `read_task`.
  The folder picker's listing (protocol-change/132): `client/daemon/folder_listing.list_in(home, trail)`
  resolves a trail of names below the canonical home (`bootstrap.canonical_directory`,
  then home or `creations.inside`), reads the directory with
  `bootstrap.list_directory_bounded` at `folder_browse.entry_limit`, leaves out hidden
  names, keeps only children that are directories inside the home, marks a `.git`,
  caps at `shown_limit` and stops at `depth_limit`; every refusal is a
  `folder_browse.Refusal`. `ui_socket.browse_for` runs it after `authorized_owner`
  and is the `browse` of the `home.Folders` the owner's page is handed.
  The folder index (the addendum on searching): `folder_listing.index_in(home, seeds,
  limits, now)` builds one `folder_browse.Index` of folder names: breadth first from
  the seeds' parents (the remembered folders, each component checked as a real
  visible directory) and then the home, following no symbolic link (`lstat`), skipping
  hidden names and `Library`, listing below a Git checkout only folders that hold a
  `.git`, not entering `node_modules`, `_build`, `build` or `target`, and stopping at
  `folder_browse.index_depth`, `index_visit_limit`, `index_entry_limit` or `index_ms`.
  `ui_socket.index_for` runs it after `authorized_owner`, under the same deadline as
  `browse_within` (`within_deadline`), and it is the `index` of `home.Folders`.
  The home's activity words (protocol-change/065, the home-list addendum) come
  from `HomeAttachment.activity`, which `server.home_activity` builds: the
  control command's `sessions.activity` read over the ids the page's credential
  holds, re-derived in the registry (`held`, `manager.session_authority`) at
  each read, reduced to one state word per session that answered
  (`activity_states`). The control command answers a member the same way, only
  for sessions it holds (protocol-change/050, the addendum on members).
  `activity_task(ask, ids, deliver)` runs it in a weft run
  linked to the Lustre runtime and returns at once, as `resume_task` does;
  `Start.now` is `bootstrap.system_time_ms`.
  The admin page (protocol-change/065, the fifth addendum).
  `home_admin_capability(principal, ceiling, reach, ask)` is `Some` for the
  owner's operating home that `fresh_home(reach)` calls fresh, `upgrade_home`
  passes it as `Start.admin`, and a home that holds it gets `home_admin_accepts`
  (`home_owner_accepts` and a click at `home.admin_path`). `admin_ticket_for`
  re-derives the page at the press (open, Operator, fresh, credential authenticates
  as the page's principal and that is the owner) and mints an `Admin` ticket with
  `mint_before`; `admin_ticket_task` runs it in a weft run. `upgrade_admin` starts
  `web_view/admin` over the same `websocket` with `admin_accepts` (a click or a
  submit beneath `admin.body_path`). `admin_reading(attachment, open, chosen,
  ended)` is the page's read and frame check (`manager.principal_page`,
  `authorized_page`, `session_member_page`; owner first); `admin_for(standing,
  tickets, open, epoch, address, action)` makes each of the five changes afresh
  from the grant, takes a place from `reserve_invite` for a grant (an invitation,
  a rotation, a role raised to operator) and none for a reduction, and shares
  `invitation` and `give_back` with `invite_for`. `admin_read_task` and
  `admin_task` run them in weft runs linked to the Lustre runtime.
  `ui.link` and a switch build the exchange path with `page.exchange_path`.
  An owner's operator page can also invite (protocol-change/051, the addendum
  on inviting from the session page). `ui_socket.Role` has a third value,
  `Owning`, an operator's page whose principal is the daemon's owner
  (`role_of(attachment)`, from `Attachment.principal.kind`, never from the
  page), and `upgrade` builds a `Transport.invite` for that page only (and `admit` puts it in the transport), which calls
  `invite_for(attachment, tickets, open, address, role)`: the page must still
  be open, the principal must be the owner, the claim address must be known
  (`claim_address(request)`, `ws://` and the loopback `Host` and
  `/v2/control`, `localhost` written `127.0.0.1`), the credential must have an
  invitation left (`ui_sessions.reserve_invite`), and then
  `manager.administer` runs `manager.Invite` for a `guest-` principal in the
  page's own session with a claim from `server.claim_enrollment` that lives
  `invites.claim_ttl_ms`. A refusal that made nothing gives the reservation
  back and an unknown outcome keeps it. The socket's admission is split:
  `operator_accepts` drops an event at or beneath `component.invite_path` or
  `component.rename_path`, `owner_accepts` admits them, and the observer's
  socket admits neither. `start_page` takes the `Role`.
  An owner's page can also make its private session shareable
  (protocol-change/065, the addendum on making a session shareable):
  `shareable_capability(role, origin, ask)` is `Some` for `Owning` on a page a
  `loom ui` exchange opened, and `shareable_for(attachment, origin, open)`
  re-checks the origin, that the page is open and `Owning`
  before `client/daemon/shareable.make` stops, isolates (`manager.isolate`) and
  resumes the session, refusing as the module's table says. The admin page asks
  the same task through `admin_for` (`grants.MakeShareable`), which takes the
  daemon's `state_root` (carried on `server.AdminAttachment` and
  `server.Attachment`). Both run in `detached`, a plain `spawn_unlinked` (no weft
  shape fits an unlinked run), because the stop ends the page a linked run would
  die with. A bookmark cannot mint access: `invite_capability`,
  `shareable_capability`, `invite_for` and `shareable_for` all refuse a page a
  bookmark opened (`mints_access`), and its Session tab draws a sentence
  (`invites.Bookmarked`) in place of the controls.
  `rename_for(standing, open, epoch, target, name)` is the owner page's rename
  (protocol-change/067): the page open, the ceiling operating, the credential
  authenticating as the page's principal and that principal the owner, `target`
  a canonical identity, the trimmed name through `catalogue.display_name`, and
  then `manager.rename` (owner and epoch again, and the catalogue refuses an
  identity it does not hold). Every non-owner standing, forged identity and
  unknown session is `renames.NotOwner`; a bad name is `InvalidName`.
  `rename_task` runs it in a weft run linked to the page's runtime, as
  `resume_task` does, and `deliver` is its last act. The session page passes the
  attachment's own session id; the home passes the row's, and is handed the
  capability only for the owner on an operating page
  (`home_rename_capability`), with `home_owner_accepts` admitting a submit
  beneath `home.table_path` for that page alone.
- **Stopping, archiving and deleting from the home** (protocol-change/065, the
  addendum on session actions). `home_manage_capability` hands `ask` to the
  owner's operating home that a `loom ui` exchange opened (`fresh_home`, as the
  Admin button), and `manage_for` re-derives it at the press: the page is fresh
  and open, minted to operate, its credential authenticates as the owner
  (`owner_operating`), the target is a canonical identity. A stop is
  `manager.stop_session` then a `weft/poll` wait of `stop_wait_ms` for the
  registry to hold the session saved; an archive is `manager.set_visibility` and
  a delete `manager.delete_session` (owner and epoch checked again in the
  registry's turn; `AdminBusy` is `actions.Running`). Every other refusal is
  `NotOwner` or `Unavailable`. `manage_task` runs it in a weft run, as
  `rename_task` does. `HomeAttachment.sessions_directory` is what a delete
  removes from. No admission is added: the buttons' clicks are beneath
  `home.table_path`. `admin.Start.ends_at` is read once in `admit_admin` from
  `open()` (the table's monotonic clock) and carried to the wall clock. The
  sidebar's archive action (protocol-change/065, the addendum on archiving from
  the sidebar) adds `actions.StopArchive`, which `manage_for` runs as `stop_for`
  then `archive_for` in the one task, and hands the session page the same
  capability (`Transport.manage`, made in `upgrade` by `home_manage_capability`
  over `page_standing`), so a bookmark's page, a member's and a page of one session
  (`OneSession` reach) have none. `server.Attachment` gains `sessions_directory`
  for it.
- **A session's subtitle.** The hub reports the first accepted human prompt on
  the main strand through `Options.first_prompt` (`gateway.with_first_prompt`,
  filled from `serve.Settings.first_prompt`, which `daemon/main` sets):
  from the direct admission in `prompt_message` and from `admit_held` for a held
  prompt or steer, once, as typed before skill expansion, and never for a
  message with no text. The callee is `manager.seed_subtitle`, a cast to the
  registry that calls `catalogue.seed_subtitle` in its own turn. `server.view_json`
  adds `subtitle` only when present (protocol-change/067).
- `daemon/shareable`: `make(registry, digest, epoch, state_root, id)` makes a
  private session shareable as stop, `manager.isolate`, resume, for the owner
  only (it authenticates before the stop, which takes no caller). A saved session
  is isolated and left saved; each refusal (`NotOwner`, `NotFound`,
  `Unavailable`, `NotStopped`, `NotMoved`, `Stranded`, `NotResumed`) leaves the
  session in the state its module table names, never half-isolated.
- `daemon/ui_relay`: the page's stand-in for a session socket. `start`
  returns before the attach, which runs as the relay's first message and
  answers on the component's `opened` subject, so a slow gateway cannot
  hold Lustre's one-second start. It attaches with
  `attach_authenticated_flushing`, its own pid as the socket, and a binding
  and `check` capped by `capped(membership, ceiling)`: the least of the
  membership, the ceiling and Operator, never Owner. The check is
  `while_open(frame_authority, still_open)`, so revocation, expiry,
  replacement and a role change all end the page. It ends on `Shut`, the
  component's exit, the gateway's exit and the gateway's `close`,
  detaching in each; `ui_socket` closes a quarter second after the
  gateway's end so the ended state is drawn. Its reasons are
  `web_view/ending` strings: the gateway's exit is `SessionStopped`; a
  `close` (or a request the gateway answered as closed) makes the relay ask
  the attachment's check again, and a UI session that is gone is `PageEnded`
  (expired, or displaced as the oldest at the page bound)
  where any other refusal or a changed capped authority is `AccessRevoked`,
  and a check that passes unchanged is `SessionStopped` (the gateway closed
  for its own reason; a failed request with an unchanged check is
  `ConnectionFailed`). `ended` carries an `Ending`, not a string; a refused attach is `NotOpen`
  unless the check named the page's end, and it now also calls `ended`, so the
  socket closes. `server`'s refused page requests answer with
  `page.refusal` (`refused_page`) under the status they always had; the
  session identity in it is drawn only if it parses as a canonical one.
  Under protocol-change/097, `Shut` from a live lane also calls `ended` after
  reauthorization, with `ConnectionFailed` when access is unchanged. That
  ending closes the browser socket with 4000, so Lustre opens a fresh page
  component and snapshot. A failed request or retired relay never replays a
  command. `ComponentDown` only detaches; credential and page endings remain
  final. `ui_relay_test` holds an acknowledgement after a real prompt commits
  and proves a fresh relay does not duplicate it or send the queued prompt.

## Session insights: the request side (protocol-change/135, slice 2)

Pure pieces and one typed seam, used by the insights machine when it is built.
Nothing here calls a model, reads a key or names a model or provider.

- `catalog.output_cap(dialect)` is `CapSent` or `CapNotSent` from a `case` over
  every `Dialect` with no wildcard. Only `CodexSubscription` is `CapNotSent`
  (`responses_request.gleam:162`, `Subscription -> []`); the other four send the
  limit (`anthropic.gleam:202-218`, `openai.gleam:138-159`, `gemini.gleam:155-159`,
  `responses_request.gleam:150-162`). Each dialect has one way to authenticate
  and one request builder, so the answer holds for every way it is used.
- The budget arithmetic is not in this package. `session_view/insight/spend`
  owns the reservation (`prompt bytes + 1,024 + out`, where `out` is the smaller
  of the insights cap, 8,192 or 16,384, and the entry's own `max_output_tokens`
  when a cap is sent, and the entry's maximum when not), the starting limits,
  the fit check and the charge for an attempt; the client keeps only what reads
  provider types. `insight_send.cap_of` turns `catalog.OutputCap` into the
  `spend.Cap` it reads, `insight_send.reserve` takes a `Route` and the prompt
  and reserves under the route's dialect, the entry's maximum and the prompt's
  own byte size, and answers an opaque `Held` that keeps the route, the prompt
  and the `spend.Reservation` together. `insight_send.reservation(held)` gives
  the reservation back for the machine to store and settle. `insight_send.send`
  is the one caller of `auxiliary.typed_gateway_summarizer` for insights: it
  takes the gateway, the `Held` and a timeout, and reads the route, the prompt
  and `spend.send_limit` of the reservation from the `Held` alone, so the bytes
  and the cap that were reserved for are the bytes and the cap that are sent and
  no caller can choose others. The gateway is not part of a `Held`, so the
  route and the gateway must still be built from one catalogue value (see
  `insight_route`). `insight_send_test` and `insight_matrix_test` check the
  number and the prompt in the body over every dialect; `insight_spend_test` in
  `session_view` checks the arithmetic.
- `insight_recipient` is the structured identity (`of_entry`, `same`, `words`,
  `to_json`, `of_json`). It never holds the entry's name, the model or a key; it
  refuses a base URL with userinfo, a query or a fragment (the catalogue parser
  only strips trailing slashes) with words that never repeat the URL. The path
  and host are kept as the adapter sends them (a repeated slash and a trailing
  dot make different recipients; `insight_matrix_test` compares the real
  request URL). `Kind` is the typed dialect, matched with no fallback; one
  `check` function enforces the field rules for `of_entry` and `of_json`: a path
  holds only the bytes 0x21 to 0x7E other than the double quote, backslash,
  number sign and question mark. `words` writes the address whole with `address`
  and shows unsafe characters (including the characters that look like a double
  quote) as `?` between fixed quotes, and only the model is cut, at 128
  characters. `uri.parse`
  returns an IPv6 host without brackets, so a colon marks one and brackets are
  written back. Not covered by the recipient: the same key name with another
  account's value, DNS answers, and an aggregator that picks an upstream by
  model.
- `auxiliary.bound_gateway_summarizer` is the one copy of the request, timeout
  and drain logic. It returns `Typed(failure, error: Option(ProviderError))`
  (`None` for a timeout and a lost proof). `gateway_summarizer` and
  `capped_gateway_summarizer` wrap it with `untyped`, so `blocksummary`, `glance`,
  `btw` and the reflection caller are unchanged. `error_label` is the only form of
  the error a log may carry (kind, status, a permanent error type or `other`,
  retry advice, never the message). The gateway wraps errors in `WithContext`;
  read through `stream.underlying_error`. `auxiliary_test` pins the old
  behaviour and `auxiliary_typed_test` the new.
- `insight_failure.assess` gives class A, B or Terminal and a `spend.Attempt`
  from the typed error and the accounting: `Rejected` for `attempts == 0`, an
  HTTP status line the retry policy calls terminal and a retryable 4xx, and
  `Lost(report)` for every other failure, including no error with an attempt.
  `settled` gives `Answered(report)` for a reply. The report is `Complete(usage)`
  only for `Reported(Complete)` evidence, `Unreported` only when the evidence is
  unreported and every count is zero, and `Partial(usage)` for everything else,
  `NoProvider` included. The charge is `spend.settle`'s. `failed`, `succeeded`
  and `may_attempt` are the retry schedule over a `Health` value; every time is
  an argument. `Failing` holds `failures`, `since_ms` (the first failure of the
  run), `days`, `last_day`, `class`, `last_ms` and `next_at_ms`. Advice is cut to
  one day, a scheduled time more than a day and an hour ahead counts as due (a
  clock that went back), a session open waits a minute after the last attempt,
  and every class tries once a day only when both seven full days have passed
  since `since_ms` and attempts have failed on seven separate UTC days. A success
  returns `Healthy`, which clears every field, and a clock set back delays the
  daily pace and never brings it forward.
- `insight_route.resolve(catalogue, profile)` reads only the `summarize` chain
  (after a profile's role table) and answers a `Route` (identity pinned with
  thinking off, cap, recipient; the entry's maximum is `resolved.max_output_tokens`)
  or a typed `NoRoute`. The first configured entry is used; a first entry whose
  recipient is refused is not skipped, and a Gemini model id that is not a plain
  path segment is refused (`ModelIdChangesAddress`). The route and the gateway
  that sends must be built from one `Catalog` value.
- `insight_matrix_test` drives every dialect through its real adapter and a
  recording fake transport (Codex through its transport bridge).

## Purpose

The single daemon and ClientGateway: one listener manages independently
owned sessions. It owns the Part 1.6 websocket protocol as total Gleam codecs,
a per-session hub actor that speaks it to any number of attached
connections, the `mist` websocket transport under that hub, the bridge
that decodes stored escalation JSON back into typed broker grants, the
scripted end-to-end demo that drives the whole M3 flow through the
protocol alone — and, as the tree's host package, the production wiring
adapter (`client/wiring`, promoted from conformance), the system
prompt's assembly and its durable pin (`client/system_prompt`), the four
seams that give a model other agents, code mode, recall over the
repository's own history and a memory that outlives a session
(`client/agency`, `client/codemode`, `client/history`, `client/memory`), plus
the `loomd` entry point (`client/daemon/main`). Startup restores the private
catalogue without opening runtimes. Explicit admission invokes
`serve.resolve_managed` and `serve.assemble_in_domain` for one saved registration.

## Private repository snapshot prerequisites

`repository_snapshot.capture` is an internal local operation. It uses
`worktree_git.Capture` for bounded binary Git calls through the broker/helper,
with network off and writes confined to one private stage. The parent supplies
a quiescent workspace and serialized execution. A private index, object store
and WIP ref preserve its real HEAD, index, refs and working files; a bundle is
verified in a fresh repository before the private child is returned. This does
not yet connect snapshots to spawning, peer transfer, result custody or movement.

`Source`, `Inventory` and `WorkingEntries` retain canonical metadata, the
HEAD/index/untracked union and admitted current entries. `Snapshot` returns the
private stage, child, the commit the bundle delivers, the bundle file, the base
it is thin against and whether the commit records uncommitted work. Ignore discovery uses the parent's server-owned
tool HOME and identity configuration. Unreadable ignore rules refuse capture.
Private Git retains no source global configuration, and effective content
transformations are refused before staging. Gitlink/LFS, conflicting, unborn,
shallow, partial or sparse states and grafted history are explicit refusals.
The ordinary daemon creates and masks `repository-snapshots` before admission;
a dedicated narrow capture scope can reach its own stage, retaining every other
mask. `repository_snapshot` leaves a failed stage private, because it cannot know
that native custody has drained; its caller `state_capture` knows, and removes it.
Space preflight is an observation, not a reservation or aggregate quota.

## Repository states: store, thin bundles and apply

Slice 1 of protocol-change/107 turns a capture into a state, a bundle named by
the SHA-256 of its bytes, and gives a receiving node somewhere to keep one and
a way to apply one. It adds no wire message; slice 3 is where a spawn calls these.

`state_object` is pure. `State` holds `hash`, `size`, `tip`, `base` and `dirty`
(a `Dirtiness`, `Clean` or `Dirty`, never a `Bool`). `encode` and `decode` are
the JSON codec, and `decode` runs `validate`, so a decoded state has a 64-digit
lower-case hash, a positive size and full object ids, which is what makes it
safe to build a path or a Git argument from. `choose_basis` takes the commits a
sender offered and the ones the receiver reported holding and answers `Thin` at
the newest held one or `Full`. `parse_header` reads the lines before a bundle's
pack, and `verify_bundle` compares a state with a file's bytes: size, then
SHA-256, then the header, which must carry exactly one ref, `bundle_ref`, at
the tip, with prerequisites exactly when the state names a base. The header
cannot name the base itself, because a bundle lists every boundary commit and a
merge can make that more than one. `parse_header` works on bytes: a prerequisite
line is the commit's id and then its subject in whatever encoding the author
used, so only the id is read, while a ref line must be UTF-8.

`state_store` keeps `<state root>/states/<hash>.bundle` and `<hash>.json`, the
record written last. Its limits are the only bound on the disk this feature
uses, because the free-space check in `repository_snapshot` is an observation:
`size_limit` for one bundle (at most `state_object.size_limit`, which `open`
enforces), `total_cap` for every file in the directory, counting the new entry's
record as well as its bundle, and `retain_s` for age. A bundle that does not fit is refused with a reason and
nothing is evicted. `put` hashes the bytes, answers the existing entry when the
same bytes are held whole, and otherwise sweeps, checks the cap and writes. `get`
reads the whole bundle and compares its size and hash with the record, because a
rename is not a flush and a crash can leave a short file. `sweep` takes the time
as an argument, decides each entry by its record's modification time, and
removes a record and its bundle together. `default_limits` are 256 MiB, 1 GiB
and seven days. The store has no lock: one process owns the directory and
serializes its calls. The directory is masked from every session jail
(`workspace_policy.established_masks`, made by the daemon root before the first
session), and the sandboxed Git that applies a bundle gets the one grant a session
does not: `worktree_git.run_reading_store`, used for `git bundle unbundle` alone.

`repository_snapshot.capture_against` takes a `Basis`; `capture` is the full
case. `base_candidates` lists `HEAD`, its first-parent chain to 16 commits and
the merge base with the upstream branch. A thin base is checked before any stage
exists: a full object id, a commit, an ancestor of `HEAD`. The verification
child of a thin bundle is seeded with a bundle of the base alone, so the thin
bundle must need nothing the base's history does not supply. A tree that adds
nothing to `HEAD` delivers `HEAD` and makes no snapshot commit, so it needs no
identity, and a thin base equal to it is refused because Git makes no empty
bundle.

`state_apply.apply` verifies the state against the bundle file before it opens a
repository, then runs Git through `worktree_git.run` in the sandbox with
`core.hooksPath` and `core.fsmonitor` overridden on every call and the
autocrlf and sparse settings forced off. `worktree_git` sets `GIT_NO_LAZY_FETCH`
for every call, so a repository whose config names a promisor remote reached by
a command cannot start it when an object is missing. The repository's `.git`
must be a directory and not a link to one. It unpacks with `git bundle unbundle`,
walks the tip's history to prove every object arrived, and creates
`refs/loom/in/<hash8>` with the zero object id as the expected old value, so an
existing ref is never moved; one that already names the tip is the state having
been applied before and is reused. It does not fetch, because a fetch reads the
repository's `url.<base>.insteadOf` and `protocol.*` settings. `Worktree` adds
`git worktree add --no-checkout -b loom/<session>` for a primary checkout, with
writable roots of the repository's `.git` and the destination's parent, then
`git reset --hard` from inside the new tree (a failed one removes the tree), so
the filter listing reads the configuration the checkout reads. `Clone` makes a new
repository with an empty template, imports and checks out the branch, and
refuses a thin state because a new repository holds no base. `Reset` is the
executor's case (slice 4a): the scope's linked worktree already exists on
`loom/<session>`, so the state is imported into the repository the tree belongs to
and `git checkout -B` moves the branch onto the tip. `check_linked` requires the
tree's `.git` to be a plain file and what Git finds from inside it to be the named
repository (top, worktree Git directory, common directory, branch); a tree that
was last applied, or whose `HEAD` is the tip, is answered as applied and not touched
(a tip that is only an ancestor of `HEAD` moves the tree), and any other tree must have
no change in it. The apply keeps one ref per session, `refs/loom/applied/<session>`,
written after the checkout and dropped before the next one. A dirty state's snapshot commit is checked out as it is.
The checkouts (`checked_out`) empty every `filter.<name>` driver the configuration
names for the call, since a `.gitattributes` in the bundle can attach one and a
checkout would run its `smudge` command. The listing runs in the directory the
files are written in, because an `includeIf` can add a driver to one tree alone; the
guards also set
`submodule.recurse=false` and `protocol.allow=never`.
`state_capture.apply` finds the state in the node's store (the `Capturer` holds a
read handle) and calls it. The caller serializes applies to one repository, as the
`worktrees` gate does, and owns any ledger row for the new tree.

Tests: `state_object_test` and `state_store_test` need no repository.
`repository_snapshot_thin_test` and `state_apply_test` use real repositories,
the real helper and `support/state_rig`. `state_apply_test` fires a hostile
hook, fsmonitor program and ext transport rewrite natively first, so a missing
canary afterwards is the apply's doing.

## A moved session on the sender's relayed page

`session_importer.Context.spawners` is the `[spawners.<name>]` list. When an import is
made, `page_of` finds the orchestrator the session came from, then the spawner whose
node is that orchestrator's node, and when that spawner has a `top_level` table its
name goes in `manager.Import.relay_to`. `domain.import_relaying` then writes the
relayed row in the import's own transaction (`catalogue.relay_import_in_transaction`,
outside the two caps, nothing when a row exists), so every door of `top_host` serves
the session as one the page created and no later step can leave it unreachable
(protocol-change/108, the addendum of 2026-11-20).

## Repository states: pieces on the wire and the commit author

Slice 2 of protocol-change/107 moves a state across a link and adds the identity
message, in one `protocol.version` bump from 5 to 6. Slice 3 wires capture and apply
into a spawn (below); a session move's checkout step is slice 4.

`state_store` gained the files a peer's pieces need. `append_part` extends
`<hash>.part` at its end: the first piece validates the description, checks the
size against `size_limit`, sweeps, and every piece is checked against
`total_cap`, because the directory is shared by the transfers in flight, and a
piece that does not fit removes the half-written file. `finish` reads the part
once and compares its size and SHA-256 with the description; a mismatch deletes
it and stores nothing, and a match renames it to the bundle and writes the record
last. `read_piece` serves a held state with a positioned read of just the piece
(`host/bootstrap.read_range`, a `file:pread/3`); an offset at or past the end is
served from the last byte and returns the offset it served. The receiver's hash
check is what catches a damaged bundle, so the server checks only the size. A
`.part` file is not a bundle or a record by name, so `sweep` judges it by its
modification time, which every appended piece renews, and against
`part_retain_s` (an hour, never more than `retain_s`) and not the days a finished
state is kept, so an abandoned transfer stops holding `total_cap` within the hour.

`state_transfer` is the vocabulary and the logic. A `Piece` carries the state's
description and its offset, so the receiver keeps no announcement. `take` judges a
piece before the disk is touched (`BadState`, `TooLarge`, `BadPiece`), then places
it against the bytes held: at the end it is appended, wholly inside it is a repeat
and answers `Accepted` with the bytes held, and beyond it is `OutOfOrder` with the
offset expected. The piece that reaches the size makes the state through
`finish` or answers `Mismatch`. A part that already holds the declared size
(a crash between the last append and the rename, or a faulted finish) is finished
by the first piece in range for the state, before offsets are compared, and a
fault in `finish` discards the part; `send` clamps its offset to the last byte so
it always cuts a piece in range. `stage` is `Absent`, `Partial(held)` or
`Complete`, and a store that cannot say is an `Error` that is never `Absent`.
`Endpoint` is the three functions a carrier calls (`take`, `stage`, `serve`),
`declining()` is the node with no store, and a `Link` is the three questions
asked of another node, where `Error(Nil)` is silence and never a refusal. `send`,
`relay` and `pull` are one `transfer` loop over a source of pieces and a sink for
them: ask where the destination stands, send the piece at that offset, continue at
the offset each verdict reports, bounded by the pieces the state needs plus
`max_resyncs`, and `Stalled` when it has not converged. `pull` writes, so it takes
the node's `Endpoint` and never the `Store`: every write on a node goes through
`state_service`. `send` takes the store because it only reads.

`state_service` is the one process that owns a node's store, because the store has
no lock. Both the orchestrator port and the executor host answer through the
`Endpoint` it builds, each in a run of its own cancelled with the requester.
`daemon/main.start_states` starts one for a daemon that has a workspace or a
`[distribution]` table and hands the same endpoint to `start_executor` and
`start_orchestrator_port`. `remote/state_link` turns an `Address` of either
carrier into a `Link`. `orchestrator_port.start_with_states` takes the endpoint,
and `start_with_top` is it with `declining()`.

The limits. `protocol.Confinement` (`MachinePolicy` or `NoNetwork`) is what a session
tells the executor about its own policy. `serve.confinement_of` derives it from the
project seat and its `[tools]` table, `Registered.confinement` and
`owner_port.Config.confinement` carry it, and the host asks with
`owner_link.confinement` before it builds a plane. An owner that does not answer
fails the build. `executor_plane.confined` closes the network in the machine's
`[tools]` table, because `workspace_policy.under_tools_config` composes that table
over the base policy last, and `serve.tools_within` does the same for a seat on this
machine. `workspace.within_confinement` checks the census after the attach.

The author. `protocol.git_identity_of` trims both values and accepts the pair only
if each is non-empty, at most `max_identity_bytes` (256) bytes and free of control
characters. `owner_port.Config.git_identity` is the identity the orchestrator
resolved, and the port answers `AskGitIdentity` through `answered_identity`, which
sends none for an incomplete or invalid one. The host asks once per scope build
with `owner_link.git_identity` and a short wait, treats silence as none, and puts
the answer on `AttachSpec.git_identity`. `executor_plane` passes it as
`WorkspaceSpec.author`, and `workspace_plane` then publishes it with
`git_identity.publish` in place of the machine's own global identity and appends
`git_identity.author_environment` to `Census.env`. `workspace_policy.
allowing_tool_tmpdir` lets the four names through the environment narrowing, and
`lsp/profile.not_server_owned` refuses them in every configuration.
`owner_identity` is where the owner's identity comes from. A session whose
workspace is remote has no sandbox broker on the orchestrator, and the identity
is the operator's anyway, so `resolve` reads the global `user.name` and
`user.email` through a `worktree_git.Git` of the daemon's own with
`worktree_git.read_global_config` (the runner's fixed environment, the operator's
`HOME`, and their `XDG_CONFIG_HOME` and `GIT_CONFIG_GLOBAL` from
`git_identity.operator_overrides`; no network, nothing writable). The answer is
read by `git_identity.identity_of_query`, which `git_identity.configured_identity`
also uses. One holder process, started by `daemon/main.start_owner_identity` when
the daemon has a `[distribution]` table, keeps the answer for `keep_ms` (a minute),
a failure included, and `lookup` waits at most the time it is given; a holder that
is not running answers none at once. `serve.gleam` sets `Registered.git_identity`
from `lookup`, and the owner port still sends none for an incomplete identity.

Tests: `state_transfer_test` drives two real stores through a scripted link (a
drop, a lost verdict, a restart of either end, a mismatch, an oversize announce, a
gap, a duplicate, the cap) and one captured bundle that still verifies after it
crosses. `owner_identity_test` reads a real global gitconfig through the real
runner (include, none, hostile programs, a moved `GIT_CONFIG_GLOBAL`, an empty or
tab-bearing value, a stopped runner) and follows one identity from the gitconfig
to a workspace's tool environment. `remote/state_wire_test` sends states through a host and a port started
over a real `state_service`, and checks the version 5 attach refusal and the
capture fence. `remote/identity_wire_test` covers the identity check, the owner's
answer and the host handing it to the factory. `workspace_plane_test` runs real
commits in the jail under a hostile `.git/config` and an overwritten tool-home
gitconfig, and shows that `amend` and `rebase` keep an existing author while the
pinned name becomes the committer. `protocol/models/state-transfer` is the P model
of the drop and restart cases, and `protocol/models/seeded-spawn` is the P model of a
seeded spawn from the ask to the pull of the commits, with its mutants.
`seed_landing_model_test` is the `statem` model of the decisions `seed_landing` takes in the
order `spawn_seed.land` takes its steps (it does not call `spawn_seed`), with a qcheck
property for `delegate_key`.

`git_identity.resolve` reads the source's effective name/email, while `publish`
projects only those two values through the existing descriptor-confined helper.
Ordinary session `prepare` still queries global defaults and permits repository
overrides. Missing identity is never replaced with a generated host identity.

## Repository states: a spawn that carries the parent's workspace

Slice 3 of protocol-change/107. A parent calls `agent_spawn` with
`on` and `context: "my_workspace"` (`tools/agent.MyWorkspace`); the child starts with a
fresh conversation and a copy of the workspace, and the commits it makes come back as a
ref in the parent's repository (the return, below).

`remote_spawn.Request.state` and `Joined.state` are optional `state_object.State`s, and
`SpawnRefusal` has `StateMissing(hash, have)` (send more and ask again; the sender
never settles a stub on it) and `StateRefused(reason)` (final, with a reason in words).
A request with no state encodes in the stub exactly as before: `remote_child` adds the
`state` member only when there is one, as the text `state_object.encode` writes, and
reads it with `state_object.decode`. `spawners.Spawner.seed` (`NoSeed`,
`WorkspaceSeed`) is the owner's ceiling, the `seed` key of `[spawners.<name>]`, read
totally.

The sender. `agency.Config.seeding` is `Seeding(capture, receive)`, `unseeded()` by
default; `capture` answers an `agency.Seed` (the state and the canonical directory it
was captured from).
`spawn_elsewhere` runs `seeded` on the caller's own process before `AdmitRemote`: a
`MyWorkspace` spawn from a tool call captures and writes the state into the stub
through `write_stub`; from a program it is refused, because the program's call holds the
gate its capture would wait for; a local spawn with it is refused. `serve.seeding_of`
builds the capture for a session whose workspace is on this machine: it calls the
daemon's `Reach.capture` (`main.local_capture`, over `state_node.capturer`) inside
`workspace_gate.exclusive`. A session whose workspace is on an executor is refused with
a reason. The gate is a supervised child of the services tree found by
`address.new_address`, and `wiring.run_gated` runs every workspace-side call inside its
shared side. `remote_spawner.asked_with_state` is `ask_spawn` plus the send: on
`StateMissing` for the request's own hash it runs `state_transfer.send` from
`Reach.states`, the daemon's store handle, bounded by a `weft.deadline` at the attempt's
window, and asks again; a silence is `Error(Nil)` and the outbox drainer's resend
continues at the receiver's offset; a transfer the receiver declines, or a state the
store no longer holds, is `StateRefused`.

`workspace_gate` is a `weft/state_machine`: `Open`, `Draining(ticket)`, `Held(ticket)`.
Entries and later closes that arrive while it is closed are postponed and dropped on
replay if their deadline has passed. Bounds: `drain_ms` 30 s, `hold_ms` 330 s,
`entry_wait_ms` 340 s. A hold that outlives its timer reopens the gate and records the
ticket as lapsed, so the capture's `Reopen` is answered `Lost` and `exclusive` returns
`Lapsed`. A gate that is not running lets work through.

`state_capture.capture(capturer, directory, identity, basis)` builds the capture call
(host readable, state root and node credentials masked), runs
`repository_snapshot.capture_against`, describes the bundle from its bytes, deposits it
through the store's endpoint (`state_transfer.deposit`) and removes the stage, on a
failure as well as on success. The stage's name is `capture-` and sixteen random
hexadecimal digits, because a per-VM counter began again after a restart and could
draw the name of a stage a killed daemon had left; `state_capture.sweep` empties
`repository-snapshots` when the daemon starts, as `seed-staging` is.
`state_node.StateNode` is what the daemon holds (endpoint, store handle, sandboxed Git,
state root, credentials, logger); `main.start_states` builds it before the root, and
`prepare_startup` puts it in `Config.state_node`. `executor_plane.factory_capturing`
gives every plane a `host.Capturing` over the scope's directory with the owner's author.
`state_capture.capture_committed(capturer, directory, checkout, basis)` is the
`CommittedOnly` capture: HEAD is the tip, no working tree is read, and `checkout`
(`repository_snapshot.Primary` or `LinkedTo(common_dir)`) says what kind of directory
it must be. An executor's scope is `LinkedTo` the workspace's canonical `.git`, which
`executor_plane` takes from the configuration and not from the tree. The plane's
`apply` function is `state_capture.apply` into the scope's tree, and a `shared`
workspace refuses with a reason that names both modes.

The receiver. `main.spawn_host_seeding` judges `seeded` before it finds or creates a
delegate session. `spawn_seed.land` passes a request with no state through,
and otherwise: `permitted` (ceiling, placement, description, size; answers a `Target`,
`Directory` or `Session`), `held` (the whole
bundle in the store, else `StateMissing`), `applied` (the copy at
`<directory>/seeds/<name>`, made in `<state root>/seed-staging` and renamed in), and
`briefed` (the words appended to the brief). `receive` is the directory half and refuses
an executor or pool placement, which `land` serves with a session of the child's own
(slice 4b, below). `name_of` is a digest of the call site and the state hash. `copy` looks at the
final name first (`settled`: `Missing`, `Whole` or `Tampered`, by `link_info` and the
canonical path, so a link is never taken for a finished copy) and a resend returns
before the store is read. `applied` claims the copy (`claim`, a marker directory in
`<state root>/seed-staging`, stale after 15 minutes) and runs `building` in an unlinked
process under its own 11-minute `weft.deadline`, so an asker that stops waiting
(`receive_within`) gets `NotYetOpen` and the apply goes on; every attempt's stage is
`<name>-<unique integer>` and only that attempt deletes it; `main.start_states` empties
`seed-staging` at start. `published` requires `seeds` to be a real canonical directory,
renames, and `verified` requires the copy to be exactly at its name, else refuses and
leaves it (no unjailed delete through a tree a session controls); a failed apply keeps
`<name>.refused` beside the claim before releasing it, and `copy` answers from it;
the check-then-rename window against a child swapping `seeds` is a stated residual
(protocol-change/107 addendum). `wiring.run_gated` runs unplaced (extension, MCP) tools
on the gate's shared side as well as workspace-side ones.

The return (slice 3b). A child that was handed a state has its commits come back, and
only its commits.

- *Capture, on the child's machine.* `spawn_host_seeding` takes a `spawn_return.Returning`
  (`spawn_return.over(state_node, remote_spawner.state_link_to(membership), logger)`, or
  `none()`; a refused capture or a store fault reaches the parent as a fixed sentence and
  the detail goes to the receiver's log).
  Its `remember` runs when a spawn that carried a state has started a child and writes
  `<state root>/seed-returns/<key>.copy` (the copy's name and the sent tip, no path;
  `key` is a digest of spawner, parent session and strand). Its `settle` is applied to each
  entry of a join: a `Ready` with no state and a record is answered from
  `<key>.verdict` or by an attempt. An attempt claims the child (`spawn_seed.claim`),
  runs `working` in an unlinked process under `work_ms` (14 minutes), and waits
  `wait_ms` (1.5 s); a join that cannot wait answers `Pending`. `found` locates the copy
  with `spawn_seed.copy_at` (a real directory at its canonical path), then
  `state_capture.capture_commits`: `repository_snapshot.capture_commits`, the existing
  capture with `Content.CommittedOnly` (no inventory, no attribute check, no index
  comparison, tip = `HEAD`, thin against the sent tip, `None` when `HEAD` is the sent
  tip, a refusal when `HEAD` does not descend from it or the directory is not a primary
  checkout at its own path). `sent` pushes the bundle with `state_transfer.send` over
  `state_link.via_port` to the spawner's node; `Silent` and `Stalled` keep the captured
  state in the verdict (`Captured`) for the next join. A decline that the same bytes get
  again is final at once; one that passes (no room, a piece out of place), a fault that
  may pass and the deadline are tried again (`seed_landing.of_declined`). `max_attempts`
  (5) tries make a final refusal for a child in a directory only: a child in a session of
  its own is never given up on, because giving up ends its session and the commits still
  on the executor, and stays unfinished until `give_up_s` has passed since its first verdict that was not final. A verdict carries the
  outcome, whether the copy had uncommitted changes (`status --porcelain` in the jail),
  and the attempts. `amend` sets `Joined.state` on a return and appends fixed sentences
  to the report for no commits, a refusal and uncommitted work. A return never fails
  the child's report. `main.start_states` calls `spawn_return.sweep` (claims only).
- *Apply, on the parent's machine.* `settle_entry` (agency) calls `returned_report` for a
  `Ready` whose stub has `seeded: Some(Seeded(workspace, returned))`. A stub with
  `returned` already decided is told from the stub; a join that carries a state is
  applied through `Seeding.receive`, which `serve.seeding_of` builds from
  `return_apply.behind_gate`: the session's workspace must resolve to the directory the
  spawn captured (`Seed.workspace`, from `serve.captured`), and the apply
  (`return_apply.from_store`, over `Reach.apply` = `main.local_apply`) runs inside
  `workspace_gate.exclusive`. `Ok` from `receive` is final and is written once by
  `remote_child.returned` (`Applied(ref, commits)` or `NotApplied(reason)`); `Error` is a
  gate that would not go quiet, told in the report and not recorded, so the next wait
  tries again. `state_apply.apply_returned` is the apply: the description must name the
  sent tip as its base and the bundle header must list that tip as its only
  prerequisite, the child name passes `state_object.child_component`, and the one ref is
  `state_object.child_ref` (`refs/loom/children/<child>/<tip8>`) created with the zero
  old value; a dirty sent state is unpacked from the sent bundle first (objects, no
  ref). It runs in the jail with the slice 1 guards and `run_reading_store`. Replays are
  `AlreadyThere`. The sentence names the ref and the count and the Git commands to use.
- *Observation.* `remote_agent.RemoteAgent` gains optional `commits` and `returned_ref`
  (the `remote_children` snapshot), encoded only for a returned child and read as a
  well-formed pair or not at all.
- *Limits.* A linked-worktree workspace is refused by `check_repository` (only a primary
  checkout takes the apply); commits made after the join first reported the child are not
  returned; a crash between a spawn's answer and `remember` loses that child's return.

Slice 4b: a seeded child on an executor or a pool. A session has one workspace, so each
such child runs in a delegate session of its own, and its workspace is its worktree.

- *Keying.* `catalogue.Delegate` gains `child`; the table keeps its one `parent_session`
  text key, which is the parent's identity for the pair's session and the identity, `/` and
  the child's name for a child's (`delegate_key`, `split_delegate_key`, so no table is
  rebuilt and `Delegate.parent_session` is always the parent mail goes to).
  `claim_delegate_child`, `delegate_child_for` and `delegates_of_parent` take the name; the
  old functions are the empty child. `manager.DelegateRequest.child`, `delegate_child`,
  `delegate_family` and `release_delegate_child` carry it through the registry's turn.
  `delegate_host.children(context)` is `ChildSessions`: `resolve` (create or open, for a
  spawn), `open` (an existing session or `None`, never creates), `resident` (the session
  of a child only when it is open and resident, for a read or a message, so a closed
  session is not reopened), `live` (a parent's resident children, for the end of a run)
  and `release`. The request key of a session is `delegate_key.key`, which names the pair's
  session and each child's without collision. `releaser` walks the pair and
  every child. The child's name is `spawn_seed.name_of(site, state)`.
- *Session record.* `session_states.SessionStates` (link to the executor's store, `fit`
  from the attach census, `apply`, `capture`) is built by `remote/workspace.states_over`
  over the surface and carried on `Hands.states`, `serve.Half.states` and
  `agency.DelegateEndpoint.states`. `serve` wraps `apply` in
  `session_states.before_first_turn`, which asks `DelegateEndpoint.fresh`
  (`agency.delegate_fresh`: `session_states.Freshness`, which is `Fresh` for no lineage
  fact under the prefix, `Begun` for any, and `Unreadable` when the read failed; an
  unreadable record is asked about again and never taken for a begun one) at each
  request.
- *Order.* `spawn_seed.land` (via `landed`): the refusal an earlier attempt kept, a session
  that already began (a resend: nothing is put anywhere), the whole bundle in this node's
  store (`StateMissing` before any session is made), `children.resolve`, `fit` (a
  `shared` workspace is refused naming the mode and the session is released), then `placed`
  runs `placing` in an unlinked process under a claim and `apply_ms`: `delivered`
  (`state_transfer.send` over `state_link.via_host`) and `applied_on` (asks `fresh` once
  more, then `states.apply`). `seed_landing` decides what a failure means: `Retry` (no room, a fence that
  moved, no answer, the deadline, an unreadable record) is `NotYetOpen`, keeps no verdict
  and leaves the session, and `Refuse` (a malformed description or piece, a workspace
  that refuses the state) is `StateRefused`, kept as a verdict, and releases the session.
  An ask that finds a verdict releases the session too, for an ask that arrives between the
  verdict and the release. `workspace.failed_by` reads an executor's refusal of an apply the same way. The host calls the
  Agency's `spawn` only after `land` returned `Ok`, in the session `Landed.session` names,
  and releases that session (`unstarted_ended`) when the Agency refuses for good.
- *Join and return.* `spawn_return.Returning.session_of` reads the record (`Copy.home`,
  `Directory` or `Session`) and answers `Whereabouts`: `Unseeded` (no record), `OwnSession`
  or `Unreadable` (a record that is there and does not read, which leaves the child
  `Pending` and its session kept and is never taken for unseeded).
  `child_join.join` asks the pair's session once for its handles and each child's own
  session in a task of its own (`weft`, one deadline), settles each entry with the
  session's `SessionStates`, keeps the settled `Ready` entry (`Returning.keep`, in
  `seed-returns/<key>.joined` as `joined_record` text) and releases a child's session when
  the entry is `Ready` and `owed` is zero. A join that finds the session gone, or being
  released, answers from the kept entry (`Returning.kept`), so a join asked again gets the
  same answer; one group's refusal is that group's (`InvalidArgument` and `ParentRunEnded`
  answer the child as failed with the reason, any other leaves it `Pending`). The work that
  outlives its asker (`placed`, `applied`, `attempt`) is started by `outliving.wait_for`.
  The executor's `host.apply_state` joins a second `StateApply` for a state being applied
  to a scope to the run in progress. For a `Session` home `found_in_session` calls `states.capture(Thin(sent
  tip), CommittedOnly)` (`committed`: `Waiting` verdict on `Later`, a fixed refusal on
  `Final`), then `pulled` (`state_transfer.pull` into the node's endpoint, then the usual
  `sent`). `main.spawn_host_seeding` routes `send`, `resolve` and `history` by
  `session_of` and adds the live children to `run_ended`.
- *Limits.* Uncommitted changes in an executor child's tree are not reported, and the
  report says so (`session_tree_note`); a child in a session of its own is given up on by time, not count: a
  verdict that is not final carries `since`, and after `give_up_s` (ten minutes) the join returns the
  report with the executor's name and the branch `loom/<session>` and ends the session, with no re-attach
  before a capture; a spawn delayed past its run's end is not fenced for
  a child's session; a child stopped at its run's end keeps its session, because a join can
  still return its commits.

Tests: `workspace_gate_test` (overlap, concurrent file writes, drain refusal, stuck
capture released and refused, dead holders), `state_return_apply_test` (the apply and its
refusals against a real repository), `state_capture_commits_test`, `spawn_return_test`
(two ports, two stores, a real repository: the whole return, no commits, resume, give-up,
decline, link swap), `return_apply_test` (the gate, the workspace check, the store), the
`agency_test` cases for the returned answer, `state_capture_test` and
`executor_capture_test` (real repository, real helper, real host), `spawn_seed_test`
(judging and applying, resume, the ceiling, hostile `.git/config`), `seeded_spawn_test`
(the sender's step against a real port and two stores), the `agency_test` cases for
`my_workspace` and for `delegate_fresh`, and the jail assertion in
`daemon_state_masks_test` that a session tool cannot read `states/`. Slice 4b:
`seed_on_executor_test` (the real executor host and plane, the production
`workspace.states_over`: the whole spawn, a resend, the first-turn fence, a shared
workspace, a refused spawn, a cut transfer, a silent executor), `child_join_test`,
`delegate_host_test` (the sessions of children, release on settle and after a restart,
eight pooled children placed three, three and two) and `catalogue_test` (the keying).

## Key Types

- Daemon archive and restore requests enter `manager.set_visibility`, whose
  serialized dispatch reauthenticates the owner, checks the daemon epoch, and
  refuses any live runtime slot before changing catalogue visibility. Archive
  listing is owner-only. Admission checks visibility before domain acquisition
  or runtime assembly, including retries with an existing creation key. Restore
  returns saved metadata without opening a runtime. The existing permanent
  deletion command retains its file-removal contract.

- `client/session_git.prepare` writes the reserved `session/git-start` record
  before the runtime writer starts. First activation probes HEAD through the
  read-only worktree broker; restarts reuse the session/workspace-bound record.
  Existing prompts without a baseline and inherited records from another
  session remain unavailable. Store failures refuse boot; Git failures become
  durable unavailable baselines. A web page's Changes tab reads the same
  observation without the gateway: `serve.Instance.worktree` (projected to
  `Resident`) is the closure the gateway runs, `ui_socket.worktree_capability`
  hands it to an owner's or an operator's page only, and
  `ui_socket.worktree_answer` re-runs the page's check, caps by the page's
  ceiling and Operator, and runs it for Operator or Owner alone, inside
  `worktree_task`, a weft run that returns at once (protocol-change/051, the
  addendum of 2026-10-05). `worktree_diff.capture_since` adds a bounded
  commit patch stream, including first-parent merge resolutions, to the same
  owner-scoped observation and budget. Protocol 029 defines this optional field.

- `provider_relay` retains its initiating deadline, cancellation receipt, or
  observer exit in `Relay.context` through the existing cancellation and proof
  states. Startup refusal records cancellation receipt too. Forwarded failures
  retain protocol 031 context; no diagnostic can certify owner retirement.

- Failed or stopped Agency waits preserve their terminal outcome and expose
  saved observations as explicitly labelled partial reports. A missing final
  answer can fall back to at most eight note excerpts. Notes remain mutable
  strand state and are never attributed to the just-finished operation without
  evidence; the result still carries the original structured notes separately.

- `client/skills` serves metadata pages from the assembly's immutable
  `host/skill.Catalogue` and expands selected skills before prompt admission.
  `client/skill_tool.tools` contributes `load_skill` through the existing
  built-in contribution and deactivation path. Its definition advertises only
  names and descriptions; its result discloses the selected complete document.
  `gateway.Options.skills` carries the same capture to the human ingress.

- Daemon control `RenameSession` calls `manager.rename`, whose `Rename` message
  reauthenticates owner and daemon epoch before `catalogue.rename` in the same
  serialized dispatch. Its reply is a `View`; no runtime is opened or stopped.
  [Protocol 019](../../protocol-change/019-session-display-names.md) keeps mutable
  display labels separate from immutable creation-key metadata.

- `client/daemon/admin.Request` is the one-shot `loomd access` command,
  now an alias of `host/access.Request`: the grammar, the exchange and the
  printed lines live in `host/access`, which `loom access` runs too
  (protocol-change/053 phase 2), and `admin` adds the daemon's own decoder as
  a further refusal and the exit status. It reads existing private
  endpoint/owner-token records, verifies the hello epoch, and sends one
  control command through `host/websocket`. It never starts a daemon or opens
  a conversation. The caller's bounded principal ID is printed before
  sending. `list` and `show` send the owner-only `principals.list` and
  `principals.memberships` (`protocol.ListPrincipals`,
  `PrincipalMemberships`), which `manager.principal_page` and
  `membership_page` answer after authenticating the owner in the registry's
  own dispatch; `server.bounded_rows` keeps a page to 60,000 bytes on a whole
  row. `invite` and `rotate` take `--ttl`,
  `--claim-addr` (checked by `host/claim.remote_address`) or the exclusive
  `--credential-digest`; their success prints the claim token only on
  standard output, with a `claim_command` naming the address and never the
  token (protocol-change/053). The reply is re-encoded from checked fields, so
  no other field, and no bearer, can be printed. A timeout does not trigger a
  retry.
- `client/daemon/server` serves a third route, `/v2/claim` (protocol-change
  053). `claim_route` hashes an exact `Bearer loomclaim_<64 hex>` header, asks
  `manager.claim_known` (exists and not void, else 401), and takes
  `root.acquire_claim` (409 while another upgrade for the same claim is open).
  The socket accepts one message of `protocol.max_claim_bytes`, sends a
  `hello` with only `protocol`, closes after `claim_idle_ms` (2 s) without a
  command, and closes after answering its one `credentials.claim`, whose
  optional `name` rides `ClaimRequest` and `manager.claim` to the catalogue,
  and a refused one is `invalid_name`
  (`protocol.decode_claim`, which refuses every control command, as
  `protocol.decode` refuses `credentials.claim`). Invitation and rotation mint
  the claim with `host/claim.mint_token(token.production_entropy())`, store
  its digest with a `bootstrap.system_time_ms` expiry, and reply `claim` and
  `expires_in_ms`; no control reply carries a bearer.
- `client/daemon/peer_cli.Command` provides `loomd peer inspect`, `link`,
  `unlink`, and `send` over that same private owner control transport. It
  requires explicit source and target coordinates, wake policy for links, and
  a stable caller-chosen message ID for sends. It emits JSON with the exact
  coordinates and distinguishes refusal, unknown outcome, and partial
  recipient revocation by exit status. Local discovery errors are classified
  as not sent, and inspect follows bounded pages before returning one result.
  It never starts a daemon.
- `client/daemon/manager.Administration` carries digest-only invitation,
  membership, and principal-scoped credential changes. `Invite` and
  `RotateMember` carry a `storage/access.Enrollment` (a claim digest with its
  expiry, or the invitee's credential digest). `administer` checks
  phase, current owner credential, and epoch in the same serialized dispatch
  as the DAL mutation. Existing IDs conflict, revoked digests stay tombstoned,
  and owner credentials are excluded from member rotation/revocation.
  `manager.claim` runs `access.claim` in its own serialized `Claim` message
  with a constant-time digest comparison (`broker/internal/ffi_crypto`), and
  answers `ClaimRefused(access.ClaimRefusal)` or `ClaimUnavailable`. Both
  `Administer` and `Claim` drop the frame-authority memo before replying, so
  the memo's single-writer argument covers the claim's credential insert.
  Invitation and membership-upserting role changes also require the persisted
  `storage/domain.SessionOnly` scope. `isolate` checks owner, epoch, and absence
  of every retained runtime slot before changing metadata; the wire requires
  explicit acknowledgement that the existing transcript will be shared.
  The domain record captures configuration at creation, not first admission.
- `client/daemon/manager.delete_session` is the only path that destroys
  durable conversation data. It checks owner, epoch and the absence of a
  runtime slot in one serialized dispatch, answers `AdminBusy` — `busy` on
  the wire — when the session is anything but saved, removes the
  registration with its memberships, workspace default and domain mapping in
  one catalogue transaction, and only then unlinks the database and its
  `-wal`, `-shm`, `-journal` and `.tmp` siblings. The durable rows go first
  on purpose: an interrupted delete must leave files nothing refers to, never
  a registration whose database is gone. The domain and everything remembered
  into it survive, because a workspace's memory outlives any one
  conversation. `protocol-change/019` and `docs/client-protocol.md` §3.16
  carry the ruling.
  These metadata checks do not substitute for mapped resource and recall
  admission in the assembly layer.
- `client/daemon/main.{Config, Serving}` selects daemon-wide state, loopback
  binding, capacity, and lazy session defaults. The listener address comes
  from `--bind`, else `[daemon] bind`, else `listen_address.default`
  (`127.0.0.1:0`). `parse` cannot read the file, so `Config.bind_source`
  (`BindDefault | BindFlag | BindFile`) records whether the flag was given,
  and `prepare_startup` applies the file's address only over `BindDefault`.
  The resolved address stays in `Config.bind_host`/`bind_port`, which the
  listener binds and `publish_endpoint` records. `limits.from_fields` runs
  `listen_address.from_fields` too, so the catalogue refuses a bad value
  with the startup words; a reload never rebinds. The binary rejects the removed
  per-session flags; `ext` dispatch remains in `client.gleam` to avoid a cycle.
  The session-slot ceiling follows the same shape: `--capacity`, else
  `[daemon] capacity`, else the default of 8, with
  `Config.capacity_source` (`CapacityDefault | CapacityFlag | CapacityFile`)
  recording which, so a flag equal to the default still wins and the updater
  can reproduce a file-sourced daemon. `decode_startup` then also syncs the
  resolved number into the `Limits` record, so `root.connection_limits` reports
  the ceiling the `Book` actually enforces.
  The `--help` and `-h` flags anywhere in argv — after daemon flags as
  readily as first — and the bare word `help` in first position are
  dispatched in `client.gleam` before daemon startup,
  with the first `access`, `peer`, or `ext` word choosing the topic. `help` in any
  other position stays a value: principal and display names are free-form.
  Help prints
  usage to stdout and never creates state or binds a listener.
  Production startup reserves its OS PID/birth through `host/endpoint` before
  opening the catalogue, then publishes the actual port and epoch only after
  listener readiness. Shutdown retains the endpoint until the VM departs.
- `client/daemon/root.Root` retains the private catalogue, stable `owner.token`,
  kernel lock, registry witness, and original listener-owner monitor. Its
  `start_listener` publishes a parked `client/daemon/listener.Listener` before
  `begin` releases socket acquisition. `control_state` permits existing control
  sockets to inspect drain progress without widening `ready` or new admission.
  Shutdown enters `Stopping` and runs held-input return in a bounded Weft task.
  `manager.DrainHeld` snapshots resident callbacks; the task invokes them outside
  the registry so authenticated delivery can call `frame_authority` there.
  `root.Returns` consumes the task's final report before session cancellation.
  `ConnectionClass.Claim(claim_digest)` is the `/v2/claim` parser class
  (1 KiB, no delivery allowance). Every reservation passes `admission`, which
  refuses a second `Claim` allocation for the same digest while one exists;
  the allocation already lives from the HTTP request to the socket process's
  DOWN, so that check is the whole one-upgrade-per-claim bound.
  `acquire_claim` reports it as `ClaimInFlight` (409) apart from `NotAdmitted`
  (503). Claim sockets are cancelled with session sockets at drain.
  Task completion never replaces the original lifetime monitor's cleanup proof.
  Connection admission uses startup-owned `[daemon]` limits, defaulting to
  64 owners and 512MiB of accounted payload:
  inbound message limits plus 8MiB of bounded delivery allowance per session
  connection, with no exact BEAM heap/RSS claim. Only the original socket DOWN
  releases a transferred reservation.
- `client/daemon/listener.Bound` carries the selected port and original Mist
  supervisor. `terminate_supervisor` only requests shutdown; the original
  supervisor DOWN supplies retirement evidence. Root shutdown retires sessions
  before closing control sockets and the listener. Lost listener proof retains
  the root's recovery-blocked lock.
- `serve.Settings.domain_paths` carries exact persisted memory and index paths,
  including imported filenames and session-only mappings. The manager captures
  the immutable `Domain` before `instance_host.prepare`, then passes it through
  `Assembly.build` without exposing the catalogue connection. Managed resolution
  uses the session registration's runtime configuration independently of the
  domain's configuration. `None` preserves embedded fixtures' beside-session
  layout. `serve.build_domain` loads the domain's stored configuration only to
  refuse a file no session could open under;
  `serve.assemble_in_domain` receives the original shared services capability.
- `client/daemon/domain.Services` retains one original `history.Shared`.
  `build` publishes Services cleanup before starting history.
  The registry's capacity-bounded domain book includes closing and blocked slots;
  waiting sessions consume session slots. `DomainOpened`, `DomainFailed`,
  and `DomainRetired` carry exact domain incarnation identities.
  A normal `DomainRetired` remains authoritative even if a late builder result
  or fault arrives. During ordinary closing it preserves parked waiters for
  replacement; in other phases it stops remaining dependents.
- `client/internal/shared_history` prepares a parked original coordinator,
  then owns its search index and at most one read-only history source. Source
  metadata and bounded descriptor/fragment reads advance between actor turns.
  `history.seam_for` binds calls to the current session, while
  `supervised_shared_commit_pull` forwards session-bound commit hints. Fresh
  source authorization precedes ranking and exact reads; stored index locators
  do not grant access. Retirement succeeds only after actual close results and
  the original owner exits normally. Failed close retains the owner and handles.
  A call arriving while the owner is opening its index, or while it is indexing
  a commit hint of its own, is held in a waiting list of at most eight and
  admitted the next time the owner reaches `Ready`; the terminal phases
  (`StartupFailed`, `Blocked`, retirement) drain that list with their own
  reason. Only a call arriving while *another caller's* request is in flight is
  refused immediately. Replies carry `tools/history.Refusal`, so the arm that
  decides a refusal also decides its model-facing sentence: `IndexNotReady` and
  `IndexBusy` say the request was fine and to send it again, and only
  `IndexRefused` blames the request.
- `manager.Summary` reports session occupancy separately from `domain_capacity`,
  `domain_occupied`, and `domain_blocked`. Saved session metadata does not prove
  domain retirement. An open against a normally closing domain reserves a
  parked session and immediately returns `Opening`; it consumes session
  capacity while the original domain continues to consume domain capacity.
  Only the original witness's normal exit permits a replacement domain to
  start. The session operation selects replacement services after publication;
  cancelled waiters never start, and cleanup failure cancels all waiters while
  retaining the domain reservation. A domain with no dependent session is
  cancelled at once, so its services are never handed to a later session; an
  open that arrives while it is closing parks and is admitted against the
  replacement. An assembly fault reports `Stopping`
  because Weft's ordered cleanup has already begun; only a cleanup failure
  reports `RecoveryBlocked`, so `Summary.blocked` counts custody that will
  never release. Failed cleanup retains admission capacity and prevents
  normal daemon shutdown.
- `manager.Status` joins the live slot with the durable registration, and both
  halves are load-bearing. Where there is no slot the catalogue state is the
  answer: a record still `catalogue.Reserved` reports `Reserved`, not `Saved`,
  or `FailedStart(reason, at)` when the catalogue kept why its start failed
  (protocol-change/093: `remember_failure` writes the row through
  `keep_start_failure`, which cleans the text with `text_hygiene.single_line` and
  `glance.clip` to 512 bytes; the next real attempt in `prepare_slot` clears it).
  The wire keeps `state: reserved` and adds an optional `failure` member.
  Reading liveness alone made an unreconciled creation — an identity with no
  database behind it — indistinguishable from an openable session in a listing,
  and every selection of one was refused `NotInitialized`. `tui/daemon/selection`
  now declines such a row locally and names the create retry it needs.
- `manager.StartFailed` is distinct from `manager.StaleOperation`. A build that
  returns an error has its slot deleted the moment ordered cleanup drains,
  usually before the requesting terminal's first `operations.get`, so the read
  would otherwise be answered "some replacement overtook you" for an open that
  never started. `Book.failed_operations` remembers the failing operation per
  session — one entry each, capped at the slot limit, dropped when that session
  opens again — and the reason itself is deliberately not kept: it can name the
  session path, and `daemon.session_start_failed` already carries the class.
- `client/daemon/main.start_class` classifies a start failure into a stage, a
  class, and the structured detail that class permits. Only values proven free
  of a path or a credential may be logged, which is why the reason string is
  matched rather than recorded. The one exception is an `executor_unavailable:`
  reason: `executor_detail` logs it as `reason` (clipped to 512 bytes) unless it
  contains a path separator, in which case the class alone is logged, because
  a storage error and an executor's own sentence can name a path.
  `serve.storage_open_refusal` renders a held
  writer lease with its expiry so the classifier can emit class `lease_held`
  with `lease_expires_at_ms` — after an unclean exit that expiry is the entire
  answer to when the session reopens. See
  `docs/architecture/sessions.md`, "Reopening after an unclean exit".
- `client/daemon/manager.{frame_authority, FrameRefusal}` — per-frame
  authorization is one registry dispatch that answers the daemon epoch, the
  session incarnation and the session authority together, widest fence
  first, and is still a live read on every check. The four refusals
  (`StaleEpoch`, `StaleIncarnation`, `Unauthorized`, `RegistryUnavailable`)
  stay distinct so the transport never reports a revocation as an outage.
  The control listener keeps using `session_authority`.

- `client/internal/instance_owner.{Owner, Part, CloseOutcome}` retains
  published cleanup independently of a builder. Weft orders builder exit
  before the holder's cleanup run; `StillClosing` and `RecoveryBlocked`
  retain reservations rather than authorizing replacement. Cleanup order is
  `Runtime`, `ToolConfig`, `Services`, `Broker`, `Helpers`, `Mcp`, `Storage`,
  `Namespace`. The publication
  handoff in `instance_owner.start` and the registry handoff in
  `lifetime.start` are both bounded at five seconds, so a wedged start or
  close settles with a verdict instead of holding the registry forever.
- `client/internal/instance_host.Host` separates parked preparation from
  assembly. The long-lived registry must call `prepare`, retain the witness
  and monitor it before `begin`; Weft scope lifetime includes its creator.
  The builder remains alive after a successful open. The daemon entrypoint
  uses these owners through `manager.Assembly` and `serve.assemble_in_domain`.
- `client/protocol.{CommandEnvelope, Command}` — the client→server
  envelope `{v, id, cmd, body}` and its seventeen commands (`Subscribe`,
  `CatchUp`, `Prompt`, `PromptContent`, `Steer`, `FollowUp`, `Abort`,
  `Approve`, `Deny`, `Fork`, `Navigate`, `Compact`, `CreateStrand`,
  `ListModels` (wire name `models`), `SetConfig`, `ListSchedules` (wire name
  `schedules`), `CancelSchedule` (wire name `schedule_cancel`)) plus `UnknownCommand`,
  which keeps an unrecognized name as data. `HistoryLineage(from)` (wire name
  `history_lineage`) is the strand-scoped history read (protocol-change/072): it
  begins a bounded transfer (`transfer.Lineage`, step `ReadLineage`, checked by
  `accept_lineage`) of the records on the path from one entry down its parent
  links, at most 100 and 2 MiB, oldest first, from `snapshot_reader.lineage`. A
  client names a strand by its leaf and pages by the parent of the oldest record
  it holds, so the transfer has no cursor (`more_after` is null). It is
  read-only, so an observer's attachment may issue it, and it is authorized per
  frame as `history` is.
- `client/protocol.{EventEnvelope, Event}` — the server→client envelope
  `{v, reply_to?, event, seq?, body}` and its events (`SnapshotEvent`,
  `EntryEvent`, `OpTransitionEvent`, `StreamDeltaEvent`, `UsageEvent`,
  `UsageObservationEvent`,
  `EscalationEvent`, `StrandResultEvent`, `ErrorEvent`, `UnknownEvent`),
  with `Snapshot`, `Strand`, `LiveOp`, `EntryRecord`, `EscalationRecord`,
  `Denial`, and `ModelInfo` as the body shapes (`ModelsSnapshot` is the
  `models` command's reply).
- `client/protocol.{ListSchedules, CancelSchedule, SchedulesSnapshot,
  ScheduleInfo, ScheduleWake}` — the operator's scheduling surface,
  `protocol-change/013`. `schedules` `{}` lists every schedule the
  session holds — operator `[[schedule]]` tables first, then every live
  model-created cell — as a `snapshot` mode `schedules`; `schedule_cancel`
  `{target, name}` retires one model-created schedule and replies with
  **the listing as it stands after the cancel**, so a client re-renders
  from one round trip. A row is `{name, target, owner, when, wake, fired,
  body}`, every field always present: `{target, name}` is a schedule's
  durable identity, which is why both are required on a cancel; `owner`
  is the wire string a client renders (`"operator"`, or the owning
  strand's name) rather than a discriminated type, because the host knows
  which kind a row is and a client cannot; `when` is
  `scheduleseam.describe_timing`'s rendering, printed verbatim and never
  parsed; `wake` is the wire's one boolean here, and in Gleam it is
  `ScheduleWake { WakesIdle | SteersOnly }` with the boolean confined to
  the codec — 012 declined the "frozen contract" escape for a `Bool`
  while the field was still being minted. Refusals: an operator table is
  `conflict` naming the configuration file and the restart; nothing live
  is `bad_request` (a name never used and one already cancelled are the
  same absence, since the store keeps no tombstone); a hub with no
  scheduling plane answers `schedules` with an empty listing on the
  `models` posture and `schedule_cancel` with `unsupported`, because a
  cancel that cancelled nothing must never read as one that worked.
- `client/protocol.ProtocolFault` — what a malformed frame decodes to;
  nothing here crashes.
- `client/gateway.{Gateway, Options, Message, start}` — the hub actor,
  one per served session, over a `runtime/api.Runtime`.
  `with_catalog` and `with_registry` supply the two things `set_config`
  validates against: the model catalogue behind `model_name`, and the
  registered-name projection behind `active_tools` (derived from the same
  registry the effect wiring dispatches through; without one, active-set
  changes are refused in band).
  Durable pulls skip per-strand leaf reads when the new entry cut is empty:
  no head can be attributed, so no branch can change the attribution cache.
  A nonempty cut retains the original per-strand leaf reads and claim order;
  ownership, result and operation phase reads remain unchanged.
  `gateway_read_test` counts the store calls at 1/8/64/128 strands and checks
  once-only fast terminal results. `gateway_read_fixture` supplies the same
  real gateway pull to the isolated SQLite benchmark.
- `client/gateway.{attach, detach, handle_text}` — the transport seam: a
  connection is a `fn(String) -> Nil` sink, inbound frames arrive as
  text, and nothing in the module knows about sockets. `attach` returns
  `Error(Nil)` when no hub incarnation is bound; the WebSocket transport
  closes that attachment rather than retaining an invented connection ID.
- `client/gateway.{commit_forwarder, supervised_commit_forwarder,
  tap_provider, tool_output_observer, with_bus}` — the composition-layer
  seams: the runtime writer's post-commit publication becomes a pull
  hint; an injected `effects.ProviderSurface` is wrapped so provider
  deltas tee to the hub while the runtime's effect process consumes the
  stream unchanged; and `tool_output_observer(bus, session)` is the
  `wiring.Config.observe_output` resolver that publishes each running
  call's output window on the bus as `ToolOutput` under the session's
  canonical id, which the hub — given the same bus by `with_bus` — pushes
  to subscribed peers as `tool_output` (`protocol-change/031`). The
  wrapper forwards explicit cancellation and monitors that effect process;
  either cancellation or consumer death tears down the inner handle. The
  forwarder binds a reclaimable Weft reference address. The writer's
  `Routed` subscription resolves it for each hint, so a restart neither
  requires resubscription nor interrupts the writer.
  `tap_provider_with(surface, to:, also:)` is `tap_provider` with a second
  observer factory on the same relay: `also(spec, generation)` is asked
  once per request with the hub's own request identity, and its callback
  sees every stream event after the hub's. `client/serve` passes
  `blocksummary.observer`, so the live summary feed costs a callback and
  no extra relay processes.
- Provider observation layers retain the inner preparation capability and its
  timeout. `provider_relay.observing` and `previewing` build both outward
  facades from that capability, so adding a layer does not recursively copy
  both facades of every predecessor. Preview factories still execute in the
  observer process. `extension/hooks.wire` similarly captures each wrapped
  hook or tool function before the record update. Copy-size regressions cover
  sibling-slot independence and every provider observation layer.
- `client/provider_relay.{prepare, wrap}` — the shared provider-wrapper
  ownership seam: `prepare` returns a minimal public custodian before it
  releases the guard, while `wrap` is the prepare-and-begin compatibility
  facade. The
  guard remains the inner surface's direct consumer, and a separately
  monitored observer runs the synchronous callback before each event is
  forwarded. The guard installs its drain monitor on the inner owner before
  `begin`, and the custodian
  adopts the guard, leaf observer, and transitive inner stream owner before
  each begins work. A terminal is not forwarded until that original monitor
  reports a normal exit. Cancel travels inward, an unacknowledged cancel
  becomes terminal `CancellationUnconfirmed` after one fixed grace, and the
  custodian remains alive until the registered subtree drains. Guard or
  observer death becomes a prompt in-band transport failure only after that
  drain is proved.
  The guard itself is a **`weft/state_machine`**, started `sm.unlinked` by the
  consumer it serves so a guard crash reaches the custodian's worker adoption
  rather than the consumer's link. Its state ADT is `Phase` — `Parked` (the
  wait for the begin permit), `Forwarding`, `Cancelling`, and the three ways
  this relay ends (`ProvingTerminal` holding the terminal the observer has
  already seen, `ProvingFailure` bounding the drain wait after the relay's own
  worker failed, `Proving` waiting out an answer already sent or deliberately
  withheld). Its data is `Awaiting` before the permit and `Relaying` after it,
  which is where everything that moves per event lives: the outstanding
  observation, the events queued behind it, and the inner owner's drain proof.
  Both deadlines are therefore structural rather than scheduled: the
  cancellation grace is a **state timeout** on `Cancelling`, which is what
  makes it one fixed proof deadline a flood of late deltas cannot renew, and
  the request deadline is an **event timeout** re-armed by each forwarding
  step that leaves the guard waiting on the inner stream. A parked guard
  selects three things — the permit, the control subject, its consumer's
  monitor — because the stream's own channels are created by the work the
  permit authorises, in that process; the same step that grants the permit and
  transitions to `Forwarding` or `Cancelling` widens the mailbox with
  `sm.with_selector`.
- `client/server.{Config, Auth, Server, serve}` — the `mist` websocket
  transport on `/v1/ws`; `LocalAuth(token_path)` mints a startup token
  into a `0600` file, `BearerAuth(token)` is the caller-supplied one. The
  whole surface is `@internal`: it attaches through `gateway.attach` with
  one shared bearer and no principal or role, which protocol-015 leaves no
  production route for, so only this package's own tests may start it. The
  daemon listener in `client/daemon/server` is the production route.
- `client/install.{root, helper, helper_name, gleam_compiler, erl, seed,
  seed_directory, existing_file, existing_directory, bundled_helper,
  bundled_seed, first_of}` — where this Loom is installed, and what ships
  beside it. `root()` is `code:root_dir()`: the unpacked release tree for
  a release, the OTP installation root for every other run. Everything
  else is a path built onto it and *probed*, so existence is the whole
  discriminator and nothing special-cases a development host. `erl()`
  names `erts-<vsn>/bin/erl` with the version read from the live system
  rather than globbed for, so it is the emulator actually running the
  harness. `first_of` is the ladder itself — the first rung that answers
  wins, and no rung below it is evaluated.
- `client/grants` — decoding the runtime's opaque escalation JSON back
  into `broker/policy.Grant`, and encoding it again. Pure and total.
- `client/effect_abort.{Message, supervised, abort}` — the late-bound route from
  an Agency reap to `broker.abort`; see "A reap also cancels the child's broker
  executions".
- `client/escalate.{Config, Message, Refused, Decision, Escalations, OperatorDecision,
  seam, start, none, record_id, action_record_id, action_digest, action_preview,
  notify_decision, notify_spawner_decision, decision_notice_text,
  default_config}` — parking and async
  detachment: what a production tool call does when the broker refuses it on
  policy. `seam` closes over a process *name* (the Agency's knot, the Agency's
  answer) and `start` puts the runtime behind that name after `api.open`;
  `record_id` is the deterministic `{strand, tool, wanted diff}` want digest
  (with a limit grant contributing its field and not its model-supplied
  magnitude), and `action_record_id` pairs that coarse want with `action_digest`
  so concurrent async questions for different actions on the same want do not
  overwrite one another; `action_digest` (`harness/tool_table`'s, under the name
  used here) is over the call's effective arguments
  canonicalised (objects key-sorted recursively, arrays left ordered), which is
  what an approval binds to; `action_preview` is its bounded human rendering,
  display-only and cut at 2 KB on a codepoint boundary; `Config.max_records`
  caps the distinct records a session will file and `Config.max_asks` caps the
  unconsumed questions any one coarse want may put; when the short grace park
  window closes (`default_config` sets 5s, polling every 200ms) with the record
  still `Pending`, the detached seq is recorded under `client/escalation_async/`
  and a later operator decision through `gateway` calls `notify_decision`,
  which wakes or steers the strand via `client/notice` (never waking a
  subagent); a spawner's operator's decision through `remote_decision` calls
  `notify_spawner_decision`, which also wakes an idle remote child within its
  spawn deadline (`notice.deliver_to_remote_child`);
  `none()` is the no-plane seam under which a refusal settles exactly as it did
  before escalations existed.
- `client/gateway.attached` — how many connections are attached right
  now. The honest answer to "is a human there?", which is what the
  escalation seam asks before it holds a call open. A hub that is gone,
  that dies mid-question, or that does not answer inside a second all
  count as nobody attached rather than exiting the asker.
- `client/catalog.{Catalog, CatalogModel, Dialect, parse, gateway}` —
  the model catalogue: a total, strict parser for the `loom.toml`
  format (via the `tom` TOML package; `docs/examples/loom.toml` is the
  worked example) and the builder that turns a catalogue into the
  provider gateway's registry — one provider per entry, named by the
  entry (so durable identities store `{catalogue-name, model_id}`),
  one route per `[roles]` row, a positive per-model `max_images` limit
  (default eight), and one rate card per entry that carries
  an optional `[models.<name>.pricing]` table (US dollars per million
  tokens; `input` and `output` required, the two cache rates defaulting
  to `input` so the default over-reports rather than hiding spend). An
  entry with no table is unpriced and its usage records keep the zero
  cost the adapters write. The hub serves it as the `models`
  listing and resolves `set_config`'s `model_name` against it; `serve`
  loads it from `--config` or shapes a one-entry catalogue from the
  `LOOM_*` environment. `Catalog.lsp_servers` is decoded by
  `client/lsp/profile.decode_servers`, not here: `catalog` checks only
  that `[lsp]` is a table and hands over its entries.
- `client/secrets.{Source, Entry, Failure, Capture, Runner, parse,
  resolve, store, host_runner}` — the `[secrets]` table of the same
  `loom.toml`: how the daemon *obtains* a named credential the operator's
  shell never exported. One source today, `Command(argv)`, run on the
  host and outside every jail with the daemon's own environment, bounded
  by `default_timeout_ms` (10s), stdout less one trailing newline as the
  value — and empty stdout is a failure rather than an empty value, so
  such a name keeps falling through to the environment. The entries run
  on each session create and open rather than once per daemon, so a
  rotated token is picked up with no restart, at the price of one serial
  pass over the entries per open. `store` layers the resolved pairs over a
  base `provider/secret.SecretStore` — resolved name wins, everything
  else falls through to the process environment — and that layered store
  is `Settings.secrets`, the one seam `api_key_env` (models and MCP), an
  extension's bound egress secret, and `[tools] env` all read. A failed
  entry is a `secrets.unresolved` warning carrying the name and an exit
  status, never output and never a refused session.
- `client/catalog.OpenAiResponses` — the `openai-responses` dialect requires
  `auth = "api-key"` and a nonempty `api_key_env`, and defaults to
  `https://api.openai.com/v1`. The existing `openai` spelling remains
  Chat Completions. Older dialects still refuse `auth`; all API-key entries
  refuse `profile` and arbitrary `headers`.
- `catalog.CodexSubscription(profile)` requires `auth = "codex"` and a
  bounded ASCII profile name for the compatibility `codex-subscription`
  spelling. It rejects `api_key_env`, `base_url`, and arbitrary `headers`.
  `catalog.gateway` registers a
  `provider/gateway.CodexSubscriptionProvider`; `serve.adapter_api` keeps the
  distinct `"codex-subscription"` durable identity. Inference uses the fixed
  public Responses API with the native SIWC grant. Authenticated `/v1/models`
  exposes account-visible IDs only; context and reasoning properties remain
  catalogue configuration.
- `catalog.ClaudeAgent(command)` requires a non-empty argv and an
  `api_key_env`, and refuses `auth` and `base_url`. `catalog.gateway` registers
  a `ClaudeAgentProvider`, and `serve.adapter_api` keeps the distinct
  `"claude-agent"` durable identity.
- `client/claude_agent/desk.{Desk, Message}` is one actor for the whole daemon,
  started by `daemon/main` and given to each session's gateway with
  `gateway.with_agent_transport`. It holds the table of agents, and alone decides
  who may use one: two requests never share an agent. Its tool server listens on
  loopback only.
- `client/claude_agent/session` is one actor for each agent program. It ends the
  program when a request is cancelled, a reply is cut short, or the program goes
  on without being asked. `dialogue`, `reply`, `launch` and `tool_server` beside
  it are pure. An agent is used again only if `dialogue.next` proves that it holds
  the request's whole conversation; anything else starts a new one
  (`docs/architecture/claude-agent.md`).
- `client/codex/profile_control.{Command, ControlEvent}` is the native operator
  vocabulary, passed over an in-VM `Subject` and never over a wire.
  `Status`, `LoginBrowser`, `Logout`, and `Models` enter
  `codex/transport.command`; the CLI monitors its parked `http.PreparedRequest`
  before calling `begin` and accepts completion only after normal owner drain.
  Events are closed types: `Permission` (`PlanEnabled`, `IdentityOnly`) and
  `SignIn` (`SignedOut`, `SignedIn(permission)`) replace status strings.
  `LoginInstructions` carries the bound loopback port, and the CLI builds the
  literal `/auth/start` URL from it with `oauth.start_url`, never the issuer
  redirect or returning identity hint. There is no device command.
- `client/codex/transport.{transport, command, prepare_with}` owns each native
  operation in one witnessed managed task. Its worker creates and publishes
  its own begin subject before preparation returns. The same `weft.Ledger`
  covers authentication HTTP, the callback listener, and inference HTTP;
  every owner is adopted before admission and its original drain witness
  remains required after cancellation or worker loss.
- `client/codex/credentials.{Binding, Grant}` keeps issued client, stable host
  URI, verified subject, and optional grant in a bounded private versioned
  record. `profile.{auth, execute}` acquires an existing kernel launch lock
  for each bounded credential operation, rereads the record, and saves
  rotation atomically. It releases the lock before inference starts, permits
  several profiles without a VM-global token cache, and allows control while
  a stream is active. Login holds the lock for the browser attempt; contending
  operations can report `profile_busy`.
- `client/codex/oauth.{Services, Attempt, Callback}` owns browser PKCE,
  dynamic-to-issued client registration, state, nonce, refresh and revocation.
  `oidc.Verification` distinguishes browser nonce validation from refresh
  subject continuity. Gose pins RS256 to the fixed issuer JWKS and validates
  issuer, issued-client audience, expiry and subject; multiple audiences
  require a matching authorized party. Time claims allow only five seconds
  of UTC clock drift, and fixed `invalid_identity_*` labels identify the
  rejected check without copying token claims, key IDs or parser excerpts.
  Browser nonce and refresh subject checks remain exact. Identity-only grants
  are saved,
  including grants without a refresh token, while plan inference requires
  `resource.invoke` and `chatgpt.tokens.use.direct`.
- `client/seat_usage` and `client/seat_usage_cli` are `loomd seat-usage`: seats
  (`{"label","provider","token"}` per line) arrive on standard input only,
  each token lives in an opaque closure so `string.inspect` cannot print it,
  and refusals are closed reason codes carrying a line number and a valid
  label, never line text. Each seat is asked one read-only usage endpoint (no
  model request, so no `--probe`) through `codex/network.fetch_adopted` with
  a per-request timeout, a 256 KiB body bound and `weft.limit` concurrency.
  `seat_usage.to_pool_events` maps a reading onto `provider/pool` events and
  nothing calls the pool from a request path. The module doc cites where each
  endpoint and field was verified. `ffi_os.read_stdin_line` is the one shim:
  no stdlib reads standard input.
- `client/demo.run` — the M3 acceptance flow end to end, executed as a
  test and runnable as `gleam run -m client/demo`.
- `test/client/tui_e2e_test` + `test/support/terminal` — the real
  `loom` binary against a real `serve.boot`, in a real terminal
  (`tmux` on a socket minted per run from the VM's OS pid, declared
  geometry, every wait a predicate over pane content with a deadline). Neither
  side of the protocol is fake; only the model is scripted. The socket name
  must stay unique per run: `tmux -L` sockets live in one per-user directory
  shared by every checkout, and a fixed name once let a concurrent run's
  `kill-server` end this one's pane (a `/dev/ttysNNN: No such file` line in
  the TUI's stderr) or leave its keys and captures following the other run's
  session.
  Skips — loudly — when `tmux` or `go` is absent.
- `test/support/tui_driver` is the in-process real-client companion.
  Each actor owns a socket ingress and a separate model inbox, and uses
  `tui.connect_remote` and `tui.run_script` for the shipped handshake and
  loop. Selected socket messages move through the model inbox in order;
  sharing that inbox with the socket would let re-delivery reorder frames.
  `two_virtual_tuis_share_one_real_session_test_` in `tui_e2e_test` checks
  two distinct prompt/reply round trips, equal decoded records once in
  order, rendered replies, fresh-subscription recovery, and both detaches.
  The next prompt waits for the clients' idle phase, not merely the
  assistant entry. `tui` and the existing pinned `etui` are test-only
  dependencies; neither enters the server's production dependency graph.
- `test/support/provider_http.{Exchange, Latest, ObservedRequest, with_server}` is
  a finite loopback Anthropic peer for the separately shipped daemon. It
  checks the latest user text or exact successful tool result before consuming
  one script step, and returns bounded request evidence. `ToolUseExchange`
  emits a fixed call; `ToolResultExchange` requires its nonempty ID and complete
  single text result with `is_error: false`. `ComputedExchange` is the one step
  whose reply is built when the request arrives, for handles the harness mints
  while a fixture already runs — a background job's id lives in the text of the
  tool result that announces it. Its matcher stays exact: either the complete
  user text, or the provider's own invocation identity when the result's text
  is the unpredictable half. Only the answer is computed, and only from
  retained request evidence the caller still asserts on. Text steps retain the normal
  human-attribution projection. Tests pass the actual HTTP tool-use stream
  through the production decoder and encode results through the production
  adapter. Exact refusal reasons distinguish limit checks from script mismatch.
  A refused, replayed or missing request makes the final report fail. The
  wrapper retains original listener and script-actor monitors outside its
  bounded callback. `tui_shipped_multiplayer_test` uses ordinary provider
  configuration and a public dummy key, then compares three native drivers'
  exact durable records, authors, rendered answers and idle completion across
  two turns and an operator's detach/rejoin. No fixture writes the answers
  into the session store or injects a transport into the shipped VM.
  The same fixture checks invitation boundaries against a second resident
  session in another workspace. Owner-positive metadata, operation and upgrade
  checks distinguish authorization refusal from a missing target. A raw valid
  observer `set_config` frame checks the gateway independently of the TUI guard.
  A later owner-acknowledged membership revocation closes Bob's live raw and
  terminal attachments. Surviving clients receive Alice's next configuration;
  Bob retains his old cut and cannot reattach, although control authentication
  still succeeds. This is distinct from the scripted admission/delivery race.
  The real `/sessions` selector also retains the original adopted channel when
  membership in its highlighted target is revoked before Enter. An owner
  attachment proves the target still works; Alice's next shared configuration
  update proves the original attachment and socket still carry traffic.
  After membership is restored, Alice switches A-to-B-to-A while Reader stays
  on A. Two further provider turns establish independent histories, and Alice
  returns to A's original epoch/incarnation with records equal to both peers.
  The turns are sequenced; simultaneous provider execution is not claimed.
  Its later live-tool stage creates A2 in A1's workspace. An ordinary bash
  invocation remains held while Alice first fails to select A2, then completes
  separate A2 and B turns. Host release follows both turns. Exact invocation,
  result and final-answer records converge on the two A1 peers and Alice after
  her return; fresh A2/B captures retain their own histories. This uses all
  eight provider script steps and preserves the original cleanup deadlines.
  Workspace markers prove benign execution, not filesystem confinement.
  `daemon_shipped_stop_test` holds a real HTTP response in A while B completes
  turns before and after A's stop. Exact provider-socket closure precedes the
  owner's `Saved` observation. Explicit reopen resumes A in a new incarnation:
  two equal HTTP requests correspond to one durable user admission, an
  interrupted settlement and a final answer. The fixed held peer owns its
  sockets in one managed worker and routes observations through an actor's
  reply protocol. Framing and closure negatives exercise its actual boundaries.
  This proves cooperative stop/recovery, not an uncooperative drain or a kill.
  `daemon_shipped_schedule_test` changes only a Saved session's configuration
  to add an overdue one-shot. A live peer progresses while a read-only SQLite
  cut proves no firing or transcript mutation. Explicit open fires it once;
  another stop/open preserves its exact durable fired cell and all message
  records. This uses ordinary configuration and the real scanner, not a poke
  or injected clock. It does not cover recurring cursors or memory-file absence.
  `daemon_shipped_jobs_test` is the background-jobs acceptance. A scripted turn
  backgrounds `tail -f build.log`; the fixture appends three lines from outside
  the jail; the next turn's poll must find the job pending; a kill produces a
  terminal state naming the owner and carrying the helper's `cancelled`
  witness, and that same poll — ordered after every byte the helper sent — must
  carry exactly those lines, the staged spill and the cursor they advance to;
  and the payload must be gone. How that last one is proved is decided once
  from the platform (`PayloadIdentity`): a birth-qualified fence over the pid
  the payload publishes where the host shares it, and the terminal record plus
  the jail's containment where `bwrap --unshare-pid` hides it. A second
  scenario runs the same door from code mode through a real hermetic build and
  a real satellite, and proves the durable half of independent lifetimes: a
  later program finds the record under its own id. It asserts no state, because
  a code-mode teardown aborts its whole operation and takes the job with it —
  `docs/next.md` owns that. A third SIGKILLs the VM and proves the sweep
  commits `Lost`, the model's own poll reads it, and the start marker the
  fixture removed stays gone, which only a respawn would undo.
  `daemon_shipped_confinement_test` is the product-level half of the state-root
  masking claim the sandbox self-test probe makes at the helper level. Two
  sessions on one fresh state root: B is created first so its conversation
  database exists, then A runs four foreground `bash` calls, three of them at
  the daemon's own `owner.token`, `catalogue.db` and B's database by absolute
  path, and one that writes a per-run marker inside A's workspace and reads it
  back. The negatives assert on the secret rather than the error, because a
  masked path does not refuse the same way twice: a protected file is bound to
  `/dev/null` on Linux and reads as zero bytes, a protected directory becomes a
  read-only tmpfs, and Darwin denies all three. So the assertions are that the
  token's own bytes, read from the host, and the SQLite header never reach the
  model, and that B's database open failed or produced nothing. Every command
  ends in an `echo` carrying its own exit status, so a refusal is still a
  successful tool result the scripted provider's `AwaitToolResult` steps match.
  A host-side existence check runs before the negatives, so a moved layout
  fails as "path absent on host" rather than passing vacuously, and the
  positive fails a jail that runs nothing at all.
- `test/support/enforcement.{Enforcement, probe, unavailable_reason}` measures
  whether the `loom-exec` beside a shipped server can enforce a policy on this
  host, by running one harmless jailed command under `PlatformEnforcement`. An
  OS name and the presence of `bwrap` establish nothing. Every shipped fixture
  that needs real confinement gates on it, each passing its own label so a census
  learns which declined, while the reason after the colon stays one string with
  one declaration in `.github/declared-skips-linux-gate`. It panics rather than
  skipping on a missing, unstartable or failing helper: that is a broken
  shipment, not an environment without a jail.
- `client/agency.Config.subagent_model` — the host's `subagent` route,
  resolved, as a closure: `Ok(#(identity, thinking))` seeds a spawned
  child with that model and that level, `Error(Nil)` inherits the parent
  wholesale. A closure for the same reason `clock` and `rest` are — the
  Agency is built before `api.open`. `Config.models` carries the catalogue's
  explicit choices as identity/thinking pairs. An optional spawn `model`
  selects one by catalogue name before consulting this default route.
- `client/agency.{Config, Message, seam, start, reaping_hooks,
  child_name, is_subagent, frame_message, frame_brief,
  child_notice, ChildFacts, result_schema_prefix}` — the Agency:
  `tools/agent`'s messaging seam implemented over a live runtime. `seam`
  closes over a process *name* so it can be built before `api.open`;
  `start` puts the returned runtime behind that name. Everything with
  teeth lives here — the descendant-only addressing rule, the depth and
  fan-out caps, the multi-handle wait loop, the lineage ledger's four
  reconciliation branches, the lazy deadline reap, the result contract a
  spawn's `result_schema` writes and the child is judged against, and the
  framing that marks another agent's text as data. `child_name` mints
  `sub:{parent}/{slug}-{digest}`, the digest being
  `agent.call_site_digest` over the caller's coordinates and the `Minter`
  inside them. `owns(runtime, ancestor:, strand:)` is the addressing rule
  exposed for a seam outside the messaging plane —
  `client/scheduleseam` asks it whether a schedule's target is a strand
  the caller spawned — and it fails closed at every step: an unreadable
  ledger, a strand with no cell and a cell that will not decode all
  answer `False`, and the relation is strict, so a caller meaning "itself
  or a descendant" says so at its own door. `is_subagent` is not a
  substitute: it says a name was minted by *an* Agency, not by whom, and
  a sibling's name is shaped exactly like a child's.
- `client/codemode.{Config, Toolchain, seam, discover, toolchain,
  install_prefix, toolchain_mounts, clear_of, default_config,
  execute, exec_config, build_config, exec_root, execution_policy,
  sockets_under, socket_directory, host_socket_directory,
  reaching_socket, translate, pooled_budget}` — code mode: `tools/codemode`'s seam
  implemented over the real pipeline, the other package this one exists
  to join (`tools` cannot see `codemode`, which already depends on it).
  `discover` locates `gleam`, `erl` and a verified build seed or says
  what is missing *and how to supply it*, each executable through
  `locate` — the tree this server shipped in first, `PATH` second;
  `seam` closes over a `Config` and needs no process
  name, because the broker it dispatches through already exists;
  `execute` prepares a per-execution directory, drives vet → compile →
  run under the caller's own `{op_id, step_id}`, restates the pipeline's
  two enforcement reports in the tool's vocabulary, and removes the
  directory again. In daemon workspaces, `client/internal/build_cleanup`
  removes the socket and token first, then moves the private build into
  one of three reserved directories before returning. An unlinked worker
  deletes only that retired tree. If all slots are busy or the move fails,
  the caller does the deletion. Standalone runs clean up inline.
  `Config` carries no `vet_policy` of its own: it
  carries `surface`. `clear_of(toolchain, writable_roots:)` refuses a
  toolchain one of whose read-only mounts would cover a writable root,
  `/proc` or `/dev` (`protocol-change/057`). `install_prefix` resolves no
  symlink, so a merged-usr `/bin/erl` found through `PATH` gives `/` and a
  symlinked `~/bin/gleam` gives the home directory; the refusal is the
  choice over resolving the link because resolution needs an `@external`
  and a resolved target can still be `/` or `$HOME`.
- `client/codemode.launch_refusal` — what policy composition would
  refuse a satellite launch for: `tools/codemode.RunRefused` carrying the
  exact grants that would satisfy it, or `NothingRefused`. `execute`
  wraps the pipeline's `satellite.Launcher` with it and reports the
  answer outward beside the outcome, which is the whole of what makes an
  escalation record *mintable* from inside code mode (#97). Public
  because it is the wrapper's entire decision and the only part of it a
  hermetic test can hold still.
- `client/codemode.{workspace_seam, workspace_seam_for, search_seam_for,
  over_scratch,
  over_jobs, into_blobs, blob_directory, default_blob_root}` — the harness-side capability
  bridge (issue #16), and
  the half of it that lives on this side of the seam. `workspace_seam`
  builds the eight closures `codemode/workspace`'s router calls: `fs_read`
  and `fs_list` over `tools/fs.resolve_real` and `fs.read_text_file`,
  `fs_write` and `fs_edit` over `fs.resolve_writable` —
  the harness's *own* path boundary and *own* large-file guard, never a
  second resolution — `kv_*` over the session's `client/scratch` store,
  and `emit` over the session's blob root. `over_jobs` is how a
  `Config.jobs` is set: `Some(door)` becomes the `JobDoor` a program's
  `job.*` calls reach, and `None` becomes `workspace.no_jobs()` — every
  arm refusing in band rather than going unrouted, which is the opposite
  of the `schedules` posture and deliberate, because `bash`'s `mode`
  argument offers a job from a tool call whether or not a program can
  start one. `workspace_seam_for` is the same bridge bound to coordinates
  a caller supplies rather than a request's, which is how
  `client/extension/dispatch` builds an extension invocation's.
  `search_seam_for` is the read-only sibling `codemode/search`'s router
  calls (issue #365), composed under `workspace.routing` on both the
  code-mode and the extension path, and it takes the workspace and
  nothing else — a search reaches no store, no schedule and no job.
  Its four closures differ only in which path they put through
  `resolve_real`: `glob` and `grep` resolve the query's root and let
  `tools/search` keep containment by never following a symlink,
  `read_lines` resolves the whole path exactly as `fs_read` does, and
  `stat` resolves the path's **parent** and lstats the leaf beneath it,
  because a `stat` that resolved the leaf would follow the very link it
  was asked to report. `blob_directory` (`blobs`) is the one
  place the store's name is written down. `client/serve.session_blob_root`
  computes the root once, in the session's state directory outside the
  workspace, and hands the same string to the tool context, to
  `into_blobs` and to the jobs spill, so an artifact a program emits and
  an oversized `bash` output that overflowed land in one store under one
  address. `default_blob_root` (`<workspace>/.codemode/blobs`) is for a
  host with no state directory, which in practice means tests and the
  demo; a daemon never uses it. `legacy_blob_directory` (`.blobs`) names
  where earlier releases kept the store, for `client/blobs` and
  `worktree_diff`. Listing is
  the one operation with no counterpart in the tool set — `tool.FileSystem`
  has no primitive for it — so the enumeration is `simplifile`'s, on a
  path `resolve_real` has already contained, bounded before it is
  classified and answered with lstat semantics so a symlink is never
  called a directory.
- `client/history.{Config, Message, index_file, default_timeout_ms,
  index_beside, probe, over_session, with_source, sqlite_generation, start, supervised,
  stop, poke, synchronize, seam, commit_pull, supervised_commit_pull}` —
  the one process that owns this repository's `events/search` index, and
  the seams that reach it. Addressed by a Weft reference, like the Agency
  and scratch store, so the tool seam is built before the holder exists
  and a replacement binds that address and reopens the index. `probe` is
  the boot question: an index that will not open registers no
  `history_search` tool and logs one worded line, never a boot refusal.
  `over_session` binds the holder to one open session's store and takes
  its rewrite generation as a **thunk** (`sqlite_generation`), called
  fresh on every pull, because a precise rewrite bumps it underneath a
  long-lived holder — and a generation that cannot be read skips the sync
  rather than guessing zero. `with_source` records the host's session path
  after sync. `ReadEntry` resolves canonical IDs through that registry,
  validates source identity and returns a decoded entry through a read-only
  SQLite connection. The model never chooses a filesystem path.
- `client/notes.{max_digest_bytes, fence, digest_hooks, digest, cells,
  try_cells, strand_of}` — the `agent/` notes digest injected at run
  start, and the board read `client/checkpoint` shares. `cells` reads an
  unreadable store as an empty board — right for a digest, which a run
  is never held up for — and `try_cells` is the `Result` form the
  checkpoint asks, because publishing "you wrote no notes" over a store
  that did not answer would be a durable falsehood.
  `digest_hooks` **wraps** an existing `run_start` rather than setting it
  (`hooks.with_run_start` replaces, so a setter would silently drop a
  previous layer), resolves the strand from the `OpId` through the
  durable `op.meta` cell, reads the strand's `agent/{strand}/` fact cells
  straight off the session store — hooks are built before `api.open`, so
  there is no runtime handle and no Agency to ask — and renders them
  newest-written-first by register seq, capped at 4096 bytes, fenced and
  attributed. A strand with no notes gets nothing at all.
- `client/blocksummary.{Route, Wiring, Message, route, key, encode,
  decode, jobs, request, parse, read, observer, start, supervised,
  request_timeout_ms, max_answer_tokens, request_deadline_ms,
  max_summary_bytes, source_limit_bytes, scan_limit}` — the block
  summarizer (protocol 050), one **`weft/state_machine`** per session
  that asks the `summarize` role for a two- or three-sentence summary of
  each long reasoning block and each long delivered advice or nudges
  message. `route` resolves the `summarize` role's first identity and
  pins it (`ForResolved`, thinking off, `max_answer_tokens`) with **no
  fallback** to another role or provider; a catalogue that routes none
  gets no machine. The confidentiality check compares services by
  `endpoint(entry)`: the lowercased scheme and host of the entry's
  `base_url`, or `dialect:<name>` when it has none, so entries on one host
  are one service. `settled_admission(catalogue, route.provider)` is the
  set of entry names sharing the summarize entry's endpoint, and
  `jobs(entry, admits:, floor:)` admits a reasoning block only when it
  accepts the message's `provider` (an unknown name is refused). A stream
  names no provider and a role's chain may fall back across services, so
  `observer(name, admits)` observes a request only when `admits` accepts
  its strand identity and `Turn`; production passes `live_admission(catalogue,
  provider)`, the identities for which `admits_live` holds: the identity,
  every chain it heads, and, for a text-only identity on an `ImageTurn`
  (`vision.image_bearing` of the request's context; a poll counts as one),
  the `vision` chain all share the endpoint. Both sets are computed once at wiring time, so no
  catalogue is copied into a relay process. Any other request gets a
  no-op callback. Advice and nudges bodies
  (`advisorslice.delivered_body`) are exempt. The machine has two
  addresses: `Wiring.name` for the tap's `Streamed`/`StreamEnded` casts,
  and `Wiring.commits`, a `writer.Event` address it binds itself in its
  initialiser with `registry.register_self`, which the runtime writer
  names as a `Routed` subscriber — so no forwarder process sits between
  them. A commit hint scans message entries above an **in-memory**
  high-water (set below the first hint's oldest seq, so a restart never
  summarizes history) up to the hint's newest seq, at most `scan_limit`.
  `client/blocksummarybook` paces the work; each launch is a one-task
  `weft` run under `request_deadline_ms` relayed into a per-flight sink,
  cleared only on the run's last word. A settled task asks, bounds the
  answer with `parse` (whitespace collapsed, `Summary:` and quotes
  stripped, `max_summary_bytes` at a word boundary), writes
  `summary/<entry>/<block>` through `Wiring.write`, then publishes
  `bus.BlockSummary(SettledBlock)`. A live task publishes
  `bus.BlockSummary(LiveStream)` and stores nothing. Every failure writes
  and pushes nothing; the first is logged `block_summary.unusable` at
  warning level, later ones at debug. `read(session, blocks)` is the
  `block_summaries` command's exact-key read and returns `Read(board,
  missing)`. **Only the primary strand is summarized eagerly**: a commit's
  jobs are kept when their entry lies within `primary_window` (128)
  entries of `main`'s leaf, and live streams on any other strand are
  ignored (resolved once, then remembered in a set emptied at 32). Other
  strands' blocks are summarized on demand: the gateway, after replying to
  a `block_summaries` read, passes `missing` to `ask_for`, and the machine
  queues each eligible block (the same `jobs` test) that is not already
  waiting or out (`blocksummarybook.queued` plus the settled flights), so
  repeated reads queue nothing more.
- `client/blocksummarybook.{Pace, default_pace, Source, Job, Launch, Book,
  new, streams, tracks, waiting, grow, ended, landed, admit,
  settled_landed}` — the summarizer's pacing as pure functions. Settled
  jobs launch oldest first up to `settled_concurrency` (2) with at most
  `settled_backlog` (16) waiting, dropping the oldest past it. A live
  stream is due when it has no request out, has carried `floor_bytes`
  (512) and has grown `every_bytes` (4096) or `every_lines` (40) since
  its last request began; growth during a request coalesces into at most
  one more request, launched by `landed` with the newest text. A stream's
  retained text is trimmed to its newest `window_bytes` (32 KiB) once it
  reaches twice that. A stream that `ended` with a request out is
  forgotten when that request lands. Across streams, at most
  `live_concurrency` (2) live requests are out, and a stream refused a
  slot is considered again on its next fragment; at most `max_streams`
  (8) streams are tracked, and a new one evicts the oldest with no request
  out, because the relay does not report every stream's end to its
  observers.
- `client/advisorslice.{Bounds, Slice, Moment, default_bounds, render,
  feed_message, advice_message, nudges_message, is_advice, delivered_body,
  advice_header,
  advice_footer, feed_header, feed_footer, nudges_header, nudges_fence}` —
  what the advisor strand is shown of the primary's branch, and the frames
  that carry text both ways. `Moment` is `RunEnded | RunOpen(steps)` and
  decides one leading line of the feed body: a mid-run slice says the run
  is still open and how many steps it has been, because an advisor weighs
  a `block` against work in progress differently from work its author
  considers finished. That line is body rather than a second header on
  purpose — the frame's two tokens are what `is_advice` and the terminal
  recognize a feed by, and the terminal keeps copies it cannot import. `render` turns the entries appended since a stored cursor into
  one bounded text: `Bounds` caps a single entry's payload and the whole
  window separately, oldest entries are dropped from the front with an
  `[N earlier entries omitted]` line, and a tool result too long for its cap
  is cut from the middle so both the command and its verdict survive.
  Assistant thinking never renders, redacted markers included. `Slice.newest`
  is the seq of the newest entry the scan saw whether or not it rendered, so
  an entry the rules skip still advances the cursor. Advice and nudges land
  in the primary's branch as ordinary user messages and come back in the next
  slice labelled `advisor (your earlier advice):` and
  `advisor (your earlier nudges):`, because unlabelled they would read to
  the advisor as operator instructions. A frame is recognized by its header
  *and* its footer, so an operator quoting a verdict back keeps their own
  attribution, and `advice_message` makes the body frame-safe — either
  advice token occurring inside it has its brackets replaced with
  parentheses — so model-written text cannot close the frame early and
  continue in the operator's voice. The module is pure — no store, no
  process, no clock — and borrows `notes.{clip, byte_size, fence_safe}`
  rather than keeping a second copy of the byte arithmetic and the fence
  defence.
- `client/advisorguard.{Verdict, Policy, Guard, Decision, default_policy, new,
  runs, pending, primary_run_ended, decide, take_pending, encode, decode}` —
  what one `advise` verdict becomes, as pure data. `decide` applies four
  rules in order: empty text is dropped, advice whose normalized digest is
  already in the ring is dropped, a `Block` inside the cooldown window is
  downgraded to a nudge carrying the reason, and a nudge that does not fit
  the queue's count or byte cap is dropped. `Quiet` records nothing at all,
  so a quiet advisor cannot age its own history away. One ring serves both
  channels, and a drained nudge stays in it: repeating advice the primary
  has read is the duplicate the ring exists to stop. Identity is the text
  lowercased with whitespace runs collapsed, SHA-256, truncated to 128
  bits. `Guard` is opaque because two of its four fields are invariants —
  `last_block_review` indexes the same clock `reviews` carries, and a value
  past it would make the elapsed arithmetic negative and shut the block
  channel for the session, which is why `decode` re-checks it. `decode` is
  lenient about an absent field (it takes the empty guard's value) and
  strict about a present one of the wrong type, which is also what carries
  a cell from the build whose clock counted the primary's runs: its `runs`
  and `lastBlockRun` are absent under the names read now, so the clock
  restarts while the ring and the queue survive. `default_policy` is a
  two-**review** cooldown, a ring of thirty-two, and eight nudges or four
  kilobytes pending; only the cooldown is configurable. The clock counts
  reviews rather than runs because one run now holds many: `review_opened`
  is called when a slice is actually handed over, never on one coalesced
  away or one whose send failed.
- `client/advisor.{strand, primary, cursor_key, guard_key, goal_key,
  reevaluate_every_ms, brief, Settings, Wiring,
  Message, ask, start, supervised, hooks, seam, abort_notice,
  ensure_strand, active_tools}` — the actor that joins the two pure
  halves above to the session, and **performs** the session's goal loop
  (protocol 044) whose transitions are `client/goalloop`'s. Its goal code
  is four steps and no decisions: gather what the two strands are doing,
  call `goalloop.next_action`, perform the `Action`, store the cell. The
  loop is level-triggered, so every goal-relevant message — a run end, a
  run start, a review end, an abort, a verdict, a spend trigger, an
  operator command, and `ReevaluateTick` every
  `reevaluate_every_ms` (two minutes, armed once through `weft/actor`'s
  `periodic`; it cannot be armed conditionally because `periodic` is a
  builder field a handler cannot re-time, and the interval is long because
  the tick is only the recovery path and an unconditional tick keeps this
  actor out of hibernation) — is an occasion to read the level rather than an edge to
  apply. The actions it performs are the goal feed (sendable with an
  empty slice, which is what `/goal resume` on an already-reviewed idle
  primary needs), the continuation wake through a door that spends no
  operator-turn budget, and the one-shot wrap-up, which is one-shot
  structurally because the goal is already `Limited` when the action
  arrives and a `Limited` goal rests. It also owns the goal's accounting,
  and there is exactly **one code path that adds**: `PrimarySpent` is a
  trigger carrying nothing, and `account_recompute` scans the usage
  ledger past `accounted_through_seq`, counting a row only when
  `set.contains` says the entry it names is on the primary's branch — the
  branch scan bounded by the accounting window rather than by a row cap,
  because a capped set is a prefix of the chain and would drop the
  primary's older rows as foreign. `ensure_strand` seeds the advisor through
  `api.create_idle_strand` and never through the Agency, so it carries no
  `lineage/` cell: the primary cannot address it, it can address nothing,
  and `strand.roster` does not list it. `hooks` wraps four slots —
  `run_end` casts `PrimaryRunEnded`/`AdvisorRunEnded`, then asks
  `TakeAtRunEnd` and returns whatever it drained as a born-placed
  follow-up when the inner slot placed none (so the primary reads its
  nudges before it stops rather than after the operator next types);
  `usage` casts `PrimaryStepped` for the primary's steps and nobody
  else's; `run_start` asks `TakePending(operation:, reply:)`, which both
  drains the queued nudges with a bounded call and hands back this
  operator turn's one unsolicited-delivery budget if `operation` is not
  the run this actor itself opened; and `context` prepends `brief` to the
  advisor's own requests transiently. `Message` also carries `Judge`,
  which now drains and delivers the queue itself — through the same door
  a block uses — when the verdict is `Queued` or `Downgraded` and the
  primary is idle with its turn unspent, so the decoupled `TakePending`/
  `TakeAtRunEnd` drains are joined by a third, synchronous one inside
  `decide`. The run-end drain also remembers the operation it checked. A
  nudge judged before that operation settles joins its durable follow-up
  queue, so it need not wait for another operator prompt. `seam` is the
  `advise` door, which refuses any caller whose
  durable strand name is not `advisor`. The actor owns `cursor_key` and
  `guard_key`, reads them lazily on its first message because the runtime
  it borrows may not be up at start. Its `Memory` carries two fields
  beyond the durable cells, both deliberately heap-only: `Turn`
  (`Unspent`/`Spent`) is this operator turn's one unsolicited delivery,
  and `woke: Option(OpId)` is the newest run this actor opened on the
  primary, read together at every run start so a run this actor itself
  woke cannot renew its own budget — the loop the duplicate ring cannot
  cut, since a paraphrase passes it. A restart forgetting both costs at
  most one extra wake. **Nothing the goal loop decides from is heap
  state**: the phase, the three bound counters and the accounting pair all
  live in the cell, because an earlier draft kept the phase in the heap and
  every way of losing it left an Active goal with nothing running.
  **The step trigger is what makes a long run legible.** A run is many
  steps and nothing bounds how many, so with the run end as the only
  occasion an agentic loop could work indefinitely unreviewed.
  `Settings.feed_every_steps` (20, or 0 for the run-end-only cadence) is
  the threshold, and it is a **floor rather than an interval**: a feed owed
  while the advisor is still reading is coalesced and owed, and the review
  end pays it, so a continuously working primary is reviewed once per
  review duration. That is what bounds staleness when the reviewer is the
  slower model, and it is also what the pairing costs. The trigger rides
  `usage` because that slot fires once per committed step, returns `Nil`,
  and lands *after* the commit — `admission` is per-step too and wrong
  twice: a decision on the critical path, and fired before the request.
- `client/advisor_pending.{Error, read}` — the one read of the advisor's
  undelivered nudge queue that does not go through the actor. `read`
  takes one exact-key `fact.custom` selection for `advisor.guard_key`
  through the bounded snapshot reader and decodes it with
  `advisorguard`'s own decoder, never with `take_pending`: the drain
  belongs to the primary's run-start and run-end hooks, and a read that
  took the queue would deliver the advice to nobody. A missing cell is an
  empty board — the positive claim that a session's advisor has nothing
  waiting — but a cell present and rejected by the decoder is `Malformed`
  rather than an empty board, because an unreadable cell is not evidence
  for that claim. Backs the `advisor_pending` command; see the wire
  section below.
- `client/goalcommand.{Seam, seam}` — the gateway's six goal commands
  over the advisor actor's registered address: one record of monitored
  bounded calls (`set`, `set_check`, `clear`, `pause`, `resume`) built from the
  advisor wiring, so the gateway holds an option of the seam rather
  than a dependency on the actor's internals. The two call layers
  flatten — an unavailable actor and the actor's own refusal are both
  the operator's answer — because there is no case where a dead plane
  should read as a committed command.
- `client/goal_pending.{Error, read}` — the goal's one read that does
  not go through the actor: an exact-key `fact.custom` selection for
  `advisor.goal_key` through the bounded snapshot reader, decoded with
  `goalstate`'s own decoder. A missing cell is a board whose `status` is
  `none` — no goal is a real state — and a cell the decoder rejects is
  `Malformed` and answers `unavailable`, never a positive empty. The
  `goal_get` command and every committed mutation's fresh-board reply
  project this read; the actor keeps the writes.
- `client/goalstate.{PauseCause, LimitCause, Status, Phase, Goal, new,
  status_of, tokens_used_of, reviewer_note_of, encode_status,
  encode_reason, decode_status, encode_phase, decode_phase, encode,
  decode}` — the session goal's durable shape as pure data, and the
  cell's only codec. The `goal/state` field names are frozen by protocol
  044 §1: `objective`, `status`, `reason`, `phase`, `token_budget`,
  `tokens_used`, `accounted_through_seq`, `cost_used`, `continuations`,
  `zero_progress`, `unanswered_feeds`, `created_ms`, `updated_ms`,
  `reviewer_note`, `check`, `last_check`.

  Two shapes here carry the design. `Status` is `Active | Paused(by:
  PauseCause) | Limited(by: LimitCause) | Complete`, and the cause is
  carried because the status word alone named four different pauses
  (`operator`, `aborted`, `zero_progress`, `reviewer_unresponsive`) and
  two different limits (`token_budget`, `continuation_cap`), which told
  the operator the harness was holding their goal and refused to say why.
  The four wire words do not move; `reason` rides beside them, and the
  decoder **checks the pairing** rather than defaulting it — a `paused`
  with no cause, or an `active` with one, is an error naming the field.
  `Phase` is `Idle | Checking(deadline_ms: Int) | ReadyToFeed |
  AwaitingVerdict(feed: OpId) | Continuing(woken: OpId, since_seq: Int)`,
  stored as `{state, operation, since_seq, deadline_ms}` with each rider null
  outside the state that names it, and it is what makes the loop recoverable:
  a restart reads it and knows a verdict is owed and by which advisor run,
  which primary run is the loop's own, and whether a check is in flight and
  until when. `Checking`'s deadline is durable because the check runs in a
  task linked to the actor, so an actor that dies takes it with it and a
  deadline already passed is the repair rather than an error. Neither
  `Checking` nor `ReadyToFeed` survives a primary that goes back to work:
  both describe the tree as it stood before that run, so the loop returns the
  phase to `Idle` and the check runs again for the stretch the feed is
  actually about.

  `CheckEnding` is `Exited(status: Int) | DidNotFinish(reason: String)` and
  `CheckResult` carries the command that actually ran beside it, so an
  operator who changed the check does not see the old run labelled with the
  new command. The pair is stored as `status`/`not_finished` with exactly one
  non-null, refused rather than resolved when both or neither is present.

  The decoder is strict where the guard's is lenient, deliberately: this
  cell is written whole by one owner, so an absent required field
  (`objective`, `status`, `phase`, `token_budget`, `created_ms`,
  `updated_ms`) is a writer/decoder disagreement rather than an older
  writer. The five counters default to zero when absent and are refused
  when negative — each counts something that only grows — `token_budget`
  is required and positive (v1 has no unbounded goals), and an
  `updated_ms` before `created_ms` is refused. **A cell written by the
  feature's own earlier implementation does not decode**, and that is a
  deliberate clean break: `phase` is required and the status pairing is
  checked, there are no deployed goal cells, and tolerating the old shape
  would mean accepting a goal with no recorded phase — the state the
  rework exists to remove. No transitions live here; those are
  `client/goalloop`'s, and the `goal_set` handler owns the objective's
  4,000-character bound, which is why `new` is total and unvalidated.
- `client/goalcheck.{output_tail_chars, output_bytes, settle_grace_ms,
  slot_wait_ms, slot_retry_ms, slot_never_came_free, step_id, Wiring, Runner,
  wiring, unavailable}` — the operator's goal check
  as one jailed process. It clears through `tools/tool.broker_runner`, the
  closure the `bash` tool itself clears through, under the session's own base
  policy: operator-authored is not exempt from Rule Zero, which is about
  where code runs rather than who wrote it, and a check is deliberately not
  narrowed to a read-only workspace because the commands an operator pins
  write build output. `Wiring` is one blocking closure, the wall it runs
  under and the backstop the caller kills its task at, so an advisor test
  stubs a check that passes, fails, hangs or dies without a broker, a helper
  pool or a jail; `Runner` is the fields the production path needs, which are
  `client/jobs.Wiring`'s own. The backstop is the wall plus the clearance a
  congested helper pool may cost plus `slot_wait_ms` plus `settle_grace_ms`,
  never the wall
  itself: both clocks start in the caller and the task's starts first, so a
  task killed at the wall could never deliver the settlement the sandbox
  reached there. The step id is its own name so the pooled execution budget
  is not shared with the hooks' — and because that pair's ledger admits one
  call at a time, an abandoned check is *cancelled* rather than left running:
  `client/advisor` keeps the witnessed handle and cancels it whenever the
  goal leaves `Checking`, which is what returns the slot through the broker
  relay's caller-watch.
  **The cancel does not return the slot synchronously**, and that is the one
  refusal this module waits out rather than reports: the relay cancels the
  execution and drains it to the helper's terminal event before releasing the
  budget, while the actor starts the replacement at once, so the replacement is
  refused with `OutstandingCapReached` for a reason that says nothing about the
  command. Reporting it showed the reviewer "no exit status" for a command that
  exits immediately, and not only once — the shape recurs every time the primary
  goes back to work with a check in flight, so a whole run's feeds can carry it.
  The wait is `slot_wait_ms` at `slot_retry_ms`, spent in the check's own weft
  task so the actor still never blocks; a slot that outlasts it is recorded as
  `slot_never_came_free`, so a check that can never start still lands a result
  and still feeds. Every other refusal is a decision more time cannot change
  and is reported at once.
  A settlement the wall stopped reports **no** exit status, because a number
  invented for it would read to the reviewer as the command's verdict on the
  work.
- `client/goalloop.{continuation_cap, zero_progress_limit,
  unanswered_feed_limit, check_timeout_ms, Progress, Answer, Event, Observed,
  Action, next_action, defers_the_refeed, feed_opened, primary_woken,
  progress_of, check_did_not_finish, wrap_up_text, stopped_because}` — the
  goal loop's transitions, pure. `next_action(goal,
  observed) -> #(Goal, Action)` takes the goal as stored plus a record of
  fetched facts (each strand's open operation, whether the stretch since
  the feed cursor did work, the occasion, the clock, the wall a check runs
  under) and answers `Rest`, `RunCheck(command)`, `FeedReviewer`,
  `WakePrimary(text)` or `WrapUp(text)`. It is a module
  rather than a set of actor arms because the state space is the product
  of four statuses, five phases, three counters and two strands'
  liveness, and the failure that mattered was a combination nobody had
  enumerated: an Active goal, an idle primary, an idle reviewer and
  nothing to do. `goalloop_test` property-walks that space, and the
  headline invariant is that the combination never answers `Rest`.

  The three bounds live here with their constants. `continuation_cap` (8)
  counts continuations **since the last primary run start the loop did not
  open** — the reset is the bound, since without it the cap was a lifetime
  cap and a resume after a trip tripped again at once. `zero_progress_limit`
  (2) counts woken runs that committed no work, and `progress_of` is the
  predicate: a tool result, or a user entry that is **not** one of the
  harness's own frames, which it recognizes through `advisorslice`'s
  two-token pairs. Counting any user message as progress is what made the
  bound unfireable, because the continuation frame is a user message
  committed after the cursor advances. `unanswered_feed_limit` (3) bounds
  the re-feed of a goal feed whose reviewer run ended without a verdict,
  so a provider that will never answer the goal words pauses the goal
  instead of being paid to refuse forever — and the re-offer is the periodic
  tick's rather than that run end's (`defers_the_refeed` names the one
  occasion the loop deliberately answers with `Rest`), because offering again
  at the run end spent all three tries inside one rate-limit window.
  `check_timeout_ms` (five minutes) is the fourth bound and the only one a
  process rather than a count: it is both the jailed command's own wall and
  the durable `Checking` deadline, so a restarted actor cannot wait on a
  process the sandbox has already killed. The task that runs the command is
  killed later than that, by `goalcheck.Wiring`'s backstop, so the wall's own
  settlement has room to arrive. `wrap_up_text` and
  `stopped_because` are the per-cause wordings, rendered once so the
  primary's wrap-up, the operator's panel and the reviewer's refusals
  cannot word one status three ways.

- `client/memory.{memory_file, notes_file, store_beside, notes_beside,
  directory_of, lease_ttl_ms, note_count_key, MemoryFault, Opened, open,
  close, probe, cell, StoredNote, note_of, note_data, read_note_entries,
  remember_seam, write_notes_index, rebuild_notes_index, render_notes_index,
  max_index_bytes, max_notes_sidecar_bytes, read_notes_index, notes_reader,
  notes_hooks, notes_wrapped, notes_fence}` — the memory plane: the
  `loom-memory.db` session beside the session files (the fold
  `client/history` established, deliberately *not* the workspace), the
  `loom-memory.notes` index the server injects from, and the host side of
  the `remember` door. Opened with the ordinary writer lease and
  `session.ensure_id` called by hand, because nothing here goes through
  `runtime/api` — which is also why its one bookkeeping cell
  (`remember/count`, the lifetime note ceiling) needs no reserved prefix.
  The lease is the short `lease_ttl_ms`: a `remember` write covers one commit.
  `render_notes_index` writes the body only — scrubbed, byte-capped, with
  dropped notes counted — and `notes_wrapped` builds the fence and the
  attribution at injection time, so the file cannot forge its own
  provenance. The sidecar read is bounded on the hot path of every accepted
  run: `max_notes_sidecar_bytes` (four times the render cap) is asked of the
  *file* by one `stat` before a byte is read, so a file that could not have
  come from `render_notes_index` costs nothing and is refused whole rather
  than clipped to a plausible prefix. `notes_reader` is the reader a server
  installs, the one that carries a logger, so a refusal says
  `memory.notes_oversize` instead of looking like a repository with no
  notes; `read_notes_index` stays the silent door. **`read_note_entries`
  reads the notes without the lease**, through `sqlite.scan_entries_at`, for
  the memory overview. `rebuild_notes_index` instead takes the writer lease
  before reading and holds it through sidecar publication, refusing a held
  lease without waiting. It rewrites the sidecar only when its text differs,
  and retires the storage actor on success or failure. A store written while a distillation pipeline existed can hold
  distillate rows and `distill/*` cells; nothing reads them and nothing
  deletes them.
- `client/attention.{Report, silent, reporter, settled, summary, summarize}` — the writer side of the catalogue summary (protocol-change/122). A `Report` is `fn(api.Runtime) -> Nil`, told after a record commits: `escalate.raise` after a claim that leaves a record pending (`Config.report`), the gateway after an operator approve or deny (`Options.attention_report`, `gateway.with_attention_report`), the gateway after `remote_decision.admit` and `admit_relayed` return, and `ask`/`notice` after an insertion (`Wiring.report`). `serve.Settings.attention_report`, set by `daemon/main`, sends the summary to the registry as `manager.record_attention`, a cast that calls `catalogue.record_attention`; `serve` also reports once after the runtime opens, which rewrites the row from the records. `attention.settled(report, runtime)` is the call the settle path of protocol-change/120 makes after an answer or a close. `server.home_saved_attention` reads the rows for the sessions a credential holds as `web_view/saved_attention.Saved`.
- `client/daemon/manager.{insight_heads, insight_view, insight_marks, insight_press, insight_mark, insight_erase, write_insight_copy, InsightsError, InsightMark}` — the registry's calls over `storage/insights` (protocol-change/135, A3), `insight_heads`, `insight_view`, `insight_marks`, `insight_press` and `insight_mark` are reached by `insight_door` and the rest from nothing on the socket yet. The registry runs the storage call in its own turn and returns the raw typed rows: it decodes nothing, checks no authority and makes no model call, so the caller must already have filtered sessions and readers to what the principal holds. `insight_heads` and `insight_press` take up to 24 sessions or presses and answer a longer batch with `InsightsRead(TooManySessions)` or `InsightsPress(TooManyPresses)`. `insight_mark` and `insight_erase` return the storage outcome (`MarkResult`, `EraseOutcome`) as `Ok`; `InsightsUnavailable` means the registry did not answer in 5,000 ms. `write_insight_copy` is a cast like `record_attention`: the registry logs its outcome through the ad hoc `log.erlang` logger and returns nothing. `copy_note` maps each `CopyOutcome` to a line: none for `Written` and `CopyTooLarge`, `daemon.insight_copy_dropped` at info for `Stale`, `NoSuchSession` and `MovedAway`, and `daemon.insight_copy_failed` at warning for `Invalid` and `StorageError`. A line carries only the session id, the generation and lineage, and closed labels (the outcome, the refused `Field`, the replacement), never card, view or model text, the refused value, or an error reason. A rewind writes the copy at a higher lineage and keeps the stored marks, so a mark made against the old view is refused `MarkStaleView`. Marks and presses name a reader principal that must exist in the catalogue. `daemon_manager_insights_test` checks it, with a `statem` model at seed 1135.
- `client/daemon/insight_door.{Door, Route, start, off, route, heads, cards, set_mark, caught_up, switched, with_switch, disabled}`, `client/daemon/insight_rows.{row_of, card_ids, valid_mark, place_of, token, status_of}` and `client/daemon/insight_allowance.{Book, admit}` — the control socket's door for the Insights reads and marks (protocol-change/135, sections 7 and 8), `Config.insights`. `server.control` calls `protocol.decode` first; on a refusal it asks `route(door, frame)`, which uses `protocol.command_name` (the name of a frame whose envelope and body read) and the flag to decide whether the frame is the door's. With the flag on `sessions.insight_heads` (`ReadHeads`), `insight_cards` (`ReadCards`), `insights.mark` (`SetMark`) `insights.caught_up` (`CatchUp`) and `insights.source` (`ReadSource`), `insights.switch` (`ChangeSwitch`, also with the flag off when it turns off) and `insights.delete` (`EraseInsights`, with the flag on or off) are; with it off `sessions.insight_heads`, `insight_cards`, `source`, `mark`, `caught_up` and `budget` are (`Disabled`, answered `unavailable` after the epoch check, and `Malformed` when the body does not decode). Every other frame keeps the unknown-command refusal `decode` gave it, byte for byte, which is why the door hangs off the refusal and not off `decode`. `heads` spends the credential's allowance (`access.fingerprint` of the socket's digest, never anything in the request) before any registry call, drops every session `manager.session_authority` refuses, reads `manager.insight_heads` with the authenticated principal's id as the reader, and builds each `reply.Head` from the raw row: a mark counts only at the row's generation and lineage, `card.count_new` over `copy.bases` gives `new_cards`, and a `cards` column that does not decode leaves the session without a head, while an empty one (the catalogue's off, failed and too-large stubs) is no cards, so the status reaches the app and the counts are zero or null. The door holds its clock (`start_clocked` takes one for a test), and `main.listen_moving` starts the counting process only with the flag on. `insight_allowance` is pure: `admit(book, reader, now_ms)` keeps at most 12 times for each reader inside 4,000 ms, a refused request takes no place, and a book holds at most 1,024 readers (ended windows go first, then the reader whose newest request is oldest, never one already held). The one process that holds the book is started by `main.listen_moving` and linked to the listener; `insight_door.off()` serves nothing and is what every test fixture but `daemon_server_test.fixture_insighting` uses. `cards` spends a read, drops unheld sessions and builds one row at a time (`insight_rows.row_of` decodes the stored view, `read.input_of` and `card.build` make the cards for the principal, `reply.build_row` fits them; no copy is `not_read`, no view is the copy's status with no card, an unreadable view is `failed` with no `mark_to`; `reset_of` reads the same stored mark and gives `mark_reset: "rewind"` when it is of the copy's generation and another lineage). `set_mark` and `caught_up` are commands and spend no read (135, test 33); the server admits them as mutations (`root.ControlMutation`). A set proves the card is in the view the token names before `manager.insight_mark`; a press the catalogue could not complete is skipped as `unavailable` (the addendum of 2026-12-11 to protocol-change/135). `daemon_insight_door_test`, `daemon_insight_cards_test` and `insight_allowance_test` check it.
- `client/session_insight.{Wiring, Message, start, supervised, pressed}` and `client/session_insight/{cycle, store, control, survey, projection, switch, slots, secrets, host, book}` — the insights machine (protocol-change/135). One `weft/state_machine` per resident session, started by `serve.with_insights` only when the daemon filled `Settings.insights.host` (`[insights] development = "on"`, set in `daemon/main.with_insight_host`) and the session runs side work. It wakes on the open, an owner's press (`switch.apply` casts `pressed`) and a writer commit hint (at most `quiet_ms` later), and runs `cycle.run` as a one-task weft run: read `insight/control` (none: stop), read cells, build `mask.sending` over `secrets.values`, walk the primary branch (`survey`, asking `host.senders`), follow the leaf and raise `lineage`, check route, recipient and custody, ask `book.decide`, take one of the daemon's two `slots`, read the control cell again, send through `insight_send.prepare`/`send` on the settings gateway, write the usage row (`insight_extract`, `insight_brief`), commit with `store` (every cell expects what was read), and send the catalogue copy (`projection`) through `host.write_copy`. No spending budget exists (135, addendum of 2026-12-03): the control cell writes zero limits and `insight/spend` stays at zero. `insights.switch`, `insights.delete` and `insights.source` reach the session through `insight_door.Reach` (built by `daemon/main.seam_running`) and `Resident.insights`, a `session_insight/seam.Seam`, one function over an `Ask` (`Press`, `Erase`, `Source`) that holds the session's runtime once (three closures held it three times and broke `owned_assembly_test`'s bound on the projection); `seam.press`, `erase` and `source` ask it. `session_insight/erase.apply` (`Contended` when it lost every race, answered `conflict`; `Cleared` when no control cell read) removes every fact, claim, state and brief cell (keys and sequences only, so a damaged cell can go) and rewrites the control cell off with the next generation, keeping the lineage and the spend cell, then `insight_door.erased` writes the catalogue stub (`manager.insight_erase`) that drops the copy and every reader's marks; a session with no control cell stores nothing and replies generation 0. `session_insight/sources.read` finds a fact, claim, answer or line id in the stored cells, renders its cited records under the current `mask.sending`, and refuses an unknown id as `NotFound`; `projection.off` sends the last copy only at the cell's own generation, so a delete cannot bring old cards back. Off works with the flag off. Tests: `session_insight_erase_test`, `daemon_insight_source_delete_test`. `manager.insight_known` answers who may be called a person (nobody in a relayed session) and refuses more than `host.senders_most` (256) names. A switched-off session is not read: its wake sends the last copy marked off. `session_insight/arrival.disarm` runs in `manager.place_received` before an imported file is renamed into place and turns off any switch it carries (consent never arrives in a store); it reads through `sqlite.register_in_file` first, so a file with no switch on is unchanged. Tests: `session_insight_{secrets,store,switch,cycle,assembly,arrival}_test`, `session_insight_test`, `daemon_insight_switch_test`, all against fake transports with made-up secrets.
- `client/attention.{Wiring, seam, ask, notice, asks, finds}` — the host side
  of the `ask` and `notice` tools and of `attention.*` in code mode
  (protocol-change/119). It writes `core/attention` records as reserved
  `attention/ask/<id>` and `attention/find/<id>` cells in the session store,
  with the header taken from the driver's own `Caller`, the session clock
  and the strand's lineage. An insertion reads the prefix's guard cell, counts
  the open records, refuses past 32 asks or 128 finds, and commits the record,
  the guard's replacement (guarded by the seq read first, so two racers cannot
  both take the last slot) and the removal of any retired settled record in one
  `api.edit_reserved_facts`; `RaceLost` re-reads. A named `to` must be a strand
  of the session. `Wiring.runtime` borrows the runtime through the Agency's
  holder. `contributions.attention_tools` registers both tools after
  `propose`; `project_jail.worker_tools.refused_names` refuses `ask` to a
  project worker, which keeps `notice`.
- `client/infer.{door, answer}` is the model behind `cap/infer` (protocol-change/162): one
  request with no tools to `auxiliary.target`, which is the `summarize` role or else
  `main`. `codemode/infer` writes the prompt and holds the answer to the program's shape.
  The usage row, phase `infer`, is written **before** the answer is used, and a failure is
  told by `auxiliary.error_label` and never in the provider's words. A trial has no door.
  A strand needs `agent_spawn` to use it (`codemode/tool_gate`), so a routine has it only
  with its owner's word on agents. Tests: `infer_test` here and in `codemode` and `cap`,
  `owner_codemode_test`, and the routine test of `project_daemon_test`.
- `client/attention_hold.{open_asks, holds, hooks}` — the daemon's half of an
  open ask holding its strand (protocol-change/119, the 2026-11-23 addendum).
  `hooks` wraps the `context` slot so every request of a strand with an open
  ask routed to the owner ends with `core/attention_hold.reminder`, built from
  the records at request time and stored nowhere. `holds` is the advisor's
  question: `wake_primary` does not wake a primary that holds, and the run-end
  hook places no nudge as a follow-up on the run that made the ask. The job
  heartbeat (`notice.beat`) skips a strand that holds. Held automatic inputs
  are the runtime's (`api.Held`); a schedule counts a held tick as fired.
- `client/proposals.{rules_file, key_prefix, lease_owner, max_rules_bytes,
  max_listed, Kind, State, Decision, Source, Proposal, Listing, Wiring, Admin,
  seam, admin, channel, submit, listing, decide, rules, read_rules,
  write_rules, edited, guidance, encode, decode, board}` — the queue of
  standing rules a model proposes and the owner decides
  (protocol-change/086). `seam` is the `propose` tool's door and `admin` is
  the gateway's, over one `Wiring`. The queue is the domain's: its cells are
  `fact.custom` `proposal/<id>` in `loom-memory.db` (`Wiring.store_path`), so
  every session of the domain lists and decides the same rows, and
  `Proposal.source` names the session that made one. `submit` and `decide`
  hold the memory store's writer lease (`memory.open`, owner `lease_owner`)
  across their whole read-check-write, and an approval holds it from reading
  the rules file to marking the proposal; a held lease is `propose.Busy` /
  `DecideRefusal.Busy`, answered in band and not retried. `listing` takes no
  lease (`sqlite.list_registers_at`). `submit` refuses a full queue (64
  pending) and an edit that could not apply; `decide` rechecks the file's
  digest and `old`'s unique match at decision time and marks the proposal
  `Stale` instead of writing when either fails; the settling commit also
  deletes decided rows past `max_listed`. `channel` is the bus key
  `ProposalsChanged` is published under, derived from the store path;
  `Admin.channel` carries it and the gateway subscribes every hub to it, so
  open pages in every session of the domain re-read. `guidance` is the
  prompt's bounded, total reader of `loom-rules.md`.
- `client/auxiliary.{Answer, Failure, Summarizer, default_timeout_ms,
  record_request, target, gateway_summarizer, capped_gateway_summarizer,
  unusable}` — the harness's own single-prompt model requests, which the
  block summaries and the glance loop make. `unusable` words the log reason
  for an answer that did not parse, naming the output cap when the answer
  stopped there (a summarize model may reason with thinking off and spend
  the whole cap). `Summarizer` is the whole provider surface (one
  prompt in, a typed `Answer` or `Failure` out), so a test scripts every
  answer. `target` picks the `Summarize` route when the catalogue has one and
  the resolved main identity when it does not. Both outcomes carry the full
  request accounting, so `record_request` commits one aggregate row with a
  phase detail even for a failed request, and writes none when no remote
  attempt happened. It holds the code that was `client/distill`'s provider
  half; the pipeline around it is gone.
- `client/glance.{Wiring, Report, Message, request_timeout_ms,
  max_answer_tokens, request_deadline_ms, branch_window, target,
  summarizer, hooks, context_of, is_watched, start, supervised}` — the
  glance loop, one **`weft/state_machine`** per session that writes a
  `core/glance` cell under `client/glance/{strand}` for every running
  strand but `advisor`; `main` is included only on a `Cheap` route
  (`glance.route`: `summarize` or `subagent` routed, never `main` alone,
  carried in `Wiring.route`; `is_watched(strand, route)`), so the web
  view's attention inbox can show current work without a request to the
  main model (`protocol-change/121`), and the terminal skips it. `hooks(built, name)` wraps the `usage`
  slot with a cast of `Stepped(operation, context)` and captures only the
  name and the inner slot, because the hooks are copied into every strand
  driver. The machine resolves the strand through `notes.strand_of`, asks
  `client/glancepace.step` what to launch, and arms one named timeout
  (`glance-wake`) for the plan's `wake` or cancels it on `None`, so an
  idle session holds no timer. It has one state, `Watching`, the
  `schedulescan` arrangement. Each launch is a one-task `weft` run under
  `request_deadline_ms`, relayed into a sink subject created for it. The
  sink is selected (`sm.with_selector`, rebuilt on every plan) exactly
  while its flight is booked, and a flight clears only on the run's last
  word (`AllDelivered` or `RunLost`), never on the outcome alone, so a
  strand is not launched again while its worker is alive and a relay's
  trailing message never arrives unselected. The task does all the I/O.
  It returns `Gone` when the operation is no longer the strand's live one.
  Otherwise it reads `op.meta`, the prompt entries and at most
  `branch_window` branch entries back to the source leaf straight off the
  store, reuses the stored title when the cell names this operation, asks
  the summarizer, and writes with `api.put_reserved_fact` through the
  borrowed runtime. `target` is `summarize`, then `subagent`, then `main`,
  as `ForRole(role, Some(ThinkingOff))`; `summarizer` caps the answer at
  `max_answer_tokens` through `auxiliary.capped_gateway_summarizer`.
  `context_of` is `input + cache_read + cache_write + output` and `None`
  for an adjustment row. The glance's `tokens` is that figure from the
  newest row, never a sum. A failure is logged as `glance.unusable`, at
  warning level on the first failure of a streak and at debug level
  after. Nothing is written on failure, and the cell is never deleted.
  `client/serve` starts it in the restartable service tier only when
  `summarizer` resolves (otherwise it logs `glance.unavailable`). There
  is no config switch.
- `client/glancepace.{Pace, default_pace, Activity, Phase, Track, Book,
  Ending, Event, Launch, Plan, new, track, step}` — the glance loop's
  schedule as one pure function, `step(book, event, now, pace) -> Plan`.
  A strand's first `Stepped` in an operation is due at once. After
  `Summarized`, the next request is due `every_ms` after the previous
  request *started*. Only a `Fresh` strand, one that stepped since its
  last request began, is ever launched. `Asking` strands are never
  relaunched, and the launch pass fills at most `concurrency` slots, most
  overdue first with ties broken by strand name. `Unusable` sets the
  strand `Fresh` again and backs it off from `retry_ms`, doubling to
  `retry_cap_ms`. `Ended` forgets it, and a `Resting` strand quiet for
  `retire_after_ms` is forgotten lazily on the next step. A successor
  operation inherits its predecessor's `Asking` phase, so the strand's
  one slot stays held until the old answer settles. `Plan.wake` is the
  soonest due instant of a resting, fresh strand. A due strand that found
  no slot needs no wake, because a slot frees only on a settlement, which
  is an event.
- `client/glanceslice.{max_prompt_bytes, max_calls, max_call_bytes,
  max_said_bytes, Title, Material, Reply, gather, request, parse}` — what
  the glance summarizer is shown and how its answer is read, pure.
  `gather` takes the prompt entries in acceptance order and the branch
  newest first. It keeps the accepted user text (1500 B), the newest
  eight tool calls oldest first (200 B each, `name <json args>`) and the
  newest visible assistant text (500 B, never thinking), each through
  `core/glance.clip`. `request` fences the material as data and asks for
  `TITLE:` and `NOW:` when `Untitled`, `NOW:` alone when `Titled`.
  `parse` is total: labels match case-insensitively through markdown
  bullets, bold and quoting, and the first non-empty line per label
  wins. Against `Titled` an answer without a `NOW:` label may stand on
  its first unlabelled line, provided that line starts with a word ending
  in "ing", since models asked for one line often drop the label. A
  missing or empty line is `Error(Nil)`, and values are clipped to
  `glance.max_title_bytes` and `max_summary_bytes`.
- `client/memory_config.{Injection, Options, default_options, parse}` — the
  total decoder for the `[memory]` table, whose key must also be in
  `client/catalog`'s allowed top-level list (the obligation `[[rule]]` and
  `[schedules]` carry). The one live key is `inject` (`off | notes`).
  `distill` and `distill_wall_ms` (any value) are still read and do
  nothing, and `inject = "digest"` reads as `notes`, because refusing a key
  of a removed optional job only breaks an upgrade; each is listed in
  `Options.retired` and `boot` logs `memory.config_retired_key` for it. An
  unknown key is still a parse error.
- `client/scratch.{Bounds, Message, Scratch, start, supervised, stop, seam,
  none, stat, default_bounds}` — the ephemeral scratch store `cap/kv`
  reads and writes: a session-scoped actor, addressed by process name the
  way the Agency is, holding string keys to bytes. Three bounds, each on
  a different way to grow: 256 KiB per entry (refused in band), 8 MiB
  total and 1024 entries (both **evicted**, least-recently-written, which
  is what `cap/kv`'s "may be evicted or reset between calls" contract
  asks for). `Bounds` is a plain record, so `start` passes every one
  through `coherent` first — each field floored at 1, the per-entry
  bound never looser than the total — because a `max_entries` of 0 makes
  the store evict everything it is handed, which a program reads as
  unrelenting eviction and loops on rather than failing. Clamped rather
  than refused: this is a cache whose contract already says values may
  vanish. Gone on restart, deliberately — a store a program can write
  across sessions is a channel from one execution's model output into a
  later execution's input. `none()` is the seam a host with no store
  hands out, and it *refuses* rather than silently succeeding: a `set`
  answering `Ok` into nothing reads to a program as an eviction and it
  loops.
- `client/rules.{Rule, parse, fires_on, scannable_text, injection,
  fired_key, cursor_key, fired_value, cursor_value, cursor_seq,
  max_rules, max_triggers, max_name_length, max_trigger_length,
  max_body_length}` — the triggered project rule store (issue #27,
  design §8). A rule is `{name, triggers, body}` read from `[[rule]]`
  tables in the same `loom.toml` the catalogue comes from, parsed by the
  same strict, total discipline: unknown keys refused, empty and
  oversized fields refused, duplicate names refused, all in words an
  operator can act on. Rules are **operator configuration and never
  model-writable** — a rule is text the harness injects into a model's
  own context, so a store a model could write would be durable prompt
  injection with a delivery mechanism attached. Triggers are literal,
  case-sensitive substrings, any-of per rule, matched over an assistant
  entry's visible text through `events/search.entry_text` — no regex,
  because an operator-supplied pattern reached from model output is an
  unbounded computation driven by the thing being matched. `injection`
  is the fenced, attributed text a fire actually commits.
- `client/rulescan.{Options, default_options, with_logger, start,
  supervised, default_scan_limit, default_checkpoint_every}` — the
  session-scoped scanner actor. Its mailbox *is* `runtime/writer.Event`,
  so it is a routed writer subscriber beside the commit
  forwarder; on each hint it re-reads the store above a durable cursor
  and never trusts the hint for anything. A fire is one
  `api.steer_marking` — the injection and the rule's write-once
  fired-mark in one transaction — so injected-never-twice is a property
  of the commit rather than of the actor's memory (at-most-once in
  full: the abort corner is `docs/spec-gaps.md`'s item 8). A rule that trips on an
  **idle** strand is *held*, not dropped and not started: the cursor
  stays frozen so the next run finds it again. A held strand the
  `runtime/lineage` ledger says was reaped is judged provably dead
  (issue #113) and **abandoned** rather than retried forever: the
  in-memory `Progress` gets a third state beside held-and-not, the
  pending rules stay unfired (nothing lies about what happened), and the
  transition is logged once, `rule.hold_abandoned`. A terminal
  `strand.last_result` alone is deliberately *not* this signal — see the
  next invariant — so the ledger read happens once per strand per
  incarnation, on the pass a hold begins, and costs nothing before or
  after.
- `client/schedule.{Schedule, Owner, Timing, Expiry, Wake, Lateness,
  Origin, Policy,
  parse, parse_policy,
  default_policy, policy_opens_the_door, wake_under, build,
  encode, decode, config_key, config_key_prefix, strand_prefixes,
  parse_instant, render_instant, parse_utc_offset, render_utc_offset,
  max_utc_offset_s, min_utc_offset_s, fired_key,
  fired_key_prefix, fired_value, seen_key, seen_value, decode_seen,
  injection, origin_of, interval_occurrence,
  interval_late, recurring_expired, cron_occurrence, cron_late,
  cron_next_delay_ms, relative_instant, max_schedules, max_model_schedules,
  min_interval_s,
  max_name_length, max_body_length, max_target_length,
  default_max_fires, max_max_fires, default_expires_after_s,
  max_expires_after_s, min_in_seconds, max_in_seconds}` — scheduled heartbeats (`docs/design-notes/
  scheduled-heartbeats.md`), the time-triggered sibling of `client/rules`:
  a `[[schedule]]` fires on a clock instead of on a literal match, parsed
  from the same `loom.toml` by the same strict, total discipline. A
  schedule reaches the scanner from one of **two** stores and is the same
  value either way: the operator's `[[schedule]]` tables, and the model's
  own `schedule/config/…` reserved cells created through
  `tools/schedule` (`encode`/`decode`/`config_key`). `Policy` is the
  operator's say over that second door — `off`/`steer`/`wake` from a
  `[schedules]` table — and `default_policy` is **`ModelSchedulesSteer`**: the
  tools are registered and a model may create schedules, but none of
  them can wake an idle strand until the operator writes
  `[schedules] model_created = "wake"`. `off` disables model creation;
  `steer` injects only into an open run; `wake` also permits fresh runs on
  idle strands when the schedule requests waking. Schedules onto subagents
  always steer. Every recurring schedule carries `expires_after_s`,
  defaulting to and capped at 604800 seconds (seven days), measured from
  the scanner's first durable observation. One-shots fire at most once and
  may fire after their due time. Expiry bounds one schedule, not provider
  spending: a model can
  create another, so unattended check-ins require an operator opt-in. The
  design note's addendum has the whole history — the feature shipped
  operator-only, reopened with an open default on the strength of the
  per-schedule expiry, and settled on `steer` once #161 showed that
  expiry bounds a schedule and not a session (a fresh name is a fresh
  clock), which under the priority order makes unsupervised liveness an
  opt-in. `build` is the constructor the model-facing door and `decode`
  share: it enforces exactly what `parse` enforces, through the same
  predicates and constants, so the two creation paths word refusals
  differently and can never disagree about what is allowed. A schedule is
  exactly one of three: `Interval(seconds, expiry)`, aligned to a fixed
  grid (`slot = floor(now_s / seconds)`); `Cron(expression, offset_s,
  expiry)`, a five-field calendar expression parsed by `client/cron` and
  read against a UTC clock shifted by `offset_s`; or
  `OneShot(at)`, a single RFC3339 UTC instant. Never two, never none, and
  still **no timezones anywhere** — the design note cut cron as a swamp,
  and what changed is that the swamp is the *timezone* half rather than
  the syntax half.
  **`offset_s` is a fixed offset and emphatically not a zone**, which is
  the whole of what the addition costs and what every description a model
  or an operator reads has to say. A zone is a function from an instant
  to an offset — Berlin is +01:00 in January and +02:00 in July — and
  answering which needs the IANA database this tree will not carry, so a
  schedule written `+02:00` in summer fires an hour off its author's own
  clock all winter. What it buys is the thing an operator actually asks
  for: "09:00 my time", which a UTC-read expression cannot say at all.
  Written `utc_offset = "+02:00"` in TOML (`[+-]HH:MM`, allowed **only**
  beside `cron` and refused in words beside `every`/`at`), carried as
  `utc_offset_s: Int` in the config cell (absent → 0, so every cell
  written before the offset existed decodes unchanged), and parsed by the
  one `parse_utc_offset` all three doors share. The bound is
  `min_utc_offset_s`..`max_utc_offset_s`, ±14 hours, held by
  `parse_utc_offset` *and* by `build`, because `decode` reaches the
  constructor with a number that never passed through the parser.
  **The shift is a reading of the clock, never a change to an
  occurrence's identity**: an occurrence at UTC epoch `t` matches when
  `cron.matches(expression, at_s: t + offset_s)`, and the three search
  functions shift in and shift straight back out — so every occurrence id
  they return is a **UTC** epoch second and `fired_key`, `seen_key` and
  `config_key` are byte-identical to what they were. Storing ids in
  shifted time instead would have made an edited offset unread the whole
  fire history and re-fire everything. `cron` buys the one thing an interval cannot say at all:
  a **phase**. The interval grid is aligned to the epoch, so `every =
  "86400s"` is always 00:00 UTC and `0 9 * * 1-5` is the only way to ask
  for 09:00 on weekdays. It needs no `min_interval_s` check, and that is
  a property of the grammar rather than an omission — cron's finest grain
  is a minute, so `* * * * *` is already exactly at the floor.
  **`Interval` and `Cron` answer "what is due" differently, on purpose.**
  An interval fires the slot `now_s` falls in whether or not that slot
  began before the schedule existed, because a heartbeat grid has no
  wall-clock meaning and "the current slot" is the only honest reading of
  *now*. A cron occurrence *is* an instant somebody named, so
  `cron_occurrence` answers with the last match at or before `now_s`
  (`cron.previous_occurrence(before_s: now_s + 1)`) **and only if that
  match is at or after `since_s`** — the observation instant from the
  seen cell. A `0 9 * * *` schedule created at 15:00 therefore does not
  fire this morning's 09:00; it waits for tomorrow's. `cron_late` follows
  the same instant: the preceding occurrence has to have been *owed*
  (`>= since_s`) and unmarked for a fire to be `Late`, which is what
  makes a first fire on time. `cron_next_delay_ms` is the re-arm, floored
  at a second like the interval one, and `None` — no match within
  `cron.search_horizon_days` — is a schedule that will not fire again.
  All three take `offset_s`, search in shifted time and answer in UTC;
  `cron_next_delay_ms` in particular shifts the match back *before* it
  meets `now_ms`, since shifting only one of the two would arm a delay
  wrong by the whole offset.
  Both recurring shapes carry a
  mandatory `Expiry`: `max_fires` and `expires_after_s` are both always
  active, defaulted when unset, and whichever is reached first ends the
  schedule — the guardrail that caps one schedule's durable fire-mark
  footprint at exactly 1,000 rows and makes `WakesIdle` (below) safe to
  offer at all. The two bounds read two different durable facts.
  `max_fires` counts the fired-marks; `expires_after_s` is measured from
  `since_s`, **the instant the scanner first observed the schedule**,
  which it records once in the cell `seen_key` names (`seen_value`,
  `decode_seen`) — a third corner of `schedule/`, disjoint from the
  `fired/` marks and the `config/` cells by its second segment, and
  unreachable by `put_fact` like both. Measuring age from the earliest
  fired-mark, which is how this shipped, gave a schedule that never
  landed a fire no clock at all: a steer-only heartbeat on a strand
  nobody opens a run on ticked for the life of the session while
  `expires_after_s` read to an operator as a week (issue #157). The
  cancellation tombstone is gone with it — `cancelled_value` no longer
  exists, because cancelling a model-created schedule now deletes its
  config cell (`api.delete_reserved_fact`), which is what keeps
  `config_key_prefix` a list of live schedules. `Wake` is `WakesIdle | SteersOnly` and `Lateness` is
  `OnTime | Late`: both are two-variant types rather than the `Bool`s
  they were, because each is read at one end and written at another and
  neither name carries its own polarity. The TOML `wake` key, the stored
  config cell and the tool result all stay booleans on the wire, and
  each boundary writes that translation down once.
  `relative_instant` (with `min_in_seconds`/`max_in_seconds`) turns a
  model's "in N seconds" into the absolute epoch second a `OneShot`
  needs, refusing anything outside 1..604800 in words. It exists because
  **the model has no clock**: the system prompt carries neither the date
  nor the time, so a model asked to check back in 45 minutes cannot
  compute the instant `at` wants, and the model-facing one-shot was
  unusable in practice for the case it is most wanted in. The caller
  supplies `now_s` rather than this module reading one, because this
  module performs no I/O — `client/scheduleseam` reads the injected
  `runtime/effects.clock`.
  `interval_occurrence`/`interval_late`/`recurring_expired`/
  `cron_occurrence`/`cron_late`/`cron_next_delay_ms`
  are pure functions over the occurrence arithmetic — deliberately
  factored out of the actor that drives them so a fencepost error gets a
  direct, deterministic test rather than one hidden behind a timer
  harness.
  **A schedule has an `Owner` as well as a `target`, and the pair is
  what bounds its life** (#163, #154). `Owner` is `OperatorOwned |
  StrandOwned(strand)`: a `[[schedule]]` table parses to the first, a
  model-created cell always carries the second, and `decode` has **no
  path** to `OperatorOwned` — a cell with no `owner` field reads as
  `StrandOwned(target)`, which is what every cell an earlier build wrote
  actually was, and the absent field can therefore only ever name the
  strand the schedule already fires onto. Ownership decides who may
  `list` and `cancel`; the target decides whose context a fire lands in.
  Keying cancellation on the creator is the fix: a schedule used to be
  cancellable only by the strand it fired onto, so a subagent's own
  heartbeat became uncancellable the moment that subagent settled and
  held a ceiling slot for the rest of the session. What ownership
  deliberately does *not* touch is a schedule's **identity**, which
  stays `{target, name}` — config, seen and fired keys are unchanged and
  name uniqueness is still per target across both stores, because an
  occurrence is a fact about a strand's timeline and two schedules
  sharing that pair would share a mark whoever owned them.
  `strand_prefixes(strand)` is the one place a strand's whole durable
  scheduling footprint is written down — the config, seen and fired
  prefixes, each ending in `/` so a reap cannot reach a
  similarly-named neighbour — and it is what `client/scheduleseam`
  retires on a run end. `Origin` gained a third variant with the owner:
  `OperatorConfigured | SelfScheduled | OwnerScheduled(owner)`, derived
  from the value by `origin_of` rather than paired on by the scanner,
  and the third one exists because text a parent scheduled onto a child
  must not reach the child as "a heartbeat *you* scheduled" — it names
  the owner and says the instruction is worth what a steer from that
  strand is worth, and no more.
- `client/scheduleseam.{Wiring, Door, seam, door, limits,
  describe_timing, cell}` — the host half of the model-facing scheduling
  door, filling `tools/schedule`'s seam the way `client/memory` fills
  `tools/remember`'s and for the same reason (`tools` may not reach a
  session). It is the **only** enforcer of three things: the operator's
  `Policy` (applied through `schedule.wake_under`, which caps `wake`
  rather than vetoing the call, so the tool can tell the model what it
  actually got), the `max_model_schedules`
  ceiling, and the shared bounds via `client/schedule.build`.
  `requested_timing` maps the door's four `RequestedTiming` shapes onto
  one `Timing`, and it is the seam's job rather than the door's because
  everything it needs is on this side: the one RFC3339 parser, the one
  cron grammar (`client/cron.parse`), the defaulted `Expiry` a recurring
  schedule always gets, and — for the relative one-shot `In(seconds)` —
  the session's injected `runtime/effects.clock`, read through
  `core/clock.read` exactly as the scanner reads it, never a wall-clock
  call of its own. `In` is the only arm that reads a clock, and it is the
  reason the argument exists at all: the model is told no date, so it
  cannot compute an `at`. `requested_expiry` defaults `max_fires` and
  `expires_after_s` and checks *neither* — both go on to
  `schedule.build`, whose `checked_expiry` is the same ceiling a
  `[[schedule]]` table meets, so this door holds no second copy of a
  bound. `describe_timing` is the one rendering both `create` and `list`
  use, and a cron reads back as `cron "0 9 * * 1-5" UTC+02:00, at most N
  times` — the clock said out loud, because a caller reading
  `0 9 * * 1-5` has no other way to know which 09:00 it got. A schedule
  with no offset still renders bare `UTC`
  (`schedule.render_utc_offset(0)`), because most have none and spelling
  `UTC+00:00` out every time would train a reader to skip the clause that
  matters on the rare one that does. `requested_timing`'s cron arm parses
  the door's `utc_offset` through `schedule.parse_utc_offset` — the same
  parser the operator's TOML key uses, so a model and an operator cannot
  disagree about `+05:30` — and an absent argument is plain UTC, which is
  what every request meant before the argument existed. `Wiring`
  carries `operator_schedules` for one reason worth knowing: both stores
  feed one scanner, which derives a fired-mark from `{target, name}`
  alone, so a model name colliding with an operator's would make two
  schedules share a mark and suppress each other — and this is the only
  place that check can live. `Wiring.runtime` is a **borrow closure**,
  not a runtime: the registry this seam joins is threaded into
  `api.open`, so it is built before a runtime exists, and it reads the
  session's one holder through `agency.borrow_runtime` rather than
  standing up a second actor. `Door` is the same three operations keyed
  on the **caller's** strand name, which is what `client/codemode` serves
  `schedule.*` over — one implementation behind both doors, so a program
  and a tool call cannot disagree about what this session's schedules
  are. `list(caller)` answers every cell whose *owner* is the caller,
  child-targeting ones included, and `cancel(caller, name, target)` finds
  `{target or caller, name}` and requires the owner to match, else
  `NotFound` — the same answer a name that does not exist gets, so a
  caller guessing at a sibling's name learns nothing from the
  difference.
  Both of its writes are guarded rather than blind: `create` commits the
  config cell with `api.put_reserved_fact_expecting(expected: None)`, so
  a name belongs to whichever writer commits first and the loser is
  answered `NameTaken` rather than having its schedule replaced — which
  is what makes "creating never silently replaces" a property of the
  commit instead of the tool door's `Exclusive` serialization, an
  argument that never covered the code-mode door's per-plan processes
  (#162). `cancel` deletes the cell through `api.delete_reserved_fact`
  instead of writing a tombstone over it, both because every scanner
  tick and every seam call reads the whole `schedule/config/` prefix
  (#164) and because, once `create` commits on the cell's absence, a
  tombstone would hold the name against every later create for the life
  of the session. The pre-checks stay — `name_is_free` is the only thing
  that can catch an operator's `{target, name}`, which has no cell for a
  claim to collide with — and the ceiling stays inexact under a
  code-mode fan-out, which can over-admit by up to `max_outstanding`;
  nothing rests on the exact count, so it is documented rather than
  fixed.
- `client/cron.{Expression, parse, source, matches, next_occurrence,
  previous_occurrence, max_expression_length, search_horizon_days}` —
  standard five-field cron: the parsed expression, what it refuses in
  words, and pure occurrence arithmetic over a UTC calendar. `Expression`
  is opaque because its value sets carry invariants only `parse`
  establishes (sorted, deduplicated, in range, `7` folded to `0` in
  day-of-week), so `client/schedule` stores the **source text** and
  re-parses on `decode` rather than storing an expansion. `parse` is
  total and its error is prose, because the only thing a caller does with
  it is put it in front of whoever wrote the expression. Both searches
  are strictly-greater/strictly-less and bounded by
  `search_horizon_days` — a legal expression need not recur (`0 0 30 2 *`
  asks for the thirtieth of February), so an unbounded search would not
  return. The one rule a reimplementation gets wrong is in here and
  documented at length: **when both day fields are restricted they are
  ORed, not ANDed**, so `0 9 1 * 1` fires on the first of the month *and*
  on every Monday. This module holds **no offset and no timezone
  handling at all**, and that stayed true when `client/schedule` grew a
  fixed `utc_offset`: the shift is applied by the caller, which adds
  `offset_s` to the instant it asks about and subtracts it from the
  answer, so nothing here reads a clock or knows an offset exists. No seconds field, no names, and
  `L`/`W`/`?`/`#` refused by name. Performs no I/O and reads no clock:
  the scanner supplies the instant.
- `client/scheduleadmin.{Admin, Row, CancelRefusal, admin}` — the
  operator's door onto the scheduling store, opposite
  `client/scheduleseam`'s model-facing one: it lists **everything** (an
  operator watching a session watches all of it) and cancels only what a
  strand wrote. A `[[schedule]]` table has no durable cell — it is
  configuration, parsed at boot, and the file is the record, the posture
  `client/rulescan` takes toward `[[rule]]` — so naming one is refused
  with the reason rather than ignored. Cancellation reuses
  `scheduleseam.retire` and then `schedulescan.poke`: one deletion order
  for both doors, because the order (marks, seen cell, config cell last)
  *is* the crash story, and a second order written here would be a
  second chance to get it wrong. `gateway.with_schedules` takes the
  `Admin`, and `client/serve` builds it over the very
  `scheduleseam.Wiring` the model's door uses, so `None` there means no
  admin.
- `client/schedulescan.{Options, ModelDoor, Message, max_timer_delay_ms,
  default_options, with_logger, with_model_door_open, poke, start,
  supervised}` — the
  scheduled-heartbeat scanner, and a **`weft/state_machine`**
  (loom#165). One state, `Watching`, which the machine never leaves; the
  data is the parsed operator list plus the runtime and nothing else; and
  the whole of its liveness is one **named** timeout under a single
  constant name, re-armed by every scan for the soonest boundary any
  still-active schedule needs. A scan that finds nothing active and has
  `DoorShut` `sm.cancel_timeout`s that name instead, so every path
  through a scan says what should be armed under it and the timer belongs
  to the machine rather than to a phase (`docs/weft.md` rule 8). The
  first arming is a zero-delay one made by `sm.on_enter`, which runs
  exactly once because the machine has one state — an injected
  `sm.continuing(Rescan)` would have scanned inside `start`'s own
  continuation, and "the first tick is armed and has not run" is a state
  the fixtures hold still and step through. Neither `weft/actor` nor a
  periodic timeout: the delay is *recomputed per scan* from the store,
  which neither a state timeout (cancelled by a transition this machine
  never makes) nor a fixed cadence can carry. It arms through
  `sm.with_timer_source(timer.Injected(after: runtime.effects.timers.after))`,
  so a simulated session's heartbeats still run on logical time and
  `schedulescan_test`'s fake wheel still drives them by hand — that
  injectable source (weft 0.4.2) is the thing whose absence kept this
  module hand-rolled. With it the generation tag `Message` used to carry
  is gone: `Message` is `Tick | Rescan`, arming under one name supersedes
  the previous arming, and a superseded wake dies in weft's own timer
  book rather than in a guard written here. `start` and `supervised`
  keep `gleam/otp/actor`'s `StartResult` and
  `supervision.ChildSpecification` — weft returns upstream's own types —
  so `client/serve` needed no change at the boundary.
  Every tick unions the operator's fixed
  list with the model's config cells read fresh from the store, never a
  cached list: a cell can appear or be cancelled between any two ticks
  and this actor is restartable, so a cache would be a second source of
  truth. The union is an append and nothing more, because a schedule now
  carries its own `client/schedule.Owner`: whose text a fire is comes
  from `schedule.origin_of` rather than from a pairing this actor used to
  carry, and a config cell can never decode as the operator's.
  `poke` is what the seam rings after a write so a new schedule
  starts on time rather than at the next armed deadline; it checks the
  name is registered first, because a send to an unregistered name
  raises and the caller is a tool body. `with_model_door_open` sets
  `Options.model_door` to `DoorOpen`, which keeps a slow rescan floor
  when the model may create schedules, so a lost poke self-heals within
  one `min_interval_s` instead of stalling forever.
  `process_schedule` dispatches the three timings, and `process_cron`
  mirrors `process_interval` step for step — read the marks
  (`marked_occurrences`, shared), settle the observation instant
  (`observed_since`), test `schedule.recurring_expired`, fire what is
  due, re-arm. The cron-specific arithmetic is all in `client/schedule`,
  so this half stays a scanner. Two differences are worth knowing. The
  seen cell is claimed by this actor as it always was, so `since_s` is
  available on a schedule's very first tick — which is exactly the tick
  that decides whether anything is owed, since a cron occurrence
  predating `since_s` was never asked for. And a cron expression with no
  next match inside `cron.search_horizon_days` is `Expired` for the
  tick, with a `schedule.cron_never_matches` warning: `0 0 30 2 *` is
  legal, will never fire, and must not leave the machine waking up over
  it forever. Unlike
  `client/rulescan` it is driven by its own named timeout on the injected
  `runtime/effects.Timers` clock, never by a writer hint, and it
  holds no progress state across ticks: every tick re-derives which
  schedules are due or expired from a bounded scan of the write-once
  fired-marks already in the store, read straight off `storage`
  (`client/schedule.fired_key_prefix`) rather than through the writer's
  mailbox — the same isolation `client/rulescan`'s direct reads give it,
  for the same reason: a slow tick must never queue in front of a
  settlement. The one fact the marks cannot supply is when a schedule's
  `expires_after_s` window opened — a schedule that never fired has no
  earliest mark — so the scanner is also the **single writer** of that
  schedule's `client/schedule.seen_key` cell, and claiming it is its only
  write besides the fire itself. `observed_since` reads the cell off the
  store like a mark and, finding it absent, claims it with
  `api.put_reserved_fact_expecting(expected: None)`; a `FactConflict`
  means another incarnation won the gap, so the winner's instant is read
  back rather than assumed. The cell is written at most once per
  `{strand, name}` — the invariant every reader of it rests on — and a
  store fault that leaves it unrecorded logs `schedule.seen_unrecorded`
  and measures that one tick from `now`, which expires nothing: a fault
  must neither shorten a schedule's life nor lengthen it. The same "durable-derived beats durable-stored" argument
  keeps `client/rulescan`'s cursor a checkpoint rather than a source of
  truth.
  **A settled target ends the schedule, and the check is a subagent's
  only.** Before any timing arithmetic, a schedule whose target is a
  subagent asks whether that strand has stopped: dead when its lineage
  cell carries the `reaped` mark, or when its `brief` has a terminal
  result (`api.await_strand_result(within_ms: 0)`, one immediate store
  read) — exactly the pair `client/agency.is_live` and `reap` decide
  from. A dead target's schedule is `Expired` for that tick: no fire, no
  re-arm, and no wake whoever configured it, which is the belt to
  `client/scheduleseam.reaping_hooks`' braces (#163). It **fails
  closed**: a `sub:` target with no lineage cell, or one whose cell will
  not decode, reads as finished — the opposite direction from
  `client/rulescan`'s hold, deliberately, because a held rule costs a
  tick while a fired schedule may open a run. A root strand answers
  `False` without a read at all: `main` is idle between runs rather than
  finished, so a terminal result there says the last prompt ended and
  nothing about the next one.
  A fire is one `api.steer_marking` when `Schedule.wake` is `SteersOnly`
  — the injection and the occurrence's write-once fired-mark in one
  transaction, exactly `client/rulescan`'s at-most-once argument, held on
  an idle strand rather than dropped or started. `WakesIdle` opts into
  `api.send_to_strand_marking` instead, which may start a fresh run on an
  idle strand: the one behavior a triggered rule is never allowed, safe
  here only because a schedule's mandatory expiry bounds how long it can
  keep a session alive. A session closed through a missed window catches
  up to **at most one** late fire per schedule at the next tick, never a
  replay of the backlog: an occurrence is judged late by whether the
  *immediately preceding* slot's fired-mark is missing, never by
  comparing the current time against a boundary computed from that same
  current time, which is always trivially on-time by construction.
- `tools/tail.{Tail, Since, new, push, since, received}` — the pure,
  bounded rolling window over one stream with a monotone byte cursor that
  the job runner holds per stream. It lived here as `client/jobtail` until
  the foreground tool collector needed the same primitive
  (`protocol-change/031`); `packages/tools/CLAUDE.md` now documents it.
  What the runner relies on is unchanged: `since(cursor)` tells a reader
  that fell behind how much it missed rather than handing it a
  plausible-looking window, and binary output goes out rather than being
  held back forever waiting for a character boundary.
- `client/retryconf.{default_policy, default_request_timeout_ms, max_request_timeout_ms, unbounded_attempts, parse_policy, parse_request_timeout}` —
  the optional `[retry]` table from the same `loom.toml`, parsed by the
  same strict, total discipline as `[schedules]` and `[jobs]`: unknown
  keys refused, `attempts = 0` refused, a negative delay refused, each
  refusal naming the key. It produces a `machine/operation.
  NormalizedRetryPolicy`, which `serve.Settings.retry_policy` carries to
  `api.Options.retry_policy`, so an operator's ladder is the one every
  run on the session uses. `attempts` is a positive integer or the
  string `"unbounded"`; `base_delay_ms` and `max_delay_ms` are
  non-negative milliseconds. A missing table, and every key a present
  table omits, comes from `runtime/api.default_retry_policy` — the one
  place those three numbers live, so the parser cannot drift from the
  runtime default. That default never gives up, so the table is mostly
  for the operator who wants a bounded ladder that fails the run instead
  of long-polling a provider that is refusing. `request_timeout_ms` is a positive integer in `1..86_400_000` milliseconds (default `600_000`, 10 minutes); `serve` applies it to `http.httpc_transport_with_timeout(request_timeout_ms + 30_000)`, `codex_transport.transport_with_timeout(request_timeout_ms + 30_000)`, and `provider_gateway.with_attempt_timeout`, and sets `wiring.Config.provider_timeout_ms` to `int.min(attempt_ms * max_routes + 60_000, 4_294_967_295)` so an attempt timeout settles as a retryable `TransportFailed` instead of racing into `runtime`'s `RequestDeadline` or overflowing ERTS `send_after`.
- `client/notice.{Work, Delivered, Activity, Due, IdleClock, key_prefix,
  heartbeat_tick_ms, default_heartbeat_ms, key, deliver,
  deliver_to_remote_child, activity, beat,
  idle_clock, observe, retain, heartbeat_text, minutes}` — harness
  notices about work that outlives its tool call. `deliver` is the
  completion notice a finished job or async execution sends its owner:
  `runtime/api.send_to_strand_marking` with a mark under
  `client/notice/job/<id>` or `client/notice/execution/<id>`, so a steer
  into an open run or a fresh run on an idle strand, spent at most once;
  a subagent is only steered (`may_wake`). `deliver_to_remote_child` is the
  one exception, for a spawner's decision (protocol-change/089): a child
  whose lineage parent is a `^` reference is woken by the same admission an
  S9 send uses, which gives the run the child's own spawn deadline and
  refuses one past it (then it falls back to the steer, so `Withheld`).
  `beat` is the idle heartbeat's wake, an `api.prompt` that treats
  `StrandBusy` as success. `IdleClock` is the pure, volatile record of
  when each sampled owner went idle: a busy sample forgets the strand and
  a due beat restarts its stretch. Both owning services sample every
  `heartbeat_tick_ms` (a minute, slower than the hibernation interval).
  `docs/design-notes/async-completion-wake.md` has the design.
- `client/owner_services.{OwnerServices, JobsOwner, FactAccess, FactFault,
  OwnerCapCall, working_directory_prefix, served_prefixes, jobs_owner,
  local_facts, local_jobs_owner, local, no_capability, unavailable}` — the
  one record of plain functions a session's workspace half calls back into
  the owner through: `escalate` (a policy refusal's decision), `facts`,
  `output` (the rolling output tail), `capability` (an owner-bound
  code-mode call), `holds` (a strand's tool list), and `notify`,
  `strand_activity` and `wake` (the jobs actor's completion notice, activity
  read and idle heartbeat). Locally every function is the call it replaced;
  a workspace on another node is given the same record backed by messages.
  `FactAccess` is fenced to `client/working_directory/` and `job/` (a key
  elsewhere is `NotServed` before any store is consulted) and keeps
  `FactFault` distinct: `StoreAbsent`, `Conflict`, `LeaseStolen(held_by)`,
  `Failed(detail)`. `jobs.Wiring` takes a `JobsOwner` plus a `session_path`
  label supplier instead of a borrowed runtime. `notice.deliver` is the local
  `notify`; `notice.sample` takes the activity and wake functions, with
  `sample_runtime` as the shim `async_runs` keeps. `serve` builds the local
  record (`owner_services.local`) and derives `wiring.Config.escalations` and
  `observe_output` from it. Background code mode (`async_runs`,
  `async_codemode`) is not ported and keeps its `Runtime`.
- `client/cap_placement.{Placement, owner_caps, executor_caps, placement}` —
  where each code-mode capability name is answered when the workspace is not
  in the owner's VM, built from the routers' `serviced_caps` constants.
  `cap_placement_test` fails on a name in neither group or in both.
  `codemode.OwnerSide` is the four doors the owner's arms read (surface with
  its Agency, notes, schedules, MCP), `codemode.owner_side` reads them off a
  `Config` and `codemode.owner_serving` builds them from a seam setting, an
  Agency and a scheduling door with no `Config` at all, which is what an
  orchestrator of a remote workspace has. `owner_arms` reads the arms for one
  seam, `owner_calls` composes `strand.*` and `notes.*` from them for the local
  router, and `owner_answering` composes the same arms to answer an
  `OwnerCapCall` from plain data (`owner_capability(config)` is it over the
  Config's own side). It refuses a seam the surface does not serve, and its
  `beyond` argument wraps the whole chain outermost for arms a `Config` does not
  carry. `peer.*` is one: a local session composes it through
  `serve.with_code_mode_peers`, and the owner of a remote one through
  `owner_codemode.answering`.
- `client/owner_codemode.{over_owner, advertising_peers, answering}` — code
  mode when the workspace and its owner are on different nodes, both ends in
  one module. `over_owner(config, owner)` is the executor's `CodeModeAttach.arms`:
  it serves the shipped default of both seams over a stand-in Agency (every
  operation `AgencyUnavailable` except `holds`, which asks the owner), and puts
  one router outside the execution's that sends each name
  `cap_placement.placement` gives the owner as an `OwnerCapCall` through
  `OwnerServices.capability`, inside the `ServedHere` worker so the capability
  host keeps reading its channel. A dead port or dropped link answers
  `owner_unavailable` at once. `answering(side, peers:)` is the orchestrator's
  end, built in `serve` for a registered workspace from the session's own
  Agency, scheduling door and peer wiring. `advertising_peers` appends
  `peer.*` to every seam a tool offers, for `serve.code_mode_tool` and the
  executor. Background programs and MCP façades are offered (see "Background
  code mode and MCP on a registered session" below); workflow steps of a
  foreground program are not (the owner names the refusal). An operator's narrower
  `--codemode-seams` choice is enforced by the owner, since the executor is
  not told it.
  `owner_codemode_test` drives the capability router through a real owner port
  and link, and `daemon_shipped_remote_caps_test` runs the route across two
  daemons.
- `client/workspace_policy.{Basis, session_base, session_toolchain,
  base_policy_for, base_policy_fault, go_cache_fault, protecting_*,
  admitting_*, widening_*, allowing_*, under_tools_config, merging_mounts,
  tool_environment, session_environment, prepare_directories, degraded,
  lsp_server_roots, lsp_places, env_text, ...}` — the sandbox policy,
  environment and directory layout of a session's workspace, as functions of
  plain values (a workspace path, the `[tools]` table, the Go caches, the
  owner's protected files). They moved out of `serve` so that the workspace
  half of session assembly can use them without importing `serve`, and so
  that an executor holding only a workspace can run the same composition. `Basis` is the four values `session_base`,
  `session_toolchain` and `go_cache_fault` read; `serve.workspace_basis`
  derives it from `Settings`. `prepare_directories` takes the owner's
  directory as an `Option` first argument, so the workspace half does not
  need the session path. Nothing here reads a session, a store or a mailbox.
- `client/workspace_plane.{WorkspaceSpec, Prepared, Census, Warning, Attach,
  CodeModeAttach, Retain, Children, WorkspacePlane, PromptFacts, Started,
  Local, LspPlane, prepare, start, start_local, worktree_wiring,
  start_effect_plane, mixed_entropy}` — the workspace half of a session,
  built alone. `prepare(spec, reading:)` spawns nothing: it discovers the
  toolchain, composes the session base with `workspace_policy.session_base`,
  refuses a base the sandbox cannot enforce or a Go cache that cannot be
  honoured, makes the directories and reads the machine into a `Census`
  (workspace root as an opaque string, toolchain result, effective language
  servers with roots resolved, installed-extension discovery, platform,
  shell, base policy, tool environment and its unset names, Git program,
  the workspace's two hook settings files as bytes, warnings). `WorkspaceSpec` is plain data, including `owner_files` (the
  index, memory store and digest paths to mask, `None` when the owner is on
  another machine); `reading` is the one closure `prepare` takes, because
  `[tools] env` values resolve from the machine's own configuration.
  `start_local(prepared, attach)` takes the owner's contribution as an
  `Attach` (logger, namespace, `Retain` custody callback, `OwnerServices`,
  the session label for the jobs actor, and `CodeModeAttach` carrying the
  owner's arms of code mode and the `code_mode` tool constructor) and
  starts the helper pool, the executor service and the broker, publishing
  `Helpers` then `Broker` through `Retain` in that order. It recomputes
  `session_base` first, because masks over the owner's files depend on files
  that exist only after the owner's storage opened (the second computation
  is the one the returned census carries; a test pins it). It builds the
  scratch, jobs and language-server wiring, the code-mode configuration
  (workspace doors first, `CodeModeAttach.arms` last, so the peer router
  wraps the working-directory router as it did), the workspace's tools
  (`contributions.workspace_tools` then `directory_tools`, less the
  operator's deactivations) into the registry `run` dispatches over, and
  prepares the Git identity, whose warning joins the census. `decls` is that
  registry described, in registration order. `start` returns only the interface a remote workspace
  matches, `Started{plane, children, decls}`; `start_local` returns `Local`,
  which adds the pool, executor, language-server plane, code-mode
  configuration that `serve` still needs. `Children` is
  three adders (`scratch`, `jobs`, `lsp_manager`) because `serve` splices
  each into its services tree at its established position; each holds only
  its child specification. `WorkspacePlane` is `run(ToolRun, Authority)` (the
  workspace half of `wiring.run_tool`), `broker` (for the code that holds a
  broker actor for its own reasons: aborts, code mode, language servers,
  teardown), `clear_call: ClearCall` (how the owner's non-tool work clears one
  call: imported hooks, the goal check, the Git observations), `census`, a lazy
  `prompt_facts` (the workspace's guidance files as text and the helper's
  health, so a pinned prompt pays for neither), `resolve_directory`
  (`directories.resolve_addition` against the workspace's filesystem),
  `live_jobs`, `fatal` (pool, executor, broker pids) and `close` (the
  language-server stop `close_instance` runs). A local plane never calls
  `OwnerServices.capability`: the owner's code-mode arms are composed into
  the router directly. `mixed_entropy` and `start_effect_plane` (the
  one-shot planes' entry, which `serve.start_effect_plane` delegates to)
  live here too.
- `client/tool_placement.{Placement, core_names, workspace_names,
  owner_names, placement}` — which half runs each built-in tool, as two
  lists of names built from the tool modules' own name constants.
  `placement(name)` is `Ok(WorkspaceSide)` for `bash`, `grep`, the file
  tools, `code_mode`, the `job_*` tools and `working_directory`;
  `Ok(OwnerSide)` for the agent family (with `todo`), `history_search`,
  `remember`, `schedule_*`, `context_remaining`, `load_skill`, `peer_*` and
  `advise`; and `Error(Nil)` for an extension's tool, which a local session
  runs on the owner and a remote one will refuse. `tool_placement_test` builds
  each half with every plane enabled and fails on a name built and not placed,
  placed on the wrong side, on both sides, or listed and not built.
- `wiring.{run_placed, WorkspaceRun}` — the routed tool surface. `serve`
  replaces the `run` slot of the built `Effects` with `run_placed(owner_run,
  run_holder, session, clock)`: a name `tool_placement` puts on the workspace
  reads its stored `Authority` and runs through the plane's `run`; everything
  else, owner-side built-ins and extension tools, takes the path every call
  took before. The plane's `run` closes over the workspace's registry, so it
  is held in a second `tool_holder` (started with the first by `start_holders`
  and retired with it under `custody.ToolConfig`) for the reason the
  configuration is: the effect surface is copied into every process that holds
  the runtime. The owner's registry holds the workspace's tools only as
  `contributions.described_tools(decls)`, `tool.Described` with a `run` that
  refuses, built by `tool.from_described`; a routing mistake meets that
  refusal, never a tool. `ToolSurface.recover` stays `None`.
- `client/hookserve.{Contents, read_contents, gather, load_from}` — imported
  hooks over sources read on another machine. `read_contents` is one file as
  `Missing`, `Bytes` or `Unreadable(reason)`; `gather` pairs each located
  source with its contents, reading the operator's file on the owner and
  taking the workspace's from the census by path; `load_from` is `load` over
  those pairs, so parsing, the trust check against the owner's record and the
  merge are the same function whichever machine the bytes came from. `load`
  is `load_from` over files read here.
- `client/directories.{resolve_addition, admin_over}` — the half of an
  operator's `add-dir` that needs the workspace's files, and the door built
  over a resolver for it. `admin_with_facts` is `admin_over` with
  `resolve_addition` over the session's workspace; `serve` passes the plane's
  `resolve_directory`.
- `client/system_prompt.{discover_user, discover_workspace, render_guidance}` —
  `discover` split at the machine boundary. The operator's global `AGENTS.md`
  is read on the owner; the workspace's `AGENTS.md` and `CLAUDE.md` arrive
  from the plane's `prompt_facts` as text, and `serve.render_prompt` renders
  the same document the single lookup did (a test pins the equality).
- `client/contributions.{workspace_tools, directory_tools, OwnerTools,
  owner_tools, compose}` — `built_in` is now the workspace's tools (the five
  core tools, `code_mode`, the `job_*` tools) composed with the owner's
  (`agent_*`, `history_search`, `remember`, `schedule_*`,
  `context_remaining`). `compose` cuts the workspace's list after the run of
  core tools and after `code_mode` and wedges the owner's two runs in, so the
  registration order (the pinned prompt's tool index) is what it always was
  whichever tools are absent. `tool.Described` is a tool's name, description,
  snippet, schema, replay and execution mode: what a registry needs to offer a
  tool whose behavior is on another machine.
- `client/jobs.{JobsPolicy, Request, Audience, Released, Started, Cursors,
  Polled, Listed, Refusal, Spill, Wiring, Message, StdinEnd, Control, Ask,
  max_jobs_per_strand, default_wall_ms, tail_bytes, settle_grace_ms,
  stop_grace_ms, runner_ask_ms, default_policy, parse_policy, blob_spill,
  staging_path, start, supervised, start_job, release_job,
  sample_heartbeat, poll_job, list_jobs, kill_job, write_stdin,
  await_job, await_completion}` — the session's background
  jobs: one `weft/actor` in the **restartable** services tier beside
  `client/extension/hosts`, and one weft runner per job. The actor owns
  the durable `job/<id>` record, the per-strand ceiling of four, and the
  closures that cancel and write stdin; the runner owns the jailed
  execution, the two `tools/tail` windows and the staging files.
  **The runner and not the actor calls the broker**, and two clauses of
  the broker's contract force it: `clear_call` waits out a full helper
  pool in the *caller's* process, so an actor that cleared would stop
  answering polls the moment the pool filled; and the relay monitors
  whoever owns the events subject and cancels the execution when that
  process dies, so the owner has to be a process whose life is exactly
  the job's. A live job's output is therefore read by a **monitored
  call** from the actor into its runner, and a finished one's from the
  tails the runner handed back with its final report. The terminal fact
  is written when the runner's **weft outcome** arrives, never when its
  settlement message does: an outcome is reported only after the worker
  exits, so the scope's exit is the drain proof. The task is a plain one
  rather than a managed one, deliberately — a managed task witnesses
  owners a worker *discovers*, and this worker discovers none. Admission
  claims the cell with `api.put_reserved_fact_expecting(expected: None)`
  *before* the clearance (the effect sandwich applied to a spawn) and
  **deletes it** if the clearance refuses, because a refusal is not a
  crash and a job that never existed must not hold a ceiling slot.
  Attribution never rests on message order: the runner bounds its own
  fold at the deadline and both tells the actor *and* carries the cause
  in its final report, since those two reach the mailbox from different
  senders. On start, an injected `actor.continuing(Reap)` sweeps `job/*`
  and commits `Lost(VmRestart)` for everything still live — for **both**
  restart cases, because telling this session's first start from a
  supervisor restart needs state that outlives the actor and dies with
  the VM, which is machinery bought for a word nobody branches on.
  Production waits use `WatchOne` to obtain an ownership-checked completion
  witness alongside the current `Polled`. The first waiter starts one linked
  weft actor; later waiters share it without registering their subjects.
  `commit` stops it after applying the terminal event and attempting the fact
  write. Each caller monitors it and rereads `poll_job` on DOWN or timeout;
  DOWN itself never means success. A monitor installed after completion also
  wakes, and the witness follows its jobs-owner parent on restart or kill.
  Refused clearance stops it before deleting the held record. Terminal jobs
  and swept records retain no witness. Persistence errors retain the existing
  in-memory commit behavior; a wake proves write-attempt ordering, not successful
  storage under an owner failure.
  **Each job's `Audience` decides who hears about its end.** `NotifyOwner`
  (a background `bash`) sends the owner a completion notice after the
  terminal commit; `CallerWaiting` (an auto `bash`) is silent until
  `release_job`, or until the caller the actor monitors from admission
  dies; `ProgramWatches` (`cap/job`) never notifies. The notice goes out
  from the actor's own settlement handlers and from the restart sweep for
  the jobs it just declared lost, never from the session-stop drain. An
  owner's kill, an operation abort and a session stop are silent. A
  `Beat` tick every minute samples owners of live jobs for the idle
  heartbeat under `JobsPolicy.heartbeat_ms` (`[jobs].heartbeat_s`). Only
  a job whose `Request.idle_wake` is `tools/job.WakeWhenIdle` counts, and
  the listing names only those jobs: the heartbeat is opt-in per job, via
  `bash`'s `heartbeat` argument, so a passive watcher never wakes its
  owner. The choice is held on the actor's in-memory `Held` rather than
  the durable record, since no job is live across a restart.
- `client/jobseam.{Wiring, Door, max_wait_ms, ask_timeout_ms,
  start_margin_ms, first_slice_ms, max_slice_ms, door, production, none, real_rest}`
  — the host side of the model-facing jobs door, mirroring
  `client/scheduleseam`: six closures keyed on the caller's strand,
  which `client/jobtools` turns into `tools/job` and `cap/job` surfaces.
  Ids are text here
  and typed behind it, and this is the one place a string becomes a
  `jobstate.JobId` — with `Invalid` rather than `NotFound` for a
  malformed one, because "that is not a name a job could have" is a typo
  to fix and not a job to stop looking for. `workspace_plane` selects
  `production`, whose positive waits call `jobs.await_completion` on the real
  monotonic time base. `door` retains the injected clock and rest over
  `weft/poll` for simulations. Both wait in the caller's process, so a model
  blocking thirty seconds on one job cannot stop other actor requests.
- `client/jobtools.{seam, capability_door, refusal, started, polled,
  listed}` — the translation between `client/jobseam.Door`'s vocabulary
  and the model's. `tools` may reach only `core` and `broker`, so neither
  package may name the other's types and something has to sit between
  them; `client/scheduleseam` needs no such module only because that door
  was written in `tools/schedule`'s words to begin with. Two entry points
  and one translation: `seam` fills the `job_*` tools and is keyed on a
  `tools/tool.Ctx`, `capability_door` fills `codemode/workspace.JobDoor`
  and is keyed on the strand and the operation an execution belongs to,
  because a capability call has no `Ctx`. Both bind the owning strand
  from the caller and both carry the caller's **real** operation, since
  that is what `broker.abort` addresses and therefore what decides
  whether an operator's abort reaches a running job.
- `client/codemode.{over_mcp, seam_allowlist, seam_caps_on}` — what a
  configured MCP server does to the seam a model is offered. One
  `Config.mcp` field, for the reason `surface` is one field: a server
  widens each installed program mode's *allowlist*, its rendered *description*,
  the *generated table* the hermetic build takes, and the capability
  *router*, and a host that could set those apart would eventually set
  them apart. The default workspace and orchestration modes both route the
  configured MCP façade; an explicit workspace-only host stays effect-only.
- `client/codemode.{Surface, Seams, serving, orchestrating,
  surface_seams, surface_seam, seam_policy, seam_caps, tool_seam,
  vetting_seam}` — which code-mode seams this host serves.
  `Surface` is `Workspace`, `Orchestration(agency, spawn_ceiling)` or
  `Both(...)`: one field, because the vetting allowlist, the capability
  router and the admission ceilings have to agree and a host that could
  set them apart would eventually set them apart. `Seams`
  (`WorkspaceOnly` / `OrchestrationOnly` / `BothSeams`) is the same
  choice as a *setting* — what a flag can carry before there is an
  `Agency` to serve the orchestration seam with — and `serving` turns
  one plus an Agency into a `Surface`; `orchestrating` is the
  orchestration-only case of it. `seam(config)` publishes exactly the
  seams the surface serves as `tools/codemode.Seams`, each with the
  allowlist and the serviced capabilities read off the running policy,
  so what the model may ask for and what will judge it cannot drift.
  `tool_seam` / `vetting_seam` are the two directions of the mirror
  between `vet/policy.Seam` and the tool's own `Seam`.
- `client/mcp.{Layer, Server, Refusal, Options, none, serving, start,
  stop, routing, allowed_imports, surfaces, generated, serviced_caps,
  listings, sha256_hex}` — the MCP layer (#106): the configured servers
  this host actually reached. `start` fans every `catalog.McpServer`'s
  bring-up out over a `weft` run — one task per server, bounded by the
  catalogue's own length — rather than folding them one at a time, so an
  N-server boot pays one shared clock for every handshake timeout rather
  than N consecutive ones; `weft.start` hands outcomes back sorted by
  input position, so zipping them against the unchanged `servers` list is
  what restores catalogue order regardless of which server answers first.
  Each task connects its server over `gleam_mcp/transport.PortTransport` (for `McpStdio`) or `client/mcp/http.seam` (`ChannelTransport` over `provider/http.Transport`, for `McpHttp` with `none`, `bearer`, `macaroon`, or `oauth` credentials from `client/mcp/oauth` and `client/mcp/credentials`),
  hand-shakes, lists its tools and generates its `cap/mcp/<server>`
  façade, keeping the client **running** for the session because dispatch
  is the same client; each failing step refuses *that* server with a
  worded `Refusal` and the boot goes on without it, and a `Crashed` weft
  worker becomes a worded `Refusal` too rather than taking the boot down.
  `routing` is the capability arm: a cap under `mcp.` is answered as
  `satellite.ServedHere` — no `CallSpec`, no jail, no policy — and
  everything else is handed to the router beneath untouched. The client
  actors are started from a throwaway unlinked process on purpose, two
  `process.spawn_unlinked` calls below `start_one` itself, so a
  third-party server's client cannot fell the server; that isolation does
  not depend on which process runs `start_one` — a weft worker moves who
  calls it, not how the actor is severed from its caller, so bring-up
  needed no re-link back to the boot's own process and no accessor onto
  `gleam_mcp/client.Client` to do one. `Layer` is then the only handle on the
  clients, and `serve.shutdown` is what stops them.
- `client/system_prompt.{Host, Rendered, Assembled, Origin, assemble,
  render_pack, pack_source, guidance, pinned_in, pinned, pin}` — the I/O
  half of the pure `prompt` package. `Host` is every `pack.Environment`
  field gathered from a real source; `pack_source` picks the shipped pack
  or the one `LOOM_PROMPT_PACK` names (a host that sets `Settings.pack` hands the
  source text in directly, skipping the environment, and the origin is
  `Provided(label)`); `render_pack` renders it or
  refuses; `assemble` chooses between the `LOOM_SYSTEM_PROMPT` override,
  the pinned cell and a fresh render; `pinned_in`/`pinned`/`pin` are the
  two ends of the reserved `prompt/` cell. Nothing here is called per
  turn — the whole module runs once, at boot.
- `client/system_prompt.{GuidanceFile, GuidanceOrigin, discover, guidance,
  render_file, origin_name, agents_file, claude_file,
  user_default_directories, max_guidance_file_bytes}` — the session's
  instruction files and the fence they reach the model behind. `discover`
  fills three slots in render order: the operator's global `AGENTS.md`
  (under `~/.agents` then `~/.loom`, first found wins), the workspace's
  `AGENTS.md`, and the workspace's `CLAUDE.md`. `guidance` joins them into the one string
  `Host.guidance` carries, each file inside an `<instructions>` fence
  naming its path and its `origin_name` — `workspace` or `user-default` —
  which is the vocabulary the pack's framing prose is written against.
  The home directory is a parameter rather than a `HOME` read, so the
  whole lookup is testable without a process environment; `serve` reads
  `HOME` and passes it in.
- `client/wiring.{request_target, resolved_target, strand_thinking_level,
  thinking_level}` — the model-routing half of the seam: which role (if
  any) a captured identity is on and therefore whether the dispatch walks
  a chain, the `ForResolved`-only target every deferred poll and every
  off-route generation takes, and the two directions of the map between
  the machine's seven-point thinking scale and the provider's six-point
  one — `thinking_level` maps minimal to low and preserves the other levels;
  `strand_thinking_level` lifts an entry's declared level to seed a strand.
- `client/wiring.{Config, build_effects}` — the production effect seam:
  a `runtime/effects.Effects` over the real provider gateway, broker,
  and tool registry (promoted from `conformance/wiring`; spec-gaps M2
  item 7). The conformance wiring/e2e suites still prove it.
  `Config.escalations` is the escalation seam a policy refusal goes
  through — from `escalating_runner` for a refusal the broker handed
  back, and from the `Ctx.raise_refusal` seam for one a tool met
  elsewhere; both build the same `escalate.Refused` from the same
  `ToolRun`. There is deliberately **no** session-wide grant list,
  because a grant that cannot be attributed to the call in hand must
  widen nothing.
- `client/wiring.{run_tool, terminates}` — the tool-dispatch boundary and
- `harness/vision` keeps requests with images
  through the `vision` chain when the strand's configured identity is text-only.
  Admission uses the vision head's accounting facts and refuses an unavailable
  or blind route before dispatch. The shared classifier examines this strand's
  projected context plus its immutable admitted batch. A new text prompt, an
  assistant answer, a sibling message or a stopped run does not hide historical
  pixels. Compaction or navigation that removes all images allows the next
  text-only run to return to the strand's configured route. No other strand's
  history is scanned. The live block-summary observer uses the same classifier
  so a vision follow-up retains the endpoint confidentiality restriction.
  Text-only fallback projections use an honest unavailable-image placeholder;
  they never claim an earlier model described the image. Explicit `vision`
  declarations override the built-in capability.
  Before preparing dispatch, wiring counts the original user and tool-result
  images after the operation's source leaf and gives the gateway a request-local
  protected count. The scan crosses compactions through their preserved parent
  links, ignores copied retained tails and stops at the immutable run boundary.
  The gateway budgets historical images independently for every fallback model
  and refuses an oversized active turn locally. A successor run excludes old
  images from protection; compaction cannot reclassify retained history as new.
  GLM-5.3 (with or without the `zai-org/` prefix) defaults to text-only;
  GLM-5.3-Flash remains distinct. Unknown identifiers retain the legacy
  image-capable default. A text follow-up retains vision even after projection
  removes a preceding failed assistant message.
  The catalogue parse refuses a `vision` chain that names a
  `vision = false` entry, so a retryable walk cannot deliver an image
  to a model that cannot read it. `Config.facts` carries the entry's
  `catalog.ImageReading` beside its resolved facts and api, so the
  capability and the accounting read one seam and cannot drift.
  the one conversion across it. `run_tool` always settles as
  `effects.ToolCompleted`, and its `terminate` is now the outcome's own
  `tool.Terminate` rather than the hardcoded `False` it was: `terminates`
  is where `TerminateRun` becomes the `Bool` the frozen effect type
  carries, and it is the only place the polarity is written down.
- `client/wiring.{compaction_hooks, strand_window, resolution}` — live
  compaction's host half, separable so a host with its own provider
  surface can run the real hooks. `compaction_hooks` builds the whole
  `effects.Hooks` record through `runtime/hooks`: real admission from
  the gateway's resolved model facts, threshold and overflow over the
  strand's durable projection, the notes checkpoint as every structural
  decision (`VerdictSupplied`, no usage; a branch summary and an
  unbuildable checkpoint decline), and the near-limit reminder on the
  `context` slot. `strand_window` is the window a strand is measured
  against — its own catalogue entry, else the fallback — exposed so
  `serve` can build the `context_remaining` seam from the same rule
  before the config exists. `resolution` asks whether the configured
  role still routes. There is no summary request, no sink and no
  progress hook: no summarizer serves this host, and a `SummaryRequest`
  reaching `dispatch` is refused terminally.
- `client/checkpoint.{Recall, Closed, Checkpoint, max_notes_bytes,
  header_prefix, instructions_fence, reminder_prefix, for_operation,
  render, reminder_point, reminder, reminder_text, remaining_seam}` —
  the context checkpoint: what replaces the older half of a strand's
  context when its window fills. `for_operation` builds it from durable
  state alone — the operation's frozen preparation, the strand its
  `op.meta` names, that strand's `agent/{strand}/` cells newest first,
  the compactions already on its branch (the window ordinal) — and
  `render` is the text: a `[loom]` header naming the window, the counts
  and where the cut messages went (`history_search` when `Recall` says
  the strand can call it), the notes quoted as data under
  `max_notes_bytes`, and an operator's `compact` instructions quoted in
  their own fence. A prior checkpoint is named by session and entry ID
  for exact retrieval of inherited context. `reminder_point` is one reserve below the threshold's
  cut, `reminder` the user message the `context` slot appends past it;
  that slot counts the messages the request already carries rather than
  reading the branch again, which cost a scan and decode per request
  (issue #359).
  `remaining_seam` fills `tools/context`'s seam from the same projection
  and token fold the threshold reads. `docs/architecture/compaction.md`
  carries the argument for a checkpoint over a summary.
- `client/wiring.compaction_hooks` enables exact retained-tail references only
  when its registry contains `history_search` and the durable strand
  configuration activates that tool. Threshold and overflow preparations share
  this gate. Manual compaction applies the same gate at the gateway boundary,
  so custom and restricted tool surfaces retain payloads verbatim.
- `client/serve.{default_reserve_tokens, default_keep_recent_tokens}` —
  pi's compaction defaults, and the only place they are stated.
  `LOOM_COMPACTION`, `LOOM_COMPACTION_RESERVE` and
  `LOOM_COMPACTION_KEEP_RECENT` override them; settings that cannot
  describe a working compaction disable it rather than firing a
  threshold that prepares nothing.
- `client/contributions.{Origin, Contribution, Collision}` — who
  contributed a tool (`BuiltIn` | `Extension(name)`), one origin's
  ordered tool list, and the refusal when two contributions claim one
  name. `code_mode` is `BuiltIn` and gated on its plane, exactly as
  `history_search`, `remember` and the `schedule_*` tools are.
- `client/contributions.built_in(Option(Agency), Option(CodeMode),
  Option(History), Option(Memory), Option(Schedules), Option(Context),
  Option(Jobs), Option(lsp/query.Door), List(#(String, String)))`
  — the host's own single contribution: five core tools, plus the six
  `agent_*` tools only when a messaging plane exists, plus `code_mode`
  only when this host wired a code-mode pipeline, plus `history_search`
  only when its search index opened, plus `remember` only when the
  memory session beside the session file opened, plus the three
  `schedule_*` tools only when the schedule store did, plus
  `context_remaining` over `client/checkpoint.remaining_seam` — the one
  seam every served session has, so its `Option` is for a registry built
  with no session behind it. A plane that is absent contributes nothing
  at all. When code mode or jobs is available, the built-in `fs_read` also
  receives `codemode.cap_scheme` or `job.scheme`, respectively. The schemes
  reuse those planes and add no separate registry entry. A language-server
  door (ADR-015 §6 and its code-mode addendum) builds `fs_write` and
  `fs_edit` with `tools/lsp.diagnostics_observer`, so a landed write's
  result gains its settled diagnostics; with `None` the two write tools are
  the plain ones and the definitions are byte-identical to a host that
  never heard of language servers. `serve` passes the session manager's
  door when the catalogue configures an `[lsp.<name>]` server that
  survived its load, and `None` otherwise (see "Language servers"). The
  last argument is the served profiles' hints as `#(server name, hint)`,
  attached to offers that admit and serve `cap/lsp`. The `code_mode`
  description and `cap://lsp` read carry them with the native API. The default
  registry does not register top-level `lsp_*` tools unless `[tools] lsp_tools
  = "on"` (`catalog.LspTools`) and a door both exist; `contributions.lsp_query_tools`
  then appends the five `tools/lsp_query` tools and `tool_placement`
  places them on the workspace. Without a served LSP
  capability it advertises no naming hints.
- `client/contributions.registry(List(Contribution)) ->
  Result(Registry, Collision)` — the seam an installed extension enters
  the registry through. Last-registration-wins survives *inside* one
  contribution; a name two contributions both claim is refused, so an
  extension can shadow neither a built-in nor a peer. `serve.boot`
  turns a `Collision` into a boot refusal through
  `contributions.collision_message`, which names both origins.
  `contributions.deactivate(contributions, names)` runs first and drops
  those names from the **built-in** contribution only, which is the whole
  of how an extension's tool comes to stand in for a built-in one: an
  active built-in still collides, a deactivated one leaves its name free.
  `serve.Settings.deactivated_tools` fills it from `LOOM_DISABLE_TOOLS` and
  the `[tools] disabled` key of `loom.toml` (`serve.deactivated_union`), to
  which a profile's `[profiles.<name>.sandbox] disabled` adds at assembly.
  What a
  registry produces reaches a session once: the prompt index and
  `active_tool_names` are both fixed at session creation, so an
  extension installed later is seen by the next session, not this one.
- `client/workspace_policy.session_base(Settings, String, String, String,
  Result(Toolchain, String))` — the whole composed session base in one
  named function: the index and memory protections, `allowing_tool_tmpdir`,
  `allowing_imported_hook_env`, `under_tools_config`,
  `widening_linked_worktree`, `admitting_codemode`, `merging_mounts`, in
  that order. `assemble_in` calls it and `base_policy_fault` validates the
  result. It is a function rather than an inline pipeline so a test can
  read the composed allowlist back — `policy.meet` intersects `env_allow`
  against this, so a step left out is not a missing convenience but every
  call that wanted the name refused.
- `client/workspace_policy.protecting_index(SandboxPolicy, String)` — the base
  policy with the search index added to `protected`. A security property,
  not hygiene: snippets from that index are read back into *future*
  sessions' contexts, so an index a model can write is a channel from one
  execution's output into a later execution's input. `protected` bars
  writes; since ADR-019 it bars native reads as well, matching the jail's mask.
  `assemble` composes it before `base_policy_fault` validates, so the
  addition is checked by the same gate every other path is.
- `client/workspace_policy.protecting_memory(SandboxPolicy, String, String,
  String)` — the same bargain one step along, over `loom-memory.db` (with its
  WAL family) and `loom-memory.notes`. More direct than
  the index's: a search snippet reaches a later session only if a model
  searches for it, while the notes index is injected into **every** run of
  every session on the repository, unasked.
  The paths are conditional — masked once they exist, or before that where a
  writable root reaches them — because the jail refuses to mask a *missing*
  protected path under a read-only parent and none of these files exists
  until a note is written.
  `protecting_rules` is the same argument for `loom-rules.md`, which the
  prompt carries whole at the start of every new session. The functions share
  one `protecting(always:, where_maskable:)` mechanism rather than each
  carrying a copy.
- `client/workspace_policy.state_root_mask_candidates(String)` and
  `client/workspace_policy.protecting_state_root(SandboxPolicy, String)` — what the
  daemon masks under its state root, and the composition `resolve_managed`
  applies in place of the root. **The state root is not itself a mask**,
  and that is the invariant: masking `~/.loom` wholesale reads as prudence
  and broke a workspace an operator had every right to open on it — a
  session created there to edit `loom.toml` got a Seatbelt profile denying
  reads over the jail's own working directory, so every jailed `bash`
  answered `getcwd: cannot access parent directories`, `ls` printed
  nothing, and the code-mode satellite could not open `.`. Each entry is
  decided on one question — could a jailed process reading or writing it
  obtain a credential, another session's data, or the daemon's control?
  Masked: `owner.token`, `tokens/`, `sessions/`, `catalogue.db` with its
  WAL family, `workspaces/`, `domains/`, `locks/`, `daemon.lock`,
  `launch.lock`, `endpoints/` and `daemon.endpoint` (those last two carry
  no secret and are masked as *control*: a launcher adopts a running
  daemon by the PID and birth marker it reads there), and `run/`, the
  code-mode socket root, which only a satellite's own base reopens for
  its one directory (`client/codemode.reaching_socket`). Not masked: the
  `loom*.toml` catalogues, which name environment variables rather than
  holding secrets, `extensions/`, `logs/` and `daemon.log`. The blob store
  needs no entry: it is `blobs/` inside the session's domain directory
  (`workspaces/<digest>/` or `domains/sessions/<id>/`), so the `workspaces/`
  and `domains/` masks already cover it, and the base policy protects
  nothing inside the workspace. `workspaces/` and `domains/` are created by `daemon/root.directories`
  and sit in `established_masks`, so a session admitted before the first
  domain of either kind still masks both. Adding an entry that the daemon
  creates lazily means adding it to `lazy_masks`, not `established_masks`: the
  jail refuses to mask a *missing* protected path under a read-only
  parent, and that refusal is a refusal of every jailed call. `lazy_masks`
  is filtered on **existence or a writable root**, never on writability
  alone — an ordinary workspace grants no writable root over `~/.loom`,
  so a writability-only filter left `tokens/`, `workspaces/` and the
  catalogue WAL readable from every jail. The public
  `state_root_mask_candidates` is the unfiltered list; `protecting_state_root`
  is what a session actually gets.
- `client/workspace_policy.build_plane_policy(writable, state_root)` — the base an
  extension install's jailed build runs under, and the second place the
  state root has to be masked. The extensions root is
  `<state_root>/extensions` by default, so the build runs one directory
  below `owner.token`. It grants no readable root beyond the staging
  directory: `start_build_plane` discovers the toolchain *before* it
  builds this base, then admits the discovered toolchain mounts onto it, so a compile reaches what it needs by name
  rather than by inheriting the host. Every state-root entry goes in **conditionally**
  here, `established_masks` included, because an install may be the first
  thing that ever runs on a host and a mask over a path a daemon has not
  yet written, under a parent the narrowed build may not write, is the
  refusal that took every jailed compile with it in #304. No blob mask is
  constructed either: an install has no content-addressed store, and a
  session's store is in the state root, not in a root the plane can write.
  `serve.start_build_plane` therefore takes a `state_root` argument, and
  `client/extension/cli` derives it as the parent of the extensions root,
  which is the inverse of `record.root_for`.
- `client/workspace_policy.admitting_codemode(base, discovered)` — the base half of
  the code-mode mount plan. The toolchain is located *before* the base
  policy is built (`workspace_plane.prepare` makes the discovery call and
  `serve.code_mode_mcp` only reports it) because the base has to carry what a
  satellite requires: mounts compose as the meet by path, so a base built
  without them would refuse every code-mode launch. Both halves read
  `client/codemode.toolchain_mounts`, so they cannot drift. A host with no
  toolchain is left unchanged, because it registers no `code_mode` tool
  and will launch no satellite. A toolchain prefix overlapping a
  `protected` entry — a seed unpacked inside the daemon's state root, say
  — is refused at boot by `base_policy_fault` naming both paths, which is
  the same treatment `broker/policy.validate` gives every mount-over-mask
  pair.
- `client/workspace_policy.admissible_toolchain(discovered, base)` — the step in
  front of `admitting_codemode`, in both the session assembly and
  `start_build_plane`. It turns a discovered toolchain into an `Error`
  when one of its mounts would shadow a writable root of `base`
  (`codemode.clear_of`), so the base never carries the mount — which
  `validate` and the helper now refuse (`protocol-change/057`), and which
  would otherwise refuse the whole boot — and no `code_mode` tool is built
  while `serve.code_mode_mcp` logs the sentence. The session asks a base assembled with
  the toolchain already in it for its writable roots, which is the same
  answer, because `admitting_codemode` changes mounts and no root. An
  operator's `[workspace] mounts` line naming a read-only ancestor of the
  workspace is *not* filtered: `base_policy_fault` refuses the boot naming
  both paths, the treatment every written mount gets.
- `client/workspace_policy.{base_policy_for, admitting_config_mounts}` select the
  session's filesystem view. `catalog.ReadScope` defaults to `HostReads`,
  with readable root `/`; `WorkspaceReads` selects the minimal helper view.
  The trusted `[workspace] read_scope` setting and daemon `--read-scope`
  flag select between them. There is no language-specific admission list
  and session assembly does not infer read grants from package manifests.
  Writes remain scoped to the workspace, linked Git metadata, and explicit
  writable mounts. Native reads (`fs_read`, code mode's `fs.*` and
  `search.*`) are judged by the same policy value: `codemode.workspace_seam_*`
  and `search_seam_*` take the session base policy and widen it with the
  request's additions (ADR-019). HOME and TMPDIR remain under the workspace, so build
  caches do not require host-home writes. A configured mount overlapping
  a protected path refuses assembly. Protocol-change/020's addendum records
  why the minimal view is now an explicit restriction.
- `client/workspace_policy.base_policy_fault` refuses a **workspace inside a mask**
  as well as a policy `broker/policy.validate` rejects. `protected` is the
  policy's only subtractive verb and no grant carves a hole in one, so a
  writable root at or under a masked entry yields a session that comes up
  and then fails on its own working directory. It is refused at boot and
  at session creation instead, naming the entry, so an operator who points
  a workspace at `~/.loom/sessions` is told to choose another directory
  rather than discovering it from the first tool call.
- `client/serve.Settings.codemode_seams` — which code-mode seams this
  server offers (`--codemode-seams workspace|orchestration|both`,
  default `WorkspaceOnly`). A setting for the same reason
  `base_policy` is one: the choice belongs to whoever stands the server
  up, and the Agency the orchestration seam routes onto does not exist
  until `boot` has built it. An unrecognised flag value is a usage
  error, not a fallback — a typo that quietly served the workspace seam
  would look exactly like a server ignoring the flag.
- `client/serve.Instance` owns one session's runtime, broker, helper pool,
  MCP layer, gateway and composition-service supervisor, `plane:
  WorkspacePlane` (what the owner holds of the workspace half), and `lsp:
  Option(workspace_plane.LspPlane)` — the language-server manager's handle,
  the helper-lease counter and the servers' attribution operation, `None`
  with no configured server. `pool`, `executor`, `broker` and `lsp` stay
  populated from the local plane for the teardown paths and the tests that
  read them.
  Its `namespace` owns the 11 reclaimable service addresses and is retired
  after the services stop. `prompt` retains the exact assembled prompt;
  `helper_path` identifies the executable used by this session. Optional
  `rulescan` and `schedulescan` addresses exist only when their services
  are configured. `stops` belongs to the caller that opened
  the instance. `open_instance` and `close_instance` expose this assembly
  without a listener, token file, token directory or signal handler.
  Each open generates a fresh random SQLite writer-owner identity. This
  identity differs from the stable saved session ID: clean close removes
  the lease row and permits fence one to recur, but an expired connection
  must never match the replacement's owner-and-fence pair.
- `client/serve.{Resident, resident, resident_children, drain_resident}` — the
  projection of a published `Instance` that the daemon instantiates
  `daemon/manager` with, so it is both what the manager keeps in `Book.slots`
  for every admitted session and what `ResolveIncarnation` replies with on
  every websocket upgrade. Three fields: the hub `gateway` (all an attaching
  socket reads), the fatal `children` (read once by the assembly host that
  monitors them), and an `api.Drain` — the tree and session store a graceful
  drain reaches strands through. None of the three grows with the host's
  configuration, and none of them reaches `api.Runtime.effects`; the whole
  `Instance` stays in the assembly host's build, which does not retain it
  after publication. `drain_instance` is now `drain_resident` applied to the
  projection, so the embedded and daemon drains remain one path.
- `client/serve.Booted` adds `served`, `token_path` and `bind_host` to an
  `Instance`. `boot` retains the current single-session entry point while
  sharing the same assembly. Listener setup failure closes the completed
  instance. This is not yet daemon admission: partial-boot and owner-death
  custody remain unfinished, and `close_instance` still discards the runtime
  drain result instead of returning a reservation-release verdict.
- `client/host.{Stop, Host, adopt, retire, relay_sigterm}` — the root of
  the server's process tree. `adopt` runs a boot on a dedicated
  exit-trapping process so every link an `actor.start` forms lands there
  rather than on the caller, and hands the boot the `Host` it runs on;
  the first fatal death runs the teardown *first* — releasing the session
  lease — and reports `Faulted` afterwards, leaving the exit status to
  the entry point. `retire(host)` asks the host for the same teardown and
  returns when the host has exited, so the teardown runs once, on the
  host, however it was started; `serve.shutdown` is exactly that call.
  `relay_sigterm` puts the signal on the same subject, so one receive
  covers both ways the server stops.
- `client/serve.boot_with(settings, logger:)` (`@internal`, like `boot`;
  both start the legacy listener above) — `boot` with an injected
  `telemetry/log.Logger`, which is what `main` calls once it has
  installed the JSON handler. The logger is a capability, not a setting
  (§0.2): it is passed rather than parsed, and `boot` itself delegates
  here with `log.discard()` so an embedding test boots a whole server
  without a handler existing at all.
- `client/serve.{Settings, boot, shutdown, main}` — the server entry
  point (`gleam run -m client/serve`, `bin/loomd` via the erlang
  shipment): flags/env in, session + helper pool + broker + system
  prompt + runtime + service supervisor + websocket server up, one
  startup line out, and either `SIGTERM` or a fatal fault runs the same
  `shutdown` so the lease is released rather than left to its TTL.
  `client.main` delegates here for the shipment's entrypoint.
- `client/serve.Settings.demand` — the broker's enforcement contract.
  `main` selects `PlatformEnforcement` by default, which is strict on Linux
  and admits only ADR-006's three reported Darwin gaps. The
  `--full-enforcement` flag asks for Linux-equivalent containment on every
  platform; `--best-effort` explicitly accepts any honest degradation. The
  two flags are mutually exclusive.
- `client/serve.{helper_ladder, seed_ladder}` — the two lookup orders,
  taken as rungs rather than performed inline, because *order* is the
  whole of what they decide and a lookup against the host running a test
  cannot show an order. `helper_ladder` is `--helper`, the tree this
  server shipped in, `PATH`, `./bin`; `seed_ladder` is `--codemode-seed`,
  the workspace's own seed, the bundled one, and a named path for the
  refusal to point at when nothing answers. The workspace rung is
  `serve.usable_seed`, which admits a snapshot only after `seed.verify`
  accepts it; a local daemon and an executor (`executor_plane.seed_of`) both
  use it.
- `client/workspace_policy.{shell_path, base_policy, degraded, helper_probe_ms}` —
  the host facts the system prompt and the jail must agree on: the shell
  jailed commands run under, the *default* session base policy, and the
  one question the prompt has no other source for — whether a helper's
  hello advertises `degraded`, asked once at open by borrowing from the
  pool the session will use anyway.
- `client/serve.Settings.helper_pool_size` — how many `loom-exec`
  helpers may run at once, and therefore the real ceiling on how wide a
  parallel tool batch runs. `resolve` fills it from `LOOM_HELPER_POOL`
  or `exec.default_pool_size()` (schedulers online), never a literal, and
  clamps *both* to `[exec.min_pool_size, exec.max_pool_size]` = `[4, 16]`.
  Both ends are load-bearing: below two, code mode cannot run at all (a
  satellite holds one helper for the node while the program's capability
  calls ask for another), and above sixteen an operator's typo would ask
  the host for that many live bwrap jails. A batch wider than it waits for a slot
  inside `broker.clear_call` rather than coming back as a resource
  error. Distinct from the broker's pooled `max_outstanding`, which
  refuses amplification rather than describing what the host affords.
- `client/workspace_plane.start_effect_plane_in` — a session has one execution model,
  the executor service (issue #696). There is no lane setting: S3 deleted
  `ExecutorLane`, `Settings.executor_lane` and `LOOM_EXECUTOR_LANE`, so a
  session cannot be opted back into the broker's per-call relay. It builds
  the pool, then starts
  `executor.start` over closures on that pool (`custody`, `checkout`,
  `checkin`, `close_helpers`) and the session's `Logger`, which is where the
  service's `executor.settled` and `executor.closed` lines go, makes
  `executor.close(service, waiting: 5000)` the `Helpers` custody step (it
  drains executions and returns the pool's own verdict), unlinks pool and
  service together, and gives the broker `executor.dispatcher(service)` via
  `broker.start_dispatching`. `Instance.executor` carries the service and
  `instance_children` lists it as "the executor service", a fatal root: a
  replacement could not be reached by the closures already holding the old
  one. The boot-time `degraded` probe still borrows from the pool directly,
  before the broker serves anything. `start_effect_plane`, which the build
  plane, the check plane and the extension installer use, has no custody
  instance to publish into but runs the same model: it starts the pool, the
  executor service over it (`workspace_plane.start_service_lane`, with a
  discarded logger and no custody)
  and a `broker.start_dispatching` broker, and returns all three. The
  `BuildPlane` and `CheckPlane` hold the executor, and `stop_build_plane` and
  `stop_check_plane` close it with `executor.drain_ms` and
  `executor.helpers_ms`; a close that errs falls back to `exec.stop_pool`
  and reports nothing, so no native-exit verdict is invented. Production
  therefore has one execution model. `broker.start` is the same service
  over a pool's seams, for tests and `client/demo`; `broker/direct` is gone.
- `client/serve.Settings.base_policy` — the base every tool call is
  composed against, and the thing an escalation widens. A field rather
  than a `base_policy(workspace)` call inside `boot`, so a host may serve
  a narrower base and let approvals widen it per call; `main` fills it
  with `base_policy(workspace)`. Under the default nothing can park (see
  Invariants), which is what made the escalation plane unreachable from
  an end-to-end until `client/tui_e2e_test`.
- `client/serve.Settings.home` — the operator's home directory, where the
  global `AGENTS.md` is looked for and carried ahead of the workspace's
  files.
  `resolve` fills it from `HOME` and `None` records that `HOME` was
  unset. A field for the same reason `base_policy` is one: a boot that
  reached into the process environment for it would make every test that
  stands a server up read the developer's own `~/.agents/AGENTS.md`.

## Extensions

`client/extension/*` is the install *and dispatch* halves of the
extension design (`docs/design-notes/extension-architecture.md`,
"Hardening the install" and "Tool registration and dispatch"). Three
rulings shape it: an install fetches a **tree, not a git session**, so
there is no git client anywhere in the path; the tree it fetches is
**untrusted input read outside any jail**, so every reader here is
total; and every tool call is answered by a **jailed satellite**, so
nothing an extension ships ever runs in the harness VM.

Phase 3 changed the third of those from "one jailed execution per call"
to "one jailed satellite per session" (`protocol-change/012`, ADR-007
Decision 3). An extension's artifact is compiled once at install, so a
node boot per call was paying for nothing, and an extension could keep no
state at all between calls. `client/extension/hosts` now holds one
`codemode/satellite.Host` per installed extension for the life of the
session and sends each call to it as a `hook_call`. Holding a node open
widens nothing: the satellite host mints a token per invocation and
revokes it on the answer, so an extension may keep actors between calls
and may not reach a capability between them.

- `client/extension/source` — the grammar of what an operator may type.
  `Source` is `LocalPath | ArchiveUrl | GitHub`; `parse` refuses
  `git://`, `ssh://`, `git+ssh://`, the scp-style `git@host:path`,
  `file://` and `http://` by name, with a message that states the three
  accepted forms. `archive_url` derives codeload's
  `https://codeload.github.com/<owner>/<repo>/tar.gz/<rev>` (`HEAD` when
  no revision was named) and refuses a revision paired with an archive
  URL, because an archive URL already names exactly one tree. `host`
  extracts the lowercase host the fetch policy allows, refusing userinfo
  rather than stripping it.
- `client/extension/archive` — the total tar.gz reader, the local
  directory walker, and the tree digest. `extract` inflates through
  `client/internal/ffi_zlib` under `Caps.max_total_bytes`. Its Erlang adapter
  delegates inflation to the shared `host_zlib_ffi` primitive, abandoning
  the stream the moment it goes over, so a decompression bomb is never
  materialised; the ustar reader then admits only regular files,
  directories and pax headers, refusing links, devices, fifos and GNU
  long-name extensions by name. `from_directory` pushes a real directory
  through the same collector, additionally refuses a symlink (the root
  included — `path` is lstat'd before the walk) and a non-regular file,
  and skips a directory named exactly `.git` so that a working checkout
  reads as its export. `digest` is
  lowercase hex SHA-256 (via `tools/blob.ref_for`, the tree's one
  SHA-256) over a length-prefixed encoding of the sorted files, and is
  independent of `Tree.root` and `Tree.commit` — which is what lets an
  install record be re-verified against a tree staged anywhere.

The exact path subset, and why the space and the invisible formatting
code points are outside it, is stated in `archive`'s module doc.

The rest of the path is phase 1's own, and each module is one question:

- `client/extension/manifest` — the total `extension.toml` decoder.
  `Manifest` carries `[extension]`, the `[[tool]]` list (name,
  description, `prompt_snippet`, `parameters`, `entry`, `timeout_ms`),
  the `[[hook]]` list, and `[net]` with its `[[net.secret]]` bindings.
  Unknown keys are errors in *every* table, which is what refuses the
  `[client]` table the design note reserves for a later ruling without a
  special case for it. `tier` decodes `"jailed"` (`Jailed`) and
  `"profile"` (`Profile`, ADR-016 §3). Three rules need
  the tree beside the manifest, so `decode` takes a `Surroundings`: a
  tool's `parameters` must be a path under `schema/` that exists and
  parses as JSON, its `entry` must name a module `src/` ships, and a
  secret's `host` must be one of `[net].hosts`. A secret carries the
  *name* of an environment variable and never a value, the rule
  `api_key_env` set one layer out. `Manifest` also carries `lsp:
  List(profile.LspServer)` and `checks: List(Check)` (`Check(server,
  fixture, query: CheckQuery(Definition | References), symbol, path:
  Option(String), line: Option(Int), expect: List(Site(path, line)))`).
  **Invariant: the tiers declare disjoint tables, each refusing the
  other's by name.** A profile needs at least one `[lsp.<name>]`, decoded
  by `profile.decode_servers` so a profile means in a manifest what it
  means in `loom.toml`, and refuses `[[tool]]`, `[[hook]]` and `[net]`
  ("a profile extension runs no code; [[tool]] is not allowed"); a jailed
  manifest refuses `[lsp]` and `[[check]]` and still needs a `[[tool]]`.
  A check's `server` is one of the manifest's own, its `fixture`
  (default `fixture`) holds a file in `Surroundings.files`, `line` needs
  `path`, and `expect` is non-empty; every path is relative with no
  empty, `.` or `..` component. `declared_tier(text)` reads the tier
  alone, for the install to choose its path.
- `client/extension/record` — the install record, JSON with a total
  decoder, and the `Root` value that says where installs live.
  `root_for(home)` is `<home>/.loom/extensions`; the root is a value
  resolved from `Settings.home` (or `--home`) rather than an environment
  read inside the pipeline. The record stores the *terms* of the
  approval — the tree digest, the manifest hash, the allowlist, the net
  policy with secret names only, and (format 2) the `#(event, entry)`
  hooks — because recomputing them at load would mean an operator's yes
  silently followed the harness's current idea of the seam. A format-1
  record is refused rather than read with an empty hook list: it cannot
  say whether hooks were approved, and the honest answer is to ask.
  `readable(text)` is the door discovery uses, and it decodes the
  version *first* — the full decoder would otherwise reach a format-1
  file before the version check and report a missing `hooks` field when
  the fact an operator needs is the version skew. Format 3
  (`format_version`) adds `tier` and `lsp`, the approved profiles in full
  through `profile.encode_server` / `profile.server_decoder`; a format-2
  record (`legacy_format_version`) is still read, as `Jailed` with `lsp:
  []`, and every other format is refused naming "reads 2 or 3". A profile
  record's `allowlist`, `manifest_hash` and `artifact` are empty.
- `client/extension/install` — the pipeline, as six steps each returning
  a `Failure` naming its layer: `Fetch`, `Extract`, `Manifest`,
  `Vetting`, `Compile`, `Record`. The fetch and the jailed build are
  both injected (`Fetcher`, `Build`), so the module holds no HTTP client
  and no broker, and a test drives the whole thing with a fetcher that
  was never called. `run` reads the fetched tree's tier first
  (`manifest.declared_tier`) and takes one of two paths. **A profile
  install never calls the build seam and never vets**: it decodes the
  manifest against the fetched tree's text, prunes to `extension.toml`,
  root-level `README*`/`LICENSE*` files (a path with a `/` never matches,
  so `README-assets/` is pruned) and each check's fixture directory, refuses a
  kept non-UTF-8 file, and stages and records exactly as the jailed path
  does, with no artifact directory. The rest of this entry is the jailed
  path.
  **`installed_tree` runs first and everything after sees only what it
  kept.** A repository is not an installed extension — it has tests, a
  `.gitignore`, `.github/`, docs, Gleam's resolved `manifest.toml` and a
  `build/` directory — so `codemode/vet/package.installed_subset` prunes
  it to `src/**/*.gleam`, `schema/**`, `skills/**`, `extension.toml`,
  `gleam.toml`, `README*`, `LICENSE*` before the UTF-8 decode, the
  manifest, the vetting, the digest and `write_tree`. That ordering is
  what makes the recorded digest a claim about the *installed* tree, and
  it is why the UTF-8 refusal reaches only installed files: a screenshot
  under `docs/` is pruned, and one under `schema/` is refused.
  `entry_source(tools, hooks)` generates the `loom_satellite` module that
  imports each registration's entry module and calls
  `ext/runtime.serving(tools:, hooks:)` — a call that runs for the life
  of the satellite rather than serving once. A `[[tool]]`'s entry module
  must expose `pub fn run` (`entry_function`) and a `[[hook]]`'s must
  expose `pub fn on_event` (`hook_function`): two names rather than one
  because a module may serve both, and generated code that named them the
  same would not compile — in the worst place for a compile error, since
  nobody wrote the file. The aliases are positional and per distinct
  module, because two tools may share an entry module, a tool and a hook
  may too, and importing one twice is a compile error in generated code.
- `client/extension/installed` — `discover(root)` and `one(root, name)`,
  each returning `Ready` or `Refused`; `verified(root, name)` makes the
  same checks and answers `Verified(record, manifest, artifact, tree)`,
  the `archive.Tree` the digest was computed over, for a caller that uses
  the installed files (`check` writes its fixture from it). Five things are re-derived from
  disk and compared with the record: the tree digest, the artifact's
  content address (with `build.fingerprint_directory`, the function the
  build itself used), the manifest, the vetting, and the allowlist. After
  the manifest, the manifest's tier must equal the record's (so a record
  cannot talk a jailed tree out of its vetting), and a profile record then
  skips the vetting, the allowlist and the artifact and checks instead
  that the manifest's `lsp` equals the record's; a mismatch refuses "the
  manifest's language profiles no longer match the install record".
  `Ready.artifact` is `""` for a profile. `summarise` prints a profile as
  `lsp: go (.go), rust (.rs)`.
  **Nothing is pruned here**, and that is the point: the install already
  narrowed the repository to the extension's own tree and wrote exactly
  that, so what is under `<name>/src/` *is* the installed tree and a file
  dropped in afterwards must change the digest. Pruning again at load
  would forgive exactly the tampering the digest exists to catch. A
  refusal is a *value* rather than a shorter list, because an operator
  who installed something and sees nothing cannot tell "it is broken"
  from "I imagined it".
- `client/extension/cli` — `install`, `list`, `remove`, `verify`,
  `check`, the first subcommand surface in the tree. The verb is the first argument
  and the rest is the flat-recursion flag parse `client/serve` uses.
  `build_for` is the install's build seam over a started `BuildPlane`.
  `install` starts that plane **inside** the build seam, on the one call a
  jailed install makes, and stops it there on every path out, so a
  profile installs on a host with no code-mode toolchain or helper; a
  plane that will not start is a `compile:` refusal. `installed_lines`
  renders a success: tools and the jail's enforcement line for a jailed
  extension, `profile.approval_lines` per server for a profile. `check`
  is `client/extension/check.run` with the operator's demand
  (`--best-effort` as `install` spells it) and the daemon's places and
  environment; a failed check is an exit-1 error whose text is the whole
  report.
- `client/extension/check.{Setup, Run, Report, run, lines, failed, total,
  enforcement_line, release_wait_ms}` — `loom ext check` (ADR-016 §5).
  `run(root, name, setup)` refuses, before starting anything, an
  extension `installed.verified` refuses, a jailed one, and a profile
  with no `[[check]]`; then per `(server, fixture)` group it writes the
  fixture from the verified tree's bytes (never copied from disk, which
  would follow a link planted after install) to
  `<root>/.staging/check-<token>/work`, judges the scratch's real path
  (`host/bootstrap.canonical_directory`) against `/tmp` and
  `/private/tmp` and refuses either by name, starts `serve.start_check_plane` over it, prints the
  probe's `enforcement.Report` (`manager.probe_server`), starts a
  `manager` over the one approved server (roots via
  `workspace_policy.lsp_server_roots` and `Setup.places`, `toolchain: None`), runs
  `profile_check.run_all` through `manager.door`, and stops the manager,
  waits for its lease, aborts the operation, stops the plane and deletes
  the scratch on every path out. **Invariant: the profile proved is the
  install record's**, the one the operator approved, and the fixture is a
  copy, so a writable project never edits the digest-guarded tree.

Phase 3 added the hook bus, and it hangs off the same satellites the
tools reach:

- `client/extension/hooks` — two `weft/event_manager`s per session, one
  handler per installed extension that declares a `[[hook]]` on each, the
  handler's state its name, the events it declared and its `Invoker`.
  Two managers because a manager's mailbox is a queue: the four
  notify-only events are cast onto the notice manager and the three
  answering ones are `sync_notify`ed on the other, so a slow `usage`
  handler cannot spend the `tool_call` gate's fan-out budget and turn a
  second extension's block into an `Allow`. `subscribers(bus, on:
  Answering | Notifying)` is per manager for the same reason a drop is:
  `event_manager` removes a handler from the inside and offers no handle
  onto its twin.
  `Invoker = fn(String, String, MsgPackValue, Int) -> Result(MsgPackValue,
  HookFailure)` is the seam onto the persistent satellite host, injected
  so the bus is drivable with functions and so the host lands in one
  place; `HookFailure` is `Unhandled | Refused(reason) | Crashed(reason)
  | Deadline | Gone`, of which the last three cost a handler its place
  and the first two do not. The one implementation a session builds is
  `hosts.invoker(hosts, at:)`, so a hook event and a tool call reach the
  same node; `unwired()` — every call `Gone` — is now only what a test
  drives the bus with. Seven events fan out (`session_start`,
  `before_agent_start`, `tool_call`, `agent_end`, `agent_settled`,
  `before_compact`, `usage`), the three that need an answer through
  `sync_notify` plus a drained reply subject — on a weft-bounded worker, never on the caller, because
  `sync_notify` is a `call` and a `call` that is not answered in time
  panics its caller, and the callers are strand drivers sharing one
  answering manager. An unanswered fan-out is an empty list: no injection, and no
  block on a call the built-in clearance already cleared. `context` and
  `tool_result` are chained transforms and so are
  `fold_context`/`fold_tool_result` over the same ordered list, not bus
  events. `wire(effects, bus, session, clock)` composes the bus into a
  built `Effects` by *wrapping* seven slots, the pattern
  `notes.digest_hooks` and `agency.reaping_hooks` set. `injection` and
  `note_block` are the `<extension name=…>` fences a run-start injection
  and a compaction note are rendered in — the harness writes them, never
  the extension, for the reason `system_prompt.render_file` gives about
  instruction files. The module documentation is the normative table of
  all nine wire shapes; the extension's side of the same wire is
  `ext/hook`.
- `client/extension/hooks.{compaction_notes, usage}` — phase 4c's two
  events. `compaction_notes(bus, op, cue)` fans `before_compact` out and
  gathers every note in load order, rendered through `note_block` and
  bounded cumulatively by `context_growth_tokens`; a note that would
  overrun the allowance is dropped whole rather than truncated, because
  half a note says something its author did not. It rides on
  `effects.Hooks.compaction_note` and it is **not a veto** — the
  compaction is already decided when the event fires, which is the
  non-vetoing form of the `session_before_*` hooks the design note
  refused. `usage(bus, op, row)` is a plain `notify` on
  `effects.Hooks.usage`, carrying the ledger row's numbers and
  coordinates and never its `details`.

Phase 2 added the dispatch half and phase 3 the session's hosts, as
four modules — three pure or stateless, plus the one actor that owns
the nodes:

- `client/extension/policy` — pure. `egress_for(net, trust:)` turns the
  manifest's `[net]` table into `Egress`: `Reaches(egress.Policy)` or
  `ReachesNothing` for a manifest that named no table. `hosts`,
  `methods`, `max_response_bytes` and the `[[net.secret]]` bindings are
  the manifest's verbatim; `redirects` (`SameHost(2)`), `timeout_ms` and
  `trust` are this module's, because none of the three is something an
  extension author should be able to state about themselves.
  `ceilings(net)` is `requests_per_call` on `net.request` and nothing
  else — the `ext.call` ceiling went with the capability
  (`protocol-change/012`), and the tally is now reset per *invocation* by
  `satellite.Invoking`, which is what makes `requests_per_call` mean per
  call on a node that outlives the call. `denial(refusal)` sorts every `egress.Refusal` onto the
  side of `cap/net.map_error`'s split it belongs on — a request the
  policy would never have permitted carries a `NetDenied` code
  (`not_allowed`, or `network_off` for no `[net]` at all, or `policy`
  for the ceiling), and a permitted request that failed on the wire
  carries `net_failed`, which is `NetFailed`. Filing one on the wrong
  side is the difference between an author retrying and an author
  reinstalling.
- `client/extension/seam` — the router arm, msgpack in and msgpack out,
  holding no policy at all. `routing(extension, over: inner)` answers
  `net.request` (through `Egress.perform`, an injected function with the
  policy, the credential lookup and the refusal mapping closed over) and
  the two memory arms, `ext.remember` and `ext.recall` (through
  `Memory`'s two closures, with the durability behind them), and hands
  every other name down. `serviced_caps` is those three names; the
  `ext.call` arm with its `Call`/`call_value` shapes went with the
  capability. The memory arms check the *leaf* key they are sent —
  `checked_key`: non-empty, no `/`, at most `max_key_length` — and the
  value against `max_value_bytes`, and nothing more: which subtree a cell
  lands in is bound by `client/extension/dispatch` from the install
  record, so this module never learns an extension's name. `Ask`/`Answer` restate `cap/net`'s
  `Request`/`Response` rather than naming `broker/egress`'s, so a test
  drives the whole arm with a function and no socket. Every inbound field
  is decoded totally; a malformed request is refused by the *plan*, so it
  consumes no ordinal and no admission.
- `client/extension/memory` — the durable half of those two arms, and
  the same split `client/scheduleseam` fills for `tools/schedule`: the
  seam owns the wire, this owns the store. `Cell(extension:, key:)` and
  `key(cell)` are the one composition of `ext/<name>/<key>`, so the
  confinement is a line rather than a convention; `door(Wiring(runtime:))`
  borrows the live runtime through the Agency's holder
  (`for_session(agency_config)`, because the runtime does not exist until
  `api.open` has returned the registry these tools are in);
  `shut(reason)` is what a host with no session hands the dispatch, so
  the capability is routed and refuses with a sentence. A write is
  `put_reserved_fact` — blind, latest-wins, no compare-and-set — and a
  read is the plain `fact`, which never consulted the reservation. The
  value is parsed with `core/json.parse` on the way in and rendered on
  the way out, so a cell holds a document rather than a quoted string.
- `client/extension/hosts` — the session's satellites, held open and
  handed out. One supervised actor per session keeps at most one
  `satellite.Host` per installed extension, starts it lazily on that
  extension's first use, and stops every one of them when the session
  ends. `invoke` and `invoke_event` are the two entry points, over a
  `Hosts` seam closed over the actor's registered *name* rather than a
  subject (the `client/scratch.seam` pattern: the seam is built while the
  registry is assembled and the actor starts later, under a supervisor);
  `none()` is the seam a session with no registry hands out, refusing
  every invocation in band. `Coordinates` is where an invocation sits —
  `{op_id, step_id, strand, workspace, base_policy, demand, env}` — one
  record because a tool dispatch fills it from `tool.Ctx` and a hook fills
  it from the strand the event fired on, and a positional signature they
  both have to get right is one either can get wrong silently.
  `Extension` is the recipe: a name plus `start`/`invoking` *functions*,
  because a host is launched under the coordinates of whichever call was
  first and an invocation is judged under its own. `HookFailure`
  (`Unhandled | Refused | Crashed | Deadline | Gone`) is deliberately
  smaller than `satellite.InvokeError`: what a caller does depends on
  whether the extension answered, died mid-answer, ran out of time, or is
  not there any more. **The actor performs each invocation on its own
  timeline, so its mailbox is the queue** and a second caller waits rather
  than reading `Busy` — which makes it a session-wide serialiser rather
  than a per-extension one, a deliberate simplification whose only cost is
  two *different* extensions invoked from two strands at the same moment.
  A host the satellite lost is `Departed` for the rest of the session, and
  every later call on that extension is `Gone`.
  `invoker(hosts, at:)` is `invoke_event` curried into a
  `hooks.Invoker`, with `bus_failure` restating this module's
  `HookFailure` in the bus's; it is what makes a hook and a tool call
  land on the same node. It satisfies the bus's contract by
  construction rather than by care: the host arms the invocation's
  deadline as the state timeout of the `Answering` state it belongs to,
  and every step of `invoke` is a `Result`, so a wedged registry
  degrades to `Gone` where a `process.call` would have exited the strand
  driver. `client/serve` builds one such invoker per session, under
  coordinates it mints an operation for: the bus's `Invoker` carries
  none, because a hook fires on the harness's own timeline rather than
  inside a run whose `{op_id, step_id}` it could borrow, so a hook's
  reads are attributable to the session's hooks and never to whichever
  run was in flight.
- `client/extension/dispatch` — `tools(config, record, manifest,
  sources:, artifact:)` turns one `installed.Ready` into `tool.Tool`
  values (`prompt_snippet` from the manifest, schema read from the
  installed `schema/` file, `replay: tool.Never`, `execution_mode:
  tool.Exclusive` — neither declared by the manifest, because both are
  judgements about what the harness may do with a call), and `hosting`
  turns the *same* record and the *same* configuration into the
  `hosts.Extension` the registry launches from, in the same call, so a
  host and a tool cannot end up describing different extensions.
  `Config.hosts` is the registry seam. Each `run` builds this
  invocation's `coordinates(ctx)` and hands them to `hosts.invoke` with
  the model's arguments as JSON text in the `{args, strand}` envelope
  `ext/runtime` reads; the answer goes through `settle`, which now takes a
  `Result(MsgPackValue, hosts.HookFailure)` and is still public because it
  is the one part of a dispatch a test can hold still. **No work directory
  is prepared or removed per call**: a host's token file lives under
  `codemode.host_root(config, extension:)` and its socket under
  `codemode.host_socket_directory(config, extension:)`, both keyed on the
  extension because they outlive every call. The router is two layers now rather
  than three — `seam.routing` over `codemode.workspace_seam_for`'s bridge
  over `satellite.default_router` — and it, the ceilings and the clearance
  identity are all built per invocation. A call's wall budget is `within`,
  the manifest's `timeout_ms` clamped to the operator's `max_within_ms` —
  an extension tool is `Exclusive`, so the call holds the strand's
  exclusive slot for the whole of it, and an install is not a way to raise
  a host's ceiling. The *node's* own budget deadline is
  `host_lifetime_ms` (twelve hours): the backstop a runaway satellite dies
  against, far longer than a session and far shorter than forever, and
  nothing anybody tunes. There is no MCP arm: `cap/mcp` is on no seam, so
  an extension cannot name it. `Ctx.grants` are **not** composed onto an
  invocation — an extension runs at exactly what its install approved,
  where a `code_mode` call is the model's own program in this turn and
  does compose them.

**The credential path, stated once.** A `[[net.secret]]` names an
environment variable, a host and a header. The *name* travels into
`egress.Policy`; the value is read by `broker/egress` through the
`secrets` function `serve` injects (`env_text`, the same store
`api_key_env` reads), after the origin and the method are judged, and
goes straight on the matching hop. It is in no `Tool`, no `seam.Answer`,
no `egress.Refusal` (no variant has a field for one), no `node_env` and
no `env_allow`, and `policy.summary` counts bindings rather than naming
values. `client/extension_e2e_test` reads the `LaunchSpec` and taps every
frame in both directions and asserts the value appears in neither.

**Boot registration is in `serve.assemble`.** `extension_registrations`
reads `installed.discover(record.root_for(Settings.home))`, logs each
`Refused` under `extension.refused` and retains its bounded operator notice,
 logs `extension.unavailable` for a
`Ready` on a host with no toolchain — no `erl` means no satellite, and
registering tools that can only fail would put them in the provider's
cached byte prefix — and returns *both* halves of one discovery: the
`contributions.Contribution` per extension, appended after the built-ins,
and the `hosts.Extension` recipe the satellite registry launches from.
One pass rather than two, because deriving them separately is how a host
and a tool come to describe different extensions. A repeated name refuses
the boot in `contributions.registry`.

**The satellite registry follows the scratch store's two-name pattern.**
`assemble` mints `loom_ext_hosts` before the tool registry is built, hands
`extension_hosts.seam(name, margin_ms:)` to the dispatch configuration,
and adds `extension_hosts.supervised(name, extensions.hosting)` to the
*services* supervisor — that tier because a registry restart costs exactly
what a satellite crash costs, which extensions are already written to
meet: every host it held is `Gone` to its next caller, the tools stay
registered, and each lost node is reaped by the launcher's own janitor.
`extension_host_margin_ms` (30 s) is the slack a caller's wait has over
the invocation's own deadline, so a caller never reports a wedged registry
for an invocation that was merely being timed out properly.

**The TCB freeze is a test in this package.**
`client/test/client/extension/freeze_test.gleam` is #33's record in code:
the compile-time half walks the package graph (`packages/ext` names only
`cap`, `cap` only `core`, `core` none), the resolved `manifest.toml`,
`codemode/seed.default_vendored`, and every import in `packages/ext/src`
and `packages/cap/src`; the runtime half pins `policy.extension()` and
`policy.resident()` as exact sets and shows both disjoint from every
module the TCB packages ship, walked from the tree so a new module under
`storage/` is covered the day it lands. It lives here rather than in
`codemode` because only this package can see both the seams and the tree
without a new dependency. The loader (#32) is deferred;
`docs/review/extension-zone.md` says why and carries the measurement a
loader would inherit.

**The verb split lives in `client.gleam`, not `serve.main`.** The
installer needs the boot's own effect plane, so `extension/cli` imports
`client/serve`; putting the dispatch in `serve` would be an import cycle.
`client.gleam`'s module doc says so, so the next reader does not move it
back.

**`serve.start_effect_plane` and `serve.start_build_plane` are the boot's
own, factored out.** An install runs the same jailed, network-off `gleam
build` a code-mode program is built by, against the same seed, under the
same base policy, found by the same helper and seed ladders. Two
implementations would be two answers to "may this build run". The
`writable` and `workspace` arguments are separate questions and a boot
only ever asks them of one directory: the seed ladder looks in the
checkout, and the jail may write only where the build root is, which for
an install is under the extensions root. `state_root` is the third: the
daemon's credentials sit one directory above the extensions root and the
build plane masks them where the jail can build the mask.
`serve.start_check_plane` is the third caller's shape: the same helper
ladder and effect plane over `build_plane_policy(workspace, state_root)`,
with no toolchain discovered, for `loom ext check`; `lsp_places` and
`lsp_server_roots` are public so the check expands a profile's roots
exactly as a session does.

## Imported hooks

The Claude-compatible hook layer (issue #350) is six modules, one
question each, and one composition point in `serve`:

- `client/hookcompat` — the model both accepted formats decode into: the
  Claude settings JSON verbatim and the native `[[hooks.Event]]` TOML.
  Both parsers are total with worded errors; unknown handler *fields* are
  ignored (Claude ignores them), an unknown event or handler type is a
  refusal. Two entry points for the Claude shape, because the caller is
  the one who knows which document it located: `parse_claude` reads a
  **bare hooks object** (a plugin's `hooks/hooks.json`), and
  `parse_claude_settings` reads a **whole settings file**, descending its
  `hooks` key and returning an empty `Config` when there is none. Choosing
  between them by guessing at the absent key read `permissions` as an
  event name and refused the ordinary user settings file. `merge`
  concatenates in the caller's precedence order and never replaces;
  `to_toml` renders the native shape losslessly (no CLI exposes it yet);
  `hash` digests the model canonically for the trust record and ignores
  the `Source` it was read from; `notes` reports unsupported kinds and
  no-moment events at load time rather than loading them silently.
- `client/hookrunner` — one imported command hook as one jailed
  process through `Context.clear_call`, a `clear_call.ClearCall` (the same
  seam `worktree_diff.Wiring.clear_call` uses; `WorkspacePlane.clear_call` is
  its source, and `client/clear_call` defines the type because `workspace_plane`
  imports `worktree_diff`): `sh -c` shell form or `args` exec form, the event JSON on stdin
  closed after, the handler's `timeout` seconds as the wall limit and
  the budget deadline, a timed-out run reporting `WallCancelled` with no
  output for the caller to read a decision out of. `Outcome.capture`
  (`Whole | Clipped`) is the same story for the output cap: a stream cut
  at the cap is blanked exactly as a cancelled one is, so a half-written
  object cannot classify as a clean decision. The environment is the
  session's, composed by `serve.hook_environment`; the cwd is
  the workspace, and the jail is the session's base policy — never a
  grant the hook could widen. **The requirement is the keys of that
  environment under `RefuseNarrowed`**, so every name it carries has to
  be on the session base's allowlist or the whole call is refused before
  a process exists; `workspace_policy.allowing_imported_hook_env` is what grants
  `CLAUDE_PROJECT_DIR` there, beside `allowing_tool_tmpdir`'s `TMPDIR`.
  Nothing rewrites the command string: `Context.env` carries `HOME` and
  the shell expands `~` against it, so the substitution
  `serve.hook_environment` makes is the whole of the tilde story. `HOME`
  is deliberately not a field of `Context` — `call_spec` derives the
  `env_allow` requirement from the keys of `env`, and a second copy
  could disagree with the one the process actually runs with.
- `client/serve.hook_environment(List(#(String, String)),
  Option(String), String)` — the environment one imported hook runs
  under: the session's, with `HOME` replaced by the operator's home when
  there is one, plus `CLAUDE_PROJECT_DIR` naming the workspace. A jailed
  *tool* keeps the workspace-local `tool_home_directory` so what a
  toolchain writes to `$HOME` stays off the operator's tree; a hook
  cannot, because an imported collection names scripts at
  `~/.claude/hooks/...`. `None` — a daemon started with `HOME` unset —
  leaves the jail home standing.
- `client/hookdecisions` — a finished outcome read back as the decision
  the pinned contract (`docs/design-notes/claude-hooks-contract.md`)
  specifies, per event: exit 2's block, the `hookSpecificOutput` field
  set guarded by its `hookEventName`, plain-stdout context on the four
  context-carrying events, and the 10,000-character cap.
- `client/hookwire` — the event boundary: the matcher classification
  (exact lists versus unanchored regex by the contract's character
  rule), the payload's common fields, the Loom↔Claude tool-name mapping
  (`bash`→`Bash`, `fs_write`→`Write`, …) applied to matching only, and
  the verdict combination rules — first deny wins, a rewrite survives
  only when nothing harder landed. `matching_handlers` keeps only
  `Command` handlers, which is what makes "parsed, not run" structural
  for the other four kinds rather than a promise each gate has to keep.
- `client/hookserve` — source loading with per-source trust (`client/hooktrust`)
  and the composed gates: `tool_gate` at the clearance, `tool_feedback` at
  the result fold, `session_context` at run start, `compaction_note` at
  the summarizer, `stop_gate` at the run-end boundary. `Located.shape`
  (`ClaudeSettings | ClaudeHooks | LoomToml`) is what picks the parser.
  `Serving` carries the merged configuration **only inside `wiring`** —
  a second copy diverged from it and every gate matched nothing — plus
  `skipped: List(Skipped)` (path and the reason, so the boot log can
  say which of "unreadable", "will not parse" and "not trusted" it was)
  and `notes` for `hookcompat.notes`' findings. `wire` wraps a session's
  `Effects` the way the native extension bus's `wire` does, so both
  layers coexist; one small `weft/actor` holds both pieces of state the
  wrapped slots need — the Stop gate's per-operation continuation tally
  and the `FirstRun | LaterRun` flag that keeps `SessionStart` to once
  per composed `Effects` — because those slots are plain functions that
  can keep no state of their own. The Stop gate is asked only when
  `built.run_end` placed nothing, which is why that `case` is nested:
  Gleam evaluates both subjects of a two-subject `case` before matching.
  The composed `clear` slot takes the wrapped `clear` **function**, not
  its answer, because a `PreToolUse` `Rewrite` has to re-enter it: every
  upstream gate answered about the arguments the model sent, so
  `recleared` puts the replacement back through the harness's clearance
  and returns that second clearance's whole answer, `effective_arguments`
  included: a wrapping layer that normalizes or fills a default hands
  back arguments other than the ones it was asked about, and returning
  the hook's own literal would have kept that layer's work on the first
  pass and dropped it on the second. The hooks are not asked a second
  time — a gate that could rewrite the input of its own next ask has no
  fixed point. The messages the gates place carry the placing event's
  own name (`hook_message`), so a `SessionStart` injection reads as one
  rather than as a stop that never happened.
- `client/hooktrust` — the recorded, hash-pinned trust a non-managed
  source needs before it runs: one JSON record per source under
  `<home>/hooktrust`, so a changed file re-enters review. The operator's
  user-level settings are trusted on **first** sight and re-enter review
  once their hooks change; a project, local or plugin source asks first,
  and nothing in the tree can answer yet — `loom hooks trust` is
  follow-up work, so those sources stay skipped. A server with no home
  has nowhere to keep a record and therefore trusts no imported source.
  The pin covers the declaration, not the scripts the commands name.

`serve.with_imported_hooks` is the one composition point, called after
`with_extension_hooks` so an imported hook's verdict lands after the
native bus's and the harness's own clearance — one authority story.
A session with no imported sources composes nothing. The parity
matrix is `docs/architecture/hooks-compat.md`, whose "What is verified
where" says which layer each claim is tested at; the fixtures are
`docs/fixtures/hooks-compat/`. `hookserve_e2e_test` is the acceptance
case: a real `serve.open_instance` under a temporary `Settings.home`,
an unedited user-level collection, and all four composed events firing
across one operation a `Stop` block holds open.

## Relationships

The `sqlight` module is supplied by the `sqlight_loom` Hex package, whose
`esqlite_loom` dependency carries the native query-retirement repair.
The module API is unchanged; the upstream packages must not coexist with
these forks because they define the same modules.

- **Depends on**: `host` (shared daemon OS bootstrap and WebSocket transport),
  `core` (json, codec, entries, messages), `session`,
  `runtime` (`api`, `effects`, `escalation`, `supervisor`, `writer`),
  `harness` (the provider-routing core `wiring` builds on; no `client`
  dependency),
  `events` (the bus as a hint source), `storage` (catch-up scans),
  `machine` (`acceptance`, `queue`, `codec` — structural preparation and
  typed durable state), `broker` (`policy.Grant`,
  `escalation` vocabulary), `provider` (`stream.Delta` for the tap),
  `prompt` (the system pack, its decoder and renderer),
  `codemode` (the vetting policy, the hermetic compile service, the
  production builder and launcher, and the satellite host — the pipeline
  `client/codemode` fills the `tools/codemode` seam with),
  `mcp` (the JSON-RPC codecs, the stdio client actor, the façade
  generator and the value interchange `client/mcp` wires into code mode),
  `telemetry` (the JSON handler this entry point installs, and the
  logger it injects into `api.Options`),
  `mist` + `gleam_http` (the websocket transport), `simplifile` (the
  token file, the pack file, and the session's instruction files),
  `weft` (the bounded concurrent run `client/mcp.start` fans server
  bring-up out over, native subscription witnessed tasks and custody ledgers,
  and per-profile lock polling), `gleam_crypto` (PKCE entropy and constant-time
  state/nonce comparisons), and `gose` (maintained JWT/JWK signature and claim
  validation).
- The spec DAG (§0.1) writes `L → A,C,E,K`. The `B`, `D`, `F`, and `G`
  edges are real and load-bearing — catch-up scans storage directly,
  compaction and navigation build `machine/acceptance` plans, the delta
  tap types against `provider/stream`, and grants are broker policy
  values — and are worth knowing about rather than papering over. The
  wiring promotion added `tools` (the registry and per-call `Ctx`);
  `client/serve` added `argv` (flags); `client/catalog` added `tom`
  (the pure-Gleam TOML parser behind `--config`); `client/system_prompt`
  added `prompt`, whose purity is why the I/O had to live on this side;
  `client/schedule` added `gleam_time` as a direct dependency — already
  resolved transitively through `tom`, and its total
  `gleam/time/timestamp.parse_rfc3339` is what a one-shot schedule's
  `at` field parses with, rather than a second RFC3339 parser or TOML's
  own bare datetime literal.
- **Depended on by**: `conformance`, whose wiring and e2e suites import
  `client/wiring` (legal — T depends on all). `packages/tui` is its
  native client, coupled only through the protocol and the golden fixtures.
- **`client/internal/timebase`** is the one non-FFI module under
  `internal/`: it adapts a `core/clock.Clock` and a seam's injected `rest`
  into the `weft/poll.Clock` the two foreground waits run on
  (`escalate.park`, `agency.wait_loop`). Its module doc carries the ruling
  a reader will otherwise re-derive — the successor clock `clock.read`
  hands back is discarded, because `from_function` returns itself and
  re-calls the injected function on every read, and `clock.stepping`
  cannot serve a loop that holds one clock value across many reads. A wait
  built on a clock whose `now` does not move never expires; every fixture
  in this tree that drives one of these waits is a `from_function` over a
  counter actor for that reason.
- **FFI**: `client/internal/ffi_os` over `client_ffi.erl`, serve-only:
  wall clock, unique entropy, `PATH` lookup, `code:root_dir/0` and the
  running ERTS version (the anchor `client/install` builds every
  in-tree path from), `os:type`/machine
  architecture for the prompt's platform line, the SIGTERM relay,
  `sys:terminate/3` for stopping the service supervisor the way OTP
  stops one, and the documented exit-code halt. Test-side, `client_test_ffi.erl` is a
  minimal websocket probe for the boot smoke.
- **Native subscription effects** reuse `host/bootstrap` private bounded
  reads, atomic writes and kernel launch locks, `provider/http` native HTTP
  ownership, and `client/daemon/listener`'s parked Mist listener. No custom
  subscription FFI or authentication helper is needed by `client/codex`.
  The pinned Weft revision starts cancelling adopted owners when a worker
  exits unreported, which the transport's custody tests rely on.

## Traffic

- `serve` injects `codex_transport.transport_with_timeout(request_timeout_ms + 30_000)` into assembled catalogue
  gateways. `gateway.CodexTransport.prepare_streaming` requests a parked
  `http.PreparedRequest`; the gateway publishes its owner before `begin`.
  Inside that operation, `profile.auth(profile, ledger)` acquires the durable
  credential lock, obtains an authorized bearer, and releases the lock before
  the fixed public `/v1/responses` request is prepared. The transport adopts the
  prepared native HTTP owner into the same ledger before starting it.
  `http.ResponseStatus`, `ResponseChunk`, and `ResponseEnd` reach the existing
  provider stream pump. A fixed local authentication refusal becomes a
  redacted 401 response; no saved token or account subject enters those events.
- `codex/transport.command` runs `profile.execute` with
  `codex/profile_control.Command` and a `Subject(ControlEvent)`. Browser login adopts
  `daemon/listener.Listener`, opens ephemeral literal loopback, and emits
  `LoginInstructions` only after the bound port is known. The attempt worker
  checks each request's Host against that actual authority before issuing the
  private redirect or consuming the state-checked callback. The ten-minute
  browser budget is absolute. The issued client registration is saved with the
  grant only after the code exchange and identity verification succeed, and
  that save precedes `LoginComplete`.
  Model discovery decodes the subscription endpoint's `models[].slug` and
  `visibility` fields, validates the whole bounded catalogue, and projects only
  listed identifiers in server order. Model instructions and unknown metadata
  never enter the operator event; the Platform API's `data[].id` is not this
  endpoint's subscription response.
  `Models` calls authenticated public `/v1/models`, bounds its body, and emits
  only validated IDs through `ModelCatalogue`.
- `Logout` attempts refresh-token revocation, clears the grant locally, and
  retains issued client, host and verified subject. An unconfirmed upstream
  revocation produces `LogoutRevocationUnconfirmed` rather than retaining local
  tokens. It does not retract a request already admitted to HTTP. Temporary
  refresh failures preserve the durable grant; terminal refresh failure clears
  tokens while preserving registration. Each later operation rereads disk.

- `protocol.ListSkills(offset)` is a subscribed read available to observers.
  `SkillsSnapshot(board)` returns bounded consecutive metadata rows with a next
  cursor. Explicit slash text still uses existing prompt/content/steer/follow-up
  commands. Expansion precedes held-input custody, so later file changes and
  queue draining cannot replace the captured instructions or original author.

- **Actor messages**: `gateway.Message` — `Attach(sink, reply)` (a call,
  returning the connection id), `Detach(connection)`,
  `FromClient(connection, text)`, `CommitHint`, `BusHint(published)`, and
  `ProviderDelta(operation, generation, delta)` and
  `ProviderEnded(operation, generation)` (casts). Senders: `client/server`'s
  socket handlers, `commit_forwarder` (from `runtime/writer.Event`),
  `events/bus` subscriptions, and `tap_provider`'s wrapper. The hub's bus
  subscription is keyed by the session's **canonical id**
  (`bus.key(of: api.session_id(runtime))`), never by the caller-supplied
  display name (`protocol-change/008`). Under network delivery the hub
  joins the `Outputs` topic alone and turns each `ToolOutput` into a
  pushed `tool_output` frame without pulling, and each `BlockSummary` into
  a pushed `block_summary` frame the same way (protocol 050); every other
  `BusHint` is a pull. The host fixture joins every topic.
- `blocksummary.Message` (opaque) — `Streamed(operation, generation,
  chunk)` and `StreamEnded(generation)` (casts from the provider relay's
  observer process, per reasoning fragment and per stream end),
  `Committed(seqs)` (mapped from the `writer.Event` the writer sends to
  the machine's own commits address) and `Relayed(flight, pulled)` (a
  request's relay, on its per-flight sink). A lost cast costs one live
  summary, which the stream's next growth offers again; a lost hint is
  covered by the next hint's scan from the high-water.
- `gateway.DrainHeld(flushed, reply)` fences mutations, returns held items,
  queues each transport's flush marker, and replies with the acknowledgement
  count. `daemon/session_socket.Flush` follows `Push` from the same gateway
  sender and acknowledges completed socket writes. The drain task receives
  these acknowledgements outside the gateway, within its remaining budget;
  a socket can still finish a request against that gateway while flushing.
- `advisor.Message` — `PrimaryRunEnded(operation)` and
  `AdvisorRunEnded(operation)` (casts, from the wrapped `run_end` slot on
  the strand driver's own process), `PrimaryStepped(operation)` (a cast,
  from the wrapped `usage` slot on the same process, one per committed
  provider request of the primary's), `Judge(strand, verdict, reply)` (a
  call, from the `advise` tool's effect process, bounded at
  `judge_timeout_ms`), `TakePending(operation:, reply:)` (a call, from the
  wrapped `run_start` slot, bounded at `pending_timeout_ms`) and
  `TakeAtRunEnd(deadline:, reply:)` (a call, from the wrapped `run_end`
  slot, the same bound, carrying that bound as a wall-clock instant so a
  request served after the hook gave up answers with nothing rather than
  spending the turn into an ended run). `TakePending` carries the operation being opened because
  the actor reads it as well as answering: a run start whose operation is
  not the one this actor itself last woke is where this operator turn's
  one unsolicited-delivery budget is handed back. `TakeAtRunEnd` carries
  no operation, because it decides nothing from one — the hook has
  already established whose run is ending, and it is where that budget is
  *spent* rather than renewed, and only once per turn: a second ask
  inside the same turn answers with no nudges without touching the guard.
  All three calls go through a monitored send-and-select rather than
  `process.call`, so an absent or wedged actor degrades to no nudges and
  an in-band refusal instead of killing a strand driver or a live tool
  effect. All three notifications are casts on purpose: a driver that
  waited on a branch scan and a provider round trip would stop serving
  `Nudge`, `RequestAbort` and `PollTick` for the length of a review. A
  lost step cast costs a threshold reached one step later, never one not
  reached.
- `glance.Message` (opaque) — `Stepped(operation, context)` (a cast, from
  the wrapped `usage` slot on every strand driver's own process, one per
  committed provider response), `Wake` (the machine's own named timeout)
  and `Relayed(strand, pulled)` (a request's relay, on the per-request
  sink the machine selects while that flight is booked: the task's
  `PulledOutcome`, then `AllDelivered` or `RunLost`). The step is a cast
  because a strand's run must never wait on a label. A lost cast costs one
  refresh, which the strand's next step offers again.
- `history.Message` — `Pull` (a cast: a commit landed, go sync),
  `Synchronize(reply)` (a call, for a test or an operator), `Query(text,
  limit, scope, reply)` (a call, from the tool seam), and `Stop`.
  Senders: `commit_pull`, the writer's *second* subscriber, which is what
  makes recall a commit-driven projection rather than a scheduled sweep;
  and `client/history.seam`, from a live tool call's own effect process.
  Both reach the holder by name, and both degrade an absent or wedged
  holder to an in-band refusal rather than to a dead caller.
- **Commits**: the hub commits nothing of its own except through the
  session's one writer. Commands map onto `runtime/api`
  (text or ordered-content prompt/steer/follow-up/abort, escalation approve/deny, strand
  creation, compaction and navigation). `api.compact` and `api.navigate`
  build the `machine/acceptance` plans and commit through `runtime/writer`,
  sharing admission with every other runtime caller. Nothing bypasses the writer. An absent runtime writer is a typed
  `api.RuntimeUnavailable`, rendered as a retryable `conflict` by the gateway;
  the rule and schedule scanners hold the attempted admission for a later
  scan. This is distinct from a lost reply, whose commit may already exist.
- **Registers**: reads `strand.*` (configuration, leaf, state, last
  result) and `op.meta`/`op.state` through the session's typed accessors
  to build snapshots and detect terminals; reads the runtime's escalation
  records under `fact.custom`'s reserved `escalation/` prefix, and the
  assembled system prompt and its enforcement identity under the reserved
  `prompt/` prefix — read off the session store directly before `api.open`,
  written back through `api.put_reserved_fact` after it. The rule scanner
  owns the reserved
  `rule/` prefix: `rule/fired/<strand>/<name>` write-once marks, committed
  with the injection they authorize, and `rule/cursor/<strand>`
  checkpoints, written lazily. Every one of the scanner's *reads* goes
  straight to the session store, never through the writer's mailbox, so
  a scan can never sit in front of a settlement; the fire itself is an
  ordinary queue admission through the writer, on the scanner's own
  process. Protocol `fork` and `create_strand` seed idle strands through
  `api.create_idle_strand`, whose CAS-guarded commit writes `strand.config`,
  `strand.leaf` and `strand.state` without admitting a task brief.
- **Search index**: `client/history` writes only to the repository's own
  `loom-search.db`, beside the session file and never inside it, through
  `events/search.sync`. Index rows and the advanced cursor commit in one
  transaction, so a crash mid-batch re-runs the batch into the same
  state; a lost poke costs latency and never a row.
- **Memory**: the boot's own probe still opens nothing — it reads the
  store's header lease-free (`storage/sqlite.generation`), and an absent
  store is the ordinary state of a repository that has never remembered
  anything. The *server* writes the store only through the `remember` seam
  (one open per call under the short `lease_ttl_ms`, refused in band while
  another call holds the lease). Each run reads `loom-memory.notes` at **run
  start** through `memory.notes_hooks`, which takes a thunk rather than
  bytes: a `remember` call in any session rewrites the file, and a copy
  captured at boot would hold every session one note behind. Memory
  therefore lands on *run* boundaries rather than session boundaries, which
  costs the same rolling tail write it always did — the injection rides
  messages, never the pinned head — and nothing can touch a run already
  open. A session open also rebuilds the sidecar under the same writer lease
  (`serve.refresh_notes_index`, `memory.rebuild_notes_index`), so an old
  snapshot cannot overwrite a concurrent note's index. A held lease leaves
  the previous index in place; a refusal or failure logs
  `memory.notes_index_unrefreshed` and never fails the open, and
  `inject = "off"` skips it.
- **Wire**: JSON text frames over websocket. The envelope `seq` **is the
  storage seq** of the write that produced the event, so the durable
  stream needs no side index and `catch_up` rebuilds it with
  `scan_entries` / `scan_usage` plus register reads.

- The `conformance/simulation/daemon` harness and scenario runners are
  sanctioned callers of `@internal` `daemon/root` and `daemon/manager`
  operations. They drive startup, lifecycle, authority and domain retirement
  through the real registry; a rename here must update those callers.

## Invariants

- Markdown skills are assembled from the daemon's configured home, not a
  terminal's filesystem. Metadata reads never disclose bodies. Automatic tool
  dispatch honors `disable-model-invocation`, while slash invocation honors
  `user-invocable`; neither path changes broker policy. Existing sessions retain
  their configured active tool names, including deliberate deactivations.

- **The advisor actor is the only writer of `advisor/feed/cursor` and
  `advisor/guard`.** Both are `fact.custom` cells under
  `api.advisor_fact_prefix`, a reserved corner of the namespace: the
  ordinary `put_fact` refuses the prefix and `facts` hides it, so the
  actor writes through `put_reserved_fact` and reads back with the plain
  `fact`. Forging either therefore takes two independent failures rather
  than one, because the fact write a model reaches is the Agency
  blackboard and that composes every key from `agent/` and the calling
  strand's own name. The cursor is the cell that matters: a large integer
  written under it would move the reviewer past everything the primary
  will ever append, and the symptom would be a quiet advisor rather than
  an error anybody sees. The cursor advances only
  after a feed has been committed onto the advisor's branch, or when a
  scan found entries that all rendered to nothing — a stretch of custom
  rows would otherwise be rescanned and re-skipped at every run end
  forever. A feed that fails to send leaves the cursor alone, so the next
  run end offers the same stretch again.
- **Backpressure is coalescing, and the advisor's own run end is exempt.**
  A primary run end whose advisor already has a run open sends nothing and
  leaves the cursor, so the stretch it has not seen arrives later in one
  larger slice rather than in a queue of small ones. `AdvisorRunEnded` does
  not make that check: the driver resolves `run_end` before the run closes,
  so the advisor still reads as busy at exactly the moment its review
  finishes, and a catch-up that yielded to that would never catch up on
  anything. What gates it instead is a debt: a coalesced feed sets
  `Memory.owed`, and a review end with nothing owed sends nothing. Without
  the debt a review end would send any delta past the cursor, and since
  the primary appends throughout its own run it would find something,
  feed it and be asked again whether or not anybody wanted a mid-run
  review. The debt lives in the actor's heap, not in a cell: a restart
  that forgets one delays a review to the primary's next run end.
- **The step threshold is a floor, and the loop above is what makes it
  one.** A feed owed part-way through a run while the advisor is reading
  is coalesced and owed like any other, so the review end pays it and the
  cadence settles at one review per review duration rather than one per
  `feed_every_steps`. That is deliberate — it is what bounds staleness
  when the reviewer is the slower model, which is the documented pairing —
  and it is the feature's real cost. `feed_every_steps = 0` is the way
  back to the run-end-only cadence. The count restarts whenever a slice is
  *offered*, coalesced ones included, so a run end always resets it and a
  short run cannot inherit a long one's count.
- **The strand driver never waits on a review.** The advisor's `run_end`
  and `usage` hooks cast and return the inner answer; nothing about a feed
  — the branch scan, the render, the send, the durable writes — runs on the
  driver. The one bounded wait is `run_start`'s nudge drain, because the
  nudges have to be in the message list that slot returns, and a slow or
  absent actor yields no nudges rather than a stalled run.
- **`advise` is registered for the session and granted to one strand.**
  The tool registry is per session, so the definition exists once; the
  primary's `active_tool_names` withholds it and
  `advisor.ensure_strand` adds it to the advisor's. The seam refuses a
  call by the caller's durable strand name in any case, so a registration
  mistake is a refusal rather than a second operator. A host that
  deactivated `advise` seeds no advisor strand at all: `ensure_strand`
  refuses by name rather than leaving a strand with a driver, a model and
  nothing it can say.
- **A linked git worktree widens the session base to its git directories.**
  `workspace_policy.widening_linked_worktree` reads `<workspace>/.git`; when it is a
  `gitdir:` file, the named directory and the main repository's `.git`
  its `commondir` points at join `writable_roots`, because a jailed
  `git commit` must write the index lock and objects there and both sit
  outside the workspace. It is the trust a primary checkout's `.git`
  already has. A primary checkout, a non-repository, or an unreadable
  `.git` file leaves the base untouched.
- **A jailed child's environment reserves five names per session.**
  `workspace_policy.session_environment` gives every tool shell, satellite and hook
  host the same `PATH`. The bundled toolchain stays first, followed by the
  explicit additions and host PATH, so arbitrary installations are discoverable
  without naming language-manager directories. Lookup does not widen filesystem
  reads. The other server-owned names are
  `HOME` (`<workspace>/.codemode/home`, so what a toolchain writes to its home — macOS makes a
  `Library/Caches` — stays out of the operator's tree) and `TMPDIR`
  (`<workspace>/.codemode/tmp`, a writable fallback). `LOOM_SCRATCH_DIR`
  starts empty so call requirements include the name; the helper replaces
  it with the execution's actual scratch path or removes it when none exists.
  The session base grants both temporary-directory names, because the policy
  meet keeps only names both sides allow. Compiler-owned `TMPDIR` values
  remain unchanged.
- **Git receives identity defaults, not the operator's full configuration.**
  Before runtime admission, `git_identity.prepare` queries configured global
  `user.name` and `user.email` through a read-only broker call in the workspace.
  Git resolves conditional includes; inaccessible or malformed configuration
  produces a warning and empty defaults. The helper's fixed publication mode
  writes `<workspace>/.codemode/home/gitconfig` through directory descriptors
  anchored to the original write grant. It quotes the two accepted keys with
  Git's configuration grammar and creates no unrelated host mountpoints.
  `GIT_CONFIG_GLOBAL` selects that file, which always sets `user.useConfigOnly`.
  Repository and worktree identity overrides retain normal precedence, and
  cherry-picks preserve their original author. No credentials or hooks are
  copied. A write refusal aborts assembly; host code never follows a planted
  tool-home symlink to publish this file. Imported operator hooks keep their
  original HOME and ordinary global Git configuration.
- **Repository observations clear through `worktree_diff.Wiring.clear_call`,
  not a broker.** `git_identity` and the diff, baseline and peer observation
  start Git by calling it and use the returned `RunningCall`'s `stdin` and
  `cancel`; `workspace_plane.worktree_wiring` takes the plane's `clear_call`.
- **Jailed Git calls use the host-resolved binary, never the Xcode shim.**
  `serve` fills `worktree_diff.Wiring.git` once per assembly from
  `host_git.program`, and both `git_identity` and `worktree_diff` name it in
  `argv[0]`. On macOS `/usr/bin/git` is a shim that runs `xcrun`, and a miss
  in `xcrun`'s per-user cache (keyed partly on HOME) rewrites the whole cache
  file. That rewrite runs under the call's one-megabyte `fsize_bytes` limit;
  once the cache exceeds a megabyte it is killed by `SIGXFSZ` (exit 153)
  before Git starts. `host_git` therefore asks `/usr/bin/xcrun --find git`
  on the host, outside every jail, only when the Git on `PATH` is exactly
  `/usr/bin/git` on Darwin, and keeps the found path if `xcrun` fails. Linux
  and a non-shim Git are unchanged. Under `WorkspaceReads` on macOS the
  Seatbelt system view grants `/Library` but not `/Applications`, so an
  Xcode.app toolchain's Git is unreadable there; it was already unreachable
  through the shim, which execs the same binary.
- **The blob store lives in the daemon's state, not the workspace.**
  Content-addressed artifacts (oversized tool output, `report.emit`, job
  spill) used to be `<workspace>/.blobs`, protected from every jail. On
  macOS Seatbelt renders `protected` as unreachable, so once an artifact
  existed a model's `ls -la` in the workspace exited 1 (`ls: .blobs:
  Operation not permitted`) and `git status` warned; Linux masked it with an
  empty tmpfs and left a mount point in the checkout. `serve.session_blob_root`
  now answers `blobs/` beside the session's domain files:
  `<state root>/workspaces/<sha256 of the canonical workspace path>/blobs`
  for a workspace-private domain (one store per workspace, so no other
  workspace resolves its ids), `<state root>/domains/sessions/<id>/blobs`
  for a session-only domain, and `<session dir>/blobs` for a standalone host
  with no domain. The state-root masks `workspaces/` and `domains/` already
  keep every jail out, so `base_policy` carries no `protected` entry and the
  workspace holds no harness directory but `.codemode`. A standalone host
  has no state root, so `protecting_standalone_blobs` protects the store
  unconditionally (`workspace_policy.protecting_blobs`), like the index
  database, since `prepare_directories` creates it before any jail runs. The
  root is an input to the workspace half, not something the plane derives:
  `serve.assemble_in` computes it once, `serve.workspace_spec` puts it in
  `WorkspaceSpec.blob_root` (with the standalone protection already applied to
  the spec's base policy), and `workspace_plane` hands the one string to the
  tool context, the code-mode `into_blobs` and the jobs spill. The census
  carries it back as `Census.blob_root`, which is how an owner whose workspace
  is on an executor learns where that machine keeps the store. `tools/fs` treats `Ctx.blob_root` as a readable root for its
  authorization, because the store is outside the workspace and `fs_read`
  opens refs by path under `read_scope = "workspace"`; writing it is not
  granted. `client/blobs.adopt_legacy` runs in `serve.assemble_in` right after
  `workspace_plane.prepare` has made the store, for a local workspace only: it
  copies each `sha256-<64 hex>` file from a workspace's old `.blobs` into the
  new store after checking that the bytes hash to the name, skips (and logs)
  one that does not, a link, a non-file or one over 256 MiB, stops after 5 s
  and continues at the next start, and never deletes anything. It refuses a
  `.blobs` that is itself a link (`link_info`, not `is_directory`), which a
  jail could point at another workspace's store, and remembers lasting
  refusals in `.legacy-rejected` in the new store so planted garbage is not
  re-hashed at every start. The old
  directory is an ordinary directory afterwards, and nothing reads it:
  `worktree_diff` still excludes it from the untracked listing.
- **A jailed Go tool's caches live outside the checkout, per workspace.**
  `client/gocache` locates `<cache>/loom/workspace/<sha256 of the
  workspace path>` (`<cache>` as `lsp_places` resolves it) and
  `workspace_policy.session_environment` points `GOCACHE`, `GOMODCACHE` and
  `GOLANGCI_LINT_CACHE` beneath it; they used to land under the tool
  `HOME` inside the operator's checkout (20 GB measured). The root joins
  `writable_roots` through `gocache.admitting` in `session_base`, the same
  path a linked worktree's git directories take, and the bash tool asks
  for the base's roots so the grant reaches macOS and Linux alike. The
  build cache is never the host's: `go build` trusts `GOCACHE` entries
  unverified, so a shared one lets a jailed tool plant an object the
  operator's own build links. `[workspace] go_module_mirror` mounts the
  host module cache's `cache/download` read-only, optional so a vanished
  mirror degrades to the public proxy, and sets `GOPROXY` to
  `file://<mirror>/cache/download,https://proxy.golang.org,direct`;
  `[tools]` may not name the owned names (`GOPROXY` only with a mirror),
  checked by `workspace_policy.go_cache_fault` at boot together with the mirror's
  existence and its non-overlap with the workspace, protected paths and
  the root. `[workspace] go_cache_limit_mib` (default 10240) bounds the
  build cache: at session start a weft task measures it with `du -sk`,
  renames it out of the jail-writable root to the sibling
  `<root>.trash-<unique>` when over the limit, creates an empty
  bare replacement with a non-recursive `mkdir` (Go fills it in; a
  recursive create would follow a planted link), and sweeps the parent's
  `<digest>.trash-*` entries (never reading inside the root, since
  `del_dir_r` is path based and the jail could swap a directory for a link
  mid-delete). `locate` returns `None` when the workspace covers the cache
  place, so the root is never inside a jail-writable tree, and
  `gocache.fault` refuses a read-write `[workspace] mounts` entry covering
  the root's parent, which would make the retired trees writable again. A
  rename keeps a live session's open files and fresh opens consistent; a
  build that held the old cache open fails once and a retry clears it. The caches are absent, and
  Go falls back to the tool `HOME`, when the daemon has no cache
  directory. Existing `.codemode/home/...` caches are not deleted.
- **The `[tools]` table selects network and extra environment.**
  `catalog.parse_tools` reads an operator's `network = "off" | "full"`
  (full is the default and what an absent table means) plus `env` names
  read from the host at boot and `[tools.set]` literals;
  `workspace_policy.tool_environment` appends them *after* the five server-owned
  names, and `workspace_policy.under_tools_config` puts the chosen network on the
  session base and every configured name on its `env_allow`. The daemon
  `--network off|full` flag overrides the selected file at session resolution. Both halves
  are load-bearing and neither implies the other: the meet takes the
  narrower network. Bash asks for the base network, while native search
  remains offline and passes only PATH. The meet also
  intersects `env_allow`, which is why a name in the environment but not
  on the allowlist is a narrowing refusal rather than a variable. `PATH`,
  `HOME`, `TMPDIR`, `LOOM_SCRATCH_DIR` and `GIT_CONFIG_GLOBAL` are refused from both lists by
  the parser, so the
  ordering in `tool_environment` is the second lock rather than the only
  one. A configured name the host has not set is skipped with one
  `tools.env_unset` warning, never a boot failure.
- **Envelope decoding is strict; name decoding is tolerant.** `v` must be
  `1`, the discriminator must be present, and a command `id` must be
  present and positive. Unknown `cmd`/`event` *names* survive as
  `UnknownCommand` / `UnknownEvent` so the receiver can answer in band;
  unknown *fields* inside known bodies are ignored (forward compatibility
  within v1).
- **Everything in `protocol` is pure and total.** Malformed input is a
  `ProtocolFault` value, never a crash.
- **A content prompt is admitted atomically.** The gateway decodes every
  block through `core/codec`, validates image base64 and non-empty MIME types,
  and refuses an empty or partly malformed list before `runtime/api` sees it.
  A successful command appends one `UserMessage` in the original block order.
- **Durable JSON crosses verbatim.** Gateway-defined field names are
  `snake_case`, but values that already have a durable form in the
  harness — entries, messages, usage — are carried in `core/codec`'s
  vocabulary (pi field names, camelCase) rather than re-rendered.
- **The wire form is pinned by the golden fixtures** under
  `packages/client/testdata/protocol/`, which this package decodes and
  re-encodes byte for byte. Three details differ from `core/codec` and
  the wire follows the fixtures: `toolCall` blocks nest under a
  `toolCall` key, `thinking` blocks always carry `redacted`, and floats
  print positionally (`0.00027`, not `2.7e-4` — see
  `protocol.to_wire_text`). Changing either side is a protocol change,
  never silent drift.
- **Immutable rows replay exactly; register-backed events replay as
  current state.** `entry` and `usage` events are scanned by seq range,
  so a resume reproduces them; `op_transition`, `escalation`, and
  `strand_result` are read from registers, which keep no history, so a
  superseded phase is not reconstructible. Events are hints and the
  snapshot carries live state, so a client that missed an intermediate
  phase still converges — overlap and gaps are resolved by seq dedup, as
  the protocol already requires.
- **The writer's post-commit publication is production's hint source,
  and the hub joins no hint topic under network delivery** (issue #8's
  aside, decided). A one-session server's writer and hub share a VM, so
  `commit_forwarder` already carries every commit; a bus subscription to
  the hint topics would trigger the same pull twice. `serve` does supply
  a bus since `protocol-change/031`, for the one topic that is not a
  hint: `Outputs`, the rolling tails of running tool calls, published by
  `gateway.tool_output_observer` from the effect wiring and relayed as
  `tool_output` frames. The scope is entered with the idempotent
  `bus.start` because one daemon assembles many sessions. The host
  fixture still joins every topic, which is the shape a host whose hints
  are not all its own writer's — a projection, a second node's session,
  telemetry — takes, with `events/bus.bridge` as the seam that feeds it.
- **Live materialization is a pull, never an apply.** Both the writer's
  post-commit publication and any bus publication merely trigger a pull
  from storage above the hub's high-water seq; a lost hint costs latency,
  never an event.
- **Stream deltas are ephemeral.** They are broadcast without a seq,
  never persisted, and the tap lives entirely in the composition seam —
  the runtime is untouched by it.
- **A network envelope with no `reply_to` leaves through `deliver`, and
  through nothing else** (`protocol-change/018`). `send_to` splits on the
  envelope, not on the connection: `Some(_)` keeps the bounded
  `send_response` path with its one reply capability, `None` goes to
  `deliver`, which re-resolves the binding with `check_binding` for that
  one frame and retires the attachment when the answer changed. Push
  therefore opens no second way out and needs no new authority path; it
  reaches the existing one from the network side.
- **A pushed durable frame is a notice, with one bounded usage exception.**
  The hub emits one `committed` per new emit — the seq and the strand — and
  records still travel the credited snapshot path. A usage row linked to an
  entry claimed by one branch scan also pushes its fixed-shape counters under
  the distinct `usage_observation` name after checking the encoded frame
  against 64 KiB. A row with no entry, a fallback attribution, or an entry
  shared by branches sends only the notice. This observation can drive a live
  cache reading but does not own
  cumulative totals; a missed push is repaired by the capture. Protocol 047
  narrows protocol 018 at this boundary. Delta text is
  clipped with `preview_text` before it is encoded, so a pushed frame is
  under the reply ceiling by construction rather than by a second
  mechanism. A notice is idempotent and order-free: a client that already
  holds the seq drops it, and any later catch-up repairs one that was
  lost.
- **The hub primes its high-water under network delivery too.**
  `start_with_delivery` runs `pull` before serving under either delivery.
  Without it a restarted hub's first hint would push a notice for every
  sequence the store already held. The prime reads the whole history once
  per start, so a supervised restart of a long session's hub pays that
  read again.
- **Human input is bounded hub memory with explicit priority.** Busy prompts
  and follow-ups retain their submitted author and content until admission.
  Steering joins a higher-priority FIFO and stops the observed operation;
  explicit Escape marks the existing `HeldQueue` as `Halted`, and nothing held
  drains while that mark holds. The next client submission on the strand
  (`release_halt`) flips it to `AllHeld`, and one `api.prompt` then admits
  every original message and the release together (`protocol-change/033`).
  Natural completion and steering retain `OnlyHead` draining.
  Removing an empty queue also removes its drain mode; reads and edits preserve
  the mode while retaining each item's identity. Each strand has four normal
  and four steering slots, and a submission that lifts a halt is exempt from
  that bound because it drains the queue rather than growing it. `queued`
  acknowledges transient custody, and a gateway restart can lose unadmitted
  input. `pending_inputs` exposes bounded excerpts keyed by server-minted
  monotonic item identity, while `input_queue_changed` requests a refresh even
  when the durable cursor did not move.
- **Graceful drain is a permanent gateway admission fence.** `Draining`
  refuses mutations on existing sockets while retaining authenticated reads.
  It also disables idle-queue admission before `serve.drain_instance` requests
  runtime abort, so a terminal hint cannot start a held successor. One deadline
  covers the registry snapshot, all resident callbacks, socket flushes and
  runtime settlement. Socket acknowledgements do not prove client receipt;
  expiry and disconnection leave return unconfirmed. [Protocol 038](../../protocol-change/038-held-input-custody-return.md)
  preserves the queue's memory-only contract and documents this limit.
- **Held input edits preserve admission identity.** `QueuedInputGet` returns
  complete text and revision only to the currently mutable original principal.
  `EditQueuedInput` compares the held ID and revision in the gateway actor,
  preserving FIFO position, priority, author, timestamp, and images. Missing or
  drained input and stale revisions return conflict; no edit creates a prompt.
  Per-connection `pending_inputs.editable` is derived from authenticated binding,
  never the display origin. Protocol 024 bounds complete encoded documents to
  48,000 bytes, refusing oversized text instead of editing an excerpt.
- **Worktree observations release the command lane.** `WorktreeDiff` is an
  owner-only read of the attached workspace. `serve` supplies the final policy
  and existing broker to `client/worktree_diff`; Git runs with read-only
  filesystem grants and fixed arguments in the sandbox. The gateway admits at
  most two observations, one per connection. A Weft run retains the original
  socket cancellation witness and a fourteen-second deadline. Pending is the
  ordinary reply; ready and failed are pushes without `reply_to`, correlated
  by `board.request_id`. Delivery revalidates authority. Status paths remain
  literal identities; at most 24 files and 40,960 encoded board bytes are
  retained, with omitted files and partial patches explicit. Patches the
  8-second capture deadline does not reach are omitted the same way; only
  status and the metadata probes fail the observation. The pinned HEAD
  and subsequent filesystem reads form an observation, not an atomic snapshot.
- **Current context is a server observation.** `ContextGet(strand)` captures
  `StrandConfig` and `StrandLeaf` together, then projects the immutable branch
  through its latest compaction. `client/context_view` prices the pinned prompt,
  active unique tool definitions, and projected messages. A usable provider
  total already includes static components; `runtime/hooks.context_tokens`
  adds only newer message estimates. Carried pre-compaction usage is excluded.
  The separate compaction count preserves the existing policy's message-only
  fallback. This ordinary session read shares the worktree observer's managed
  worker slots and deadline, but does not grant worktree authority. It returns
  at most 48,000 encoded board bytes, with complete category totals and explicit
  detail omission. No model, hooks, instruction discovery, or billing scan runs.
- **Live-job observations use the existing lifecycle owner.** `LiveJobs` asks
  the session jobs actor for nonterminal records owned by one strand. The actor
  folds its existing dictionary, retains at most `max_jobs_per_strand` rows,
  and reports total and omitted counts. Starting, running, and draining jobs
  retain their actual `started_by` operation, command excerpt, age, and
  deadline. A missing or unresponsive actor is unavailable, never an empty
  roster. This explicit read adds no historical jobs to ordinary captures.
- **Summaries are presentation and degrade to nothing.** `block_summaries`
  (`BlockSummariesGet`, 1–32 `{entry, block}` pairs, entry ids checked by
  the decoder) is read-only and observer-safe; the gateway reads one exact
  `fact.custom` key per block through `blocksummary.read`, answers a
  `snapshot` in mode `block_summaries` with `{summaries: [{entry, block,
  text}]}` holding only the blocks that have one, treats an undecodable
  cell as absent, and reports a failed reader as it reports any capture.
  After replying it hands the blocks with no summary to
  `Options.summary_demand` (`with_summary_demand`, which `client/serve`
  fills with `blocksummary.ask_for`) as a cast, so the reply never waits on
  the summarizer.
  The `summary/` cells are never in a capture plan: the capture copies the
  whole `client/` prefix, and one cell per long block there would push
  long sessions past the capture's 1024-cell and 1 MiB bounds.
- **The advisor's pending-nudge queue is a read-only observation that
  never drains.** `AdvisorPendingGet` (wire `advisor_pending`, empty
  body, unscoped: a session has one advisor and one primary) answers a
  `snapshot` in mode `advisor_pending` with
  `{strand, observed_at_ms, pending: [string], total}` — the queue oldest
  first, exactly as queued. `client/advisor_pending.read` takes one
  exact-key `fact.custom` selection for `advisor.guard_key` through the
  bounded snapshot reader and decodes it with `advisorguard`'s own
  decoder; it never asks the advisor actor and never calls
  `take_pending`, so a terminal fetch cannot drain what the primary's
  run-start and run-end hooks are entitled to, and a client may call it
  repeatedly. A missing guard cell is an empty board — a session whose
  advisor has nothing waiting — but a store that will not answer, or a
  cell the decoder rejects, is `unavailable`, never an empty success: an
  empty board is the positive claim that nothing is waiting, and an
  unreadable cell is not evidence for it. The board needs no `omitted`
  field, since the guard admits at most `pending_cap` nudges totalling
  `pending_bytes` and the whole queue always fits. See
  [protocol 039](../../protocol-change/039-advisor-pending-observation.md).
- **Provider previews have request and observer custody.** Each pushed delta
  and terminal marker carries the durable request coordinates as `generation`.
  Preview observations retain their source; releasing an old observer cannot
  clear a newer source. Releasing the current observer removes its sample.
- **Notes are an auxiliary bounded read.** `client/notes_view.read` captures
  `agent/<strand>/` independently of conversation metadata. It returns current
  values and revisions, at most 4096 bytes per value and 48000 encoded bytes
  of rows. Oversized boards return `notes_too_large` without poisoning normal
  captures. Tool-availability metadata names actual registry entries and the
  host's code-mode discovery diagnostic separately from strand configuration.
- **Socket admission is the websocket process's first handler turn, never
  its initializer.** mist starts every websocket process with a hard 500 ms
  initializer budget it does not expose, and a missed budget kills the
  process together with its TCP socket, which the peer reads as an abrupt
  close rather than a refusal. So `client/server`, `client/daemon/server`
  and `client/daemon/session_socket` all have `on_init` mint their
  subjects, send themselves `Admit`, and return; the root's permit
  transfer and the gateway attach — six seconds of budget between them —
  run on that message. The self-send is ordered ahead of every frame
  because mist hands over the socket and calls `set_active` only after the
  initializer has returned, so `Admit` is already queued when the parser
  is armed.
- **A deferred transfer owes its HTTP process a barrier.** Both daemon
  sites release the reservation and then exit the moment the upgrade
  returns, and `root.transfer` refuses a reservation whose HTTP owner has
  released it or died. The websocket process therefore signals a subject
  owned by the HTTP process as soon as the transfer has been attempted,
  and the HTTP process waits for that signal before releasing. It is a
  consumed reply from the one process that sends it, not an assumption
  about two senders, and it adds no waiting the initializer did not
  already impose — only the deadline moved.
- **Every upgrade without the exact bearer token is answered `401`**
  before any websocket state exists. `LocalAuth` binds loopback and puts
  the token in a `0600` file next to the session, moving the
  peer-credential check into the filesystem, because `mist` has no
  unix-socket listener to carry `SO_PEERCRED`.
- **A strand's durable `active_tool_names` is canonical: sorted, with
  duplicates collapsed, and every name registered.** The list renders
  into the request's tool array, which sits ahead of the system prompt
  in the provider's render order, and prompt caching matches on an
  exact byte prefix — so a reordering costs both cache-head writes on
  every subsequent turn. The hub canonicalizes at the `set_config`
  boundary and `client/wiring.tool_specs` sorts again at render.
  Neither moves the authorization line: `wiring.clear` admits a call by
  `list.contains` on this same list, and set membership is blind to
  order and multiplicity.
- **The system prompt is assembled at a session's first open and pinned
  with its enforcement demand.** Every later boot at the same demand sends
  the pinned bytes rather than deriving them again — the agent may have
  edited `CLAUDE.md`, the kernel may have changed under a restart, and a
  prompt re-derived from moved inputs is a full one-hour cache write on the
  first turn after every restart. The demand is the one deliberate cache
  break: a changed flag or a legacy pin with no demand identity renders and
  pins once, because keeping bytes that claim stronger enforcement than the
  broker now demands would trade truth for cache stability. Both cells live
  under the reserved `prompt/` prefix, so no model-reachable `put_fact` can
  rewrite the operator's channel.
- **The pin is read before `api.open` and written after it.**
  `wiring.Config.system` must hold the string before the open, and the
  open is what stands the writer up — so the cells are read straight off
  the session store while nothing owns it, and written back through
  `api.put_reserved_fact` once there is a writer to journal it. Same knot
  as the Agency's, solved by ordering rather than by a name because the
  value is data, not a process.
- **Nothing volatile may enter `system_prompt.Host`.** No clock, date,
  elapsed time, token count, cost, git state, id, strand name or random
  value — and no numeric field at all, which is the shape all of those
  arrive in. The list fields are sorted and de-duplicated by
  `pack.environment` before they can reach the bytes, for the same reason
  the tool array is sorted: both sit inside the cached prefix. The one
  exception is `available_tools`, the prompt's tool index, which is
  de-duplicated but not sorted: its order is the registry's registration
  order, which is fixed for the session and is what a reader wants.
- **A prompt pack refuses loudly or serves; it never disappears.** A pack
  file that cannot be read, does not decode, or renders to nothing stops
  the boot with a worded message naming the file and the fault — a
  silently-empty system prompt is the failure this seam exists to end. A
  pack that merely trips `pack.problems` (a dropped section, a misspelled
  placeholder) warns on stderr and serves: `decode` accepts more than
  `problems` approves by design, and a thin prompt beats a dead server.
- **The operator's instructions layer under the workspace's, and only a
  file that is not there lets the global lookup move on.** Slot one is
  the operator's global `AGENTS.md` — `~/.agents/AGENTS.md`, then
  `~/.loom/AGENTS.md`, first found wins — carried into every session;
  slot two is the workspace's `AGENTS.md` and slot three its `CLAUDE.md`,
  neither of which has a fallback. A workspace `AGENTS.md` that exists
  but is oversize or unreadable warns and leaves its slot empty rather than
  falling
  through to the operator's defaults: serving standing operator
  instructions in place of a project file that happened to be unreadable
  would swap one set of instructions for another behind everyone's back.
  Every one of these reads warns and continues; none of them can stop a
  boot. `HOME` unset is the launcher's hard failure degraded to a
  warning, because a missing instruction file must never cost a session.
- **The fence around an instruction file is the harness's, and its
  `origin` attribute is a claim only the harness can make truthfully.**
  At most one `user-default` block exists and it is always the first,
  which is what the pack's prose tells the model to check; the bytes
  inside a block are otherwise verbatim, and framing a hostile file does
  not make it safe — it stops it speaking with the operator's voice, and
  the residual risk is accepted and named, exactly as it was for the
  single-file case.
- **The Agency is reached through a name, never through a captured
  runtime.** `api.open` takes the `Effects` record and returns the
  `Runtime`, and `Runtime` *contains* `effects` — so a closure reachable
  from `Effects` that captures the `Runtime` is a value cycle, not an
  ordering problem. `agency.seam` closes over a minted process name (the
  same indirection `gateway.commit_forwarder` uses) and `agency.start`
  stands a holder up under it after the open. The holder answers exactly
  one message and answers it with the runtime *value*: the tools do the
  work on their own effect process, because a holder that did the work
  would serialize every agent call in the session behind whichever one
  was inside a wait.
- **A strand may wait only on a descendant and address only its parent or
  a descendant** — decided from the durable lineage ledger, never from
  anything a model says. A strand with no lineage cell is a root and is
  nobody's descendant: "no lineage fact" fails closed. That is what makes
  the wait graph acyclic and a blocking `agent_wait` safe.
- **The bound with an answer fires first.** Two capabilities this package
  services answer on bounds of their own, and both must sit *below*
  `client/codemode.default_call_timeout_ms` (120 s): `client/mcp`'s
  `default_call_timeout_ms` (60 s) and `agency.default_config`'s
  `max_wait_ms` (30 s), the ceiling one `agent_wait`/`strand.wait` is
  clamped to. A `ServedHere` call the satellite host gives up on is
  answered `unsettled` and its worker killed, so inverting either ordering
  would trade a real answer for that refusal on *every* call. The
  constants live in three modules and nothing but a test can hold them in
  relation, so each is pinned by one:
  `the_mcp_call_timeout_wins_the_race_test` and
  `the_wait_ceiling_wins_the_race_test`.
- **Natural completion waits for attached children.** `agency.reaping_hooks`
  reads current child operations through the separate writer and session store,
  without calling the parent driver.
  A running parent with active attached children receives a born-placed
  follow-up naming their current waitable handles, including resumed runs.
  It retains the same operation until those children settle. Detached children
  do not delay it. Cancelled parents retain cleanup, and overdue children are
  observed through the existing deadline enforcement. Ledger read failures
  return a follow-up instead of permitting completion. If the Agency holder
  is unavailable, the hook delegates to existing completion behavior. Shutdown
  may already have retired the holder after persisting an answer; adding a
  follow-up then would resurrect work on reopen. The guard therefore does not
  protect completion during an independent holder restart.
- **Terminal parent cleanup runs in the background.**
  The completion guard reads through the separate writer and observes overdue
  child budgets by recording stop intent and sending cancellation, without
  waiting on either driver. Final parent cleanup runs on a background process.
  Each current child-run record names its owning operation, including custody
  transferred on continuation.
- **A reap's intent is durable and its abort is re-issued.** `api.abort`
  is a no-op when no driver is registered, so a reap that landed
  mid-restart would otherwise evaporate and the child would run until the
  session closed. The mark is written once and every later observation
  re-issues the abort.
- **A reap also cancels the child's broker executions.** The runtime's
  abort kills the strand's live effect processes only. A default-mode
  `bash` is a job under the jobs actor, whose execution and jailed process
  survive that, so `reap` calls `Config.abort_effects` (and `drain_execution`
  its `abort_effects` argument, fed from `async_runs.Wiring.abort_children`)
  after `api.abort_operation`. `serve` binds both to `client/effect_abort`, a
  named actor that runs the same closure the operator's abort uses
  (`hub.with_effect_abort`): the async fence, then `broker.abort`. By name
  because the broker is built after `agency.Config` and the plane consumes the
  config. A new reap path must go through `reap`, not `api.abort_operation`.
- **A spawn adopts an existing child on a name match only when the ledger
  says this caller minted it.** Handing an existing child back is the
  reconciliation path that makes `agent_spawn` `ReplaySafe`, and it is
  worth keeping — but a name is *derived* and a lineage cell is
  *recorded*, and only the second is evidence. So `minted_by` is compared
  against the caller's own call site — the operation, `agent.minting_step`
  (the step with the minter folded in, since `lineage.CallSite` has no
  field for a program's ordinal) and the source index — and a mismatch is
  refused as `agent.NameAlreadyMinted`, never adopted. Adoption without
  that check is an ownership transfer rather than a reconciliation: the
  adopting spawn's brief, tools, `within_ms`, `detach` and `result_schema`
  are all discarded (`write_result_schema` runs only on the minting
  branch), `check_capacity` is skipped so the adopted child costs nothing
  against `fan_out`, and the caller goes on to wait on a strand doing
  somebody else's work and report its answer as the answer to a question
  it never asked. The name derivation is what makes a collision
  unreachable; this is what makes one harmless if it were reached.
- **The blackboard is clamped on both sides.** `agent_note` writes under
  `agent/{caller}/`; `agent_notes` with no prefix reads `agent/` and not
  the whole non-reserved fact namespace, which is what
  `api.facts(prefix: None)` would hand back.
- **The todo cell has one writer.** `agent/{strand}/todo` holds the
  strand's `core/todo_list` board, and `note` refuses the `todo` key, which
  covers `cap/notes.put` too since it reaches the same closure. The
  `todos` closure is the only writer: it reads the cell with
  `api.fact_cell`, runs the tool's pure step, skips the write when the
  board is unchanged, and commits with `api.put_fact_expecting` against the
  sequence it read, retrying up to `todo_attempts` times on
  `FactConflict`. A conflict can come only from a sibling `todo` call in
  the same batch, so the retry is what lets the tool stay `Concurrent`.
- **A result contract is enforced on the child's write, not on the
  parent's read.** A spawn's `result_schema` is stored at
  `result-schema/{child}` — written *before* the lineage cell, so a crash
  between the two can leave a schema with no child and never a child
  whose contract vanished — and quoted into the child's brief. The check
  then runs inside `note`, on the child's own `agent_note` call, because
  the child is the party that can repair the value and the moment it can
  repair it cheaply is the run that produced it; checking only at the
  join would tell the one party that cannot act. `wait` validates again
  on the way out, not as a second authorization but because the cell
  comes back out of the durable store and a value crossing that boundary
  is decoded rather than trusted. The contract cell sits outside
  `agent/`, which is the whole of what keeps it out of a model's reach:
  `agent_note` prepends `agent/{caller}/` and `agent_notes` lists under
  `agent/` alone, so a child can neither rewrite what it is judged
  against nor read what its siblings were asked for.
- **A report into a *finished* parent is refused.** `api.send_to_strand`
  accepts a fresh run when the target is idle, which would wake a
  finished parent with no human present — the exact property auto-
  enqueued child results were rejected over. The refusal is upward only:
  a parent giving an idle child more work is a live agent's explicit
  decision inside its own run.
- **The rule scanner's "provably dead" is the ledger's `reaped` mark,
  never a terminal `strand.last_result` alone** (issue #113). The
  asymmetry above is exactly why: since a live ancestor may still hand
  an idle *child* fresh work — never refused, unlike the upward case —
  a finished strand is not a dead one, and `client/rulescan` would
  silence an operator's rule on a strand that might fire again tomorrow
  if it treated "finished" as "will never run again". Only
  `client/agency`'s own decision to end a child (an overdue deadline, or
  its parent's run ending undetached — `reap`, in `client/agency`) is
  durable and deliberate enough to trust, and even that is a named
  residual rather than a mechanical guarantee: nothing stops a live
  ancestor that still remembers the child's name from addressing it
  after the reap. `client/rulescan`'s module doc has the full argument
  and the FAIL OPEN branches (no cell, a cell that will not decode).
- **A schedule is owned by the strand that created it and lives no
  longer than the strand it fires onto.** Those are two rules and both
  are needed. Ownership is what makes a schedule retirable: cancellation
  and listing are keyed on the creator, so a parent can cancel a
  heartbeat it set onto a child that has already settled — which nobody
  could do while a schedule was cancellable only by its target (#163).
  The target's lifetime is what makes it bounded: `client/scheduleseam`'s
  `run_end` reap retires every schedule keyed to a strand whose brief
  just ended, and `client/schedulescan` refuses to fire onto a target
  the lineage ledger says is reaped or whose brief has settled, so
  neither a lost reap nor an operator's `[[schedule]]` can keep a
  finished child's clock running. A target may only ever be the caller
  or a strand it spawned, decided from the ledger through
  `agency.owns` — the addressing rule above, narrowed — and no schedule
  onto a subagent may wake it, whatever the operator's policy permits,
  because a subagent has one run and a fresh one after its work ended
  would extend a child's life outside its parent's spawn budget. What
  ownership does not move is a schedule's identity: the config, seen and
  fired keys stay `{target, name}`, because an occurrence is a fact
  about the target's timeline.
- **A code-mode submission is judged against the seam it named, and
  routed by the seam the host wired.** The two halves are read from
  different places on purpose. The allowlist follows the *submission*
  (`exec_config` takes its vetting policy from `Request.seam`), so a
  refusal the model reads is about the surface it asked for. The router
  and the admission ceilings follow the *surface*, so a host serving one
  seam hands out that seam's router whatever a request names and no
  submission can widen what the operator wired. A request naming a seam
  the surface does not serve is refused by the tool shell before
  `execute` is called and again by `execute` itself — `StartFailed`,
  nothing dispatched, both stages unreported — rather than being
  reinterpreted as the seam the host does serve. The residual mismatch
  that arrangement allows can only narrow: a program vetted against one
  seam's imports and routed by the other's cannot import the modules
  whose calls that router services, so it reaches nothing at all.
- **A code-mode policy refusal is raised once, for the whole execution,
  and only from the satellite launch.** Code mode clears through the
  broker the pipeline holds rather than through `Ctx.clear_call`, so
  until #97 a refused execution reached no escalation plane and nothing
  could mint the grants #24 taught it to spend. `execute` now wraps the
  pipeline's launcher, re-asks the launch's own composition question
  (`launch.node_requirements` ⊕ the base ⊕ the identity's grants, so
  there is nothing to drift; the same `Config.host_mounts` reaches both
  sides), and reports the shortfall outward as
  `tools/codemode.RunRefused`; `wiring.tool_context` supplies the raise
  seam that turns it into a durable record, and the tool shell
  re-executes once on an approval. Three clearance points, one raise: the
  hermetic build composes with the grants already dropped, so no approval
  can widen it and the question would be unanswerable; a capability call
  refused inside a *running* program is refused after effects have
  happened, and the one thing an approval buys is a re-execution, which
  `replay: tool.Never` says must never happen. The launch is the only one
  where nothing has run yet, so the re-execution repeats no effect and
  the action a human consents to is still the whole submitted program.
- **The action a code-mode approval binds to is the program.**
  `wiring`'s raise builds `escalate.Refused` with `tool: "code_mode"` and
  `arguments: run.arguments` — the same post-clearance arguments the
  broker path uses — so `record_id` digests `{strand, "code_mode", wanted
  diff}` and `action_digest` digests the submission. A retry of the same
  program inherits the approval and spends it; a *different* program
  wanting the same diff lands on the same record id, fails the action
  binding, and re-opens the question with no grants (#65). That is the
  seam where consent would most easily leak, because the want is coarse
  and the program is everything.
- **A code-mode execution runs under the calling strand's own
  `{op_id, step_id}`.** The hermetic build, the jailed `erl`, and every
  capability call the running program makes are dispatched under that one
  pair, which is the *batch* identity the broker pools budget on —
  so the compile and the run share one ledger and one wall deadline
  rather than minting a second budget, and `broker.abort` on the
  operation reaches the build and the node alike. The pooled
  outstanding-effect cap is never below two: the node holds one for its
  whole life.
- **Both jailed stages' enforcement reports travel in the outcome.**
  `pipeline.execute` returns them beside the outcome — the build's from
  `compile.Compiled`, the node's from `satellite.Run`, whose report is
  what `CapConnection.destroy` returns — so this module does not wait on
  a mailbox and has no grace period to lose. It only restates them as
  `tools/codemode.Report`, splitting the helper's `skip:` entries out of
  the applied list so no renderer can present a skipped layer as an
  enforced one (issue #5).
- **The harness-side capability bridge builds no clearance, and
  re-derives no authorization.** `fs.read`, `fs.list`, `kv.*` and
  `report.emit` are answered as `satellite.ServedHere` — no
  `broker.CallSpec`, no jail, no composed policy — because none of them
  leaves the VM and a policy whose enforcer is not present is not a
  check (issue #16). What contains them instead is `tools/fs`'s own
  `resolve_real`, called by the injected closure: the *same* function
  `fs_read` calls, so a symlink planted inside the workspace and pointing
  out of it is refused for the bridge exactly as it is for the model's
  own tool. Writing a second resolution here would be a second boundary
  to keep correct, and the one that got it wrong would be the one nobody
  was reading. The write arms are wired through the same discipline:
  `fs.write` resolves through `resolve_writable`, so a satellite program
  meets the protected-path refusal (#105) exactly where the model's own
  `fs_write` does, and `fs.edit` is read-apply-write inside one served
  call under `codemode/workspace.apply_replacements`' exactly-once
  find/replace ruling — the tightest window the seam can offer, and a
  strictly tighter one than the two-round-trip composition a program
  would otherwise hand-roll.
  The write itself is `fs.write_whole`, which is what `fs_write` calls,
  so **both doors create missing parents** and `new_dir/file.txt` means
  one thing whichever door it came through. A `fs.list` of a
  non-directory is `NotADirectory` under the `not_a_directory` code
  rather than an errno sentence, because it is the one listing failure a
  program can act on — `fs.read` was the call it wanted — and
  `readdir`'s own `ENOTDIR` brings the special files (FIFO, socket,
  device node) under the same honest name.
- **A base policy the sandbox cannot enforce is a boot failure.**
  `Settings.base_policy` is a field, so a host may hand `boot` any
  policy value it can construct, and `assemble` asks
  `base_policy_fault` before a directory is made, a lease is taken or a
  helper is spawned. The case that motivated it: a relative `protected`
  entry is refused by the jail as `RelativePath` and covers nothing in
  the harness's own path checks, so an operator who wrote
  `protected: [".git"]` would otherwise get a session protecting nothing
  and learn about it from the first tool call of it. The check is
  `broker/policy.validate`'s — the same one every composed policy passes
  immediately before dispatch — so what refuses here is exactly what
  would refuse there. Pure and separate from `boot`, because it is a
  decision about a value and should be testable as one.
- **A blob is established by a rename, never by a write.** `report.emit`
  writes through `blob.write_addressed`: the bytes are staged under a
  temporary name in the blob root and renamed into place, so a crash
  mid-write can never leave a partial file at an address whose SHA-256
  name vouches for the whole of it. The staging name carries eight
  random bytes off `Config.entropy`, because two concurrent first
  emissions of identical bytes are precisely the pair a content address
  cannot separate and a shared staging name is where they interleave.
  Idempotency is untouched: the destination is the address either way,
  and the `is_file` probe still skips the work.
- **`report.emit` is one mechanism on two seams, and the one workspace
  capability with a ceiling.** `cap/report` is the only module both
  vetting allowlists carry, so both routers answer `emit` — from the same
  closure, into the same blob root, under the same content address and
  the same 64-per-execution ceiling (`codemode/artifact`). It earns a
  ceiling where `fs.*` and `kv.*` do not because every admitted call
  writes something that *outlives the execution*, which is
  `satellite.CapCeiling`'s test; the scratch store is bounded store-side
  by bytes with eviction instead, which is the right instrument for
  something that must not grow rather than something that must not be
  called often. So the workspace seam's ceiling list is no longer empty,
  and the comment saying it was is gone.
- **The only thing the code-mode wiring adds to a session base is two
  environment *names*.** `LOOM_CAP_SOCK` and `LOOM_CAP_TOKEN_FILE` are
  set by the launcher and cannot be shadowed by a caller's `env`, but
  policy composition takes the meet — so a base that does not name them
  composes them away and the satellite cannot find the channel it exists
  to speak on. `execution_policy` adds exactly those two and leaves every
  other dimension untouched; it is one small named function so it stays
  auditable rather than diffusing into the wiring.
- **An execution's files live in their own directory inside the
  workspace,** named for `{op_id, step_id, source_index}` and removed
  when the execution settles. Inside the workspace, so the session base already
  makes it writable and nothing has to be widened to build there; unique
  per execution, so neither two strands running code mode at once nor two
  `code_mode` calls in one batch can share a build root. The third field
  is what makes the second true: `code_mode` is `tool.Exclusive`, which
  forbids a concurrent *start* and nothing more, so one batch may hold two
  `code_mode` calls that run back to back under one operation and one
  step. Keyed on the pair they would build in one directory, bind one cap
  socket and write one token file — and the launcher's janitor runs
  teardown asynchronously after the host dies, on ordinary exits too, so
  the first execution's cleanup could unlink the second's live socket and
  token, while `prepare_root`'s recursive delete races the same janitor
  the other way (issue #87). The name is a short digest of that triple
  rather than the triple itself, so a step id cannot put a separator or a
  dot segment into a path.
- **The cap socket does not live in the execution directory** (issue
  #611). An AF_UNIX path is limited to 104 bytes on macOS and 108 on
  Linux, and a socket inside the workspace failed in any workspace deeper
  than about 60 bytes. `codemode.socket_directory` names one directory per
  execution under `Config.socket_root`: `<state root>/run` for a
  daemon-managed session (`Settings.codemode_sockets`, set by
  `resolve_managed`; `codemode.runtime_directory` is the name), or
  `work_root` when a host names none. The key is the same `{op_id,
  step_id, source_index}` triple plus a length-prefixed work root, since
  one socket root serves every workspace, so #87's janitor and
  `prepare_root` races stay closed. `execute` removes it with the
  execution directory. Extension hosts use `host_socket_directory`, keyed
  on the extension name like `host_root`, and keep it for the session.
  `daemon/root.directories` creates `<state root>/run` mode 0700 at
  startup, and `workspace_policy.established_masks` masks it from **every** jail.
  Only the satellite's own base reaches its directory:
  `codemode.reaching_socket` adds that directory as a readable root and
  drops a protected entry only when it lies inside the socket root and
  covers the directory. `protected` has no carve-out verb, so this is the
  only way to reopen a path under a mask; a mask above the socket root
  (an operator masking the whole state root) is kept and the launch
  refuses in band. The build's base and an extension invocation's base
  do not get the grant. Under host reads the satellite (and its
  `proc.run` children, which share its base) can list the other socket
  directories beside its own; they hold sockets only, and each accepts a
  connection only with its execution's token, which stays in that
  execution's workspace directory. The mask stops listing on both
  platforms and connecting only under bubblewrap; Seatbelt allows
  unix-socket connects by path, so on macOS the unlisted digest name is
  the barrier. A session whose writable roots cover `<state root>/run`
  (one opened on the home directory) binds under its own work root
  instead (`serve.codemode_socket_root`), and `workspace_policy.short_tool_tmpdir`
  applies the same rule to place managed tool `TMPDIR` under `<state root>/tmp/<digest12>`
  outside deep workspace checkouts. The in-band length refusal remains
  for the residual case and names the socket root, not the workspace.
- **MCP reaches a model through code mode, and a host with no code mode
  starts no MCP server.** A server's tools are a *module* a program may
  import, never a registered tool, so a host that registers no
  `code_mode` has nothing that could ever call one — and spawning
  third-party server processes for it would be cost and attack surface
  bought for no capability. One `mcp.unavailable` line says so, naming
  the servers that were skipped. Per server, every failing step —
  a missing executable, a refused handshake, an unset `api_key_env`, a
  listing the generator will not accept — is one more `mcp.unavailable`
  line and no boot failure, and it is the only thing anybody will ever
  see about it: a refused server has no module, so a program importing it
  is refused by vetting with no word about why the module is absent. A
  working layer logs `mcp.ready` with each server's name and tool count.
- **Every credential name resolves through exactly one store.**
  `Settings.secrets` is the layered `provider/secret.SecretStore` built
  in `serve.resolve`, once per session assembly rather than once per
  daemon: the `[secrets]` table's resolved pairs over the process
  environment. The provider gateway, an MCP server's
  `api_key_env`, an extension's bound egress secret, and the `reading:`
  seam `tool_environment` builds a jailed shell's environment from are
  all handed that same store, so a backend added to `client/secrets`
  covers all four or none. A resolved value never enters the catalogue, a
  session, a transcript, a log line or a `Failure`; `[secrets]` does not
  change what reaches a jail either, because `[tools] env` still passes a
  *value the operator listed by name* and `env_allow` is still a list of
  names.
- **An `api_key_env` is a variable name, and the value is read at spawn
  and never held.** It is resolved through the same `provider/secret`
  seam every other configured secret goes through, put into the child's environment under the same name, and
  never stored in a record, a log line, or a refusal message. A
  configured variable that is unset refuses that server *before* anything
  is spawned.
- **Registration is gated on the seam, for both families.** A host with
  no messaging plane ships no `agent_*` tools and a host with no
  toolchain or no prepared build seed ships no `code_mode` — the boot
  says which is missing, once, as a `codemode.unavailable` log line, and
  the registry it actually built as `server.tools`. The wire tool array
  is the byte prefix of the provider's cached region, so a
  permanently-refusing definition would be paid for on every request of
  every strand for the life of the session. **The message is part of the
  mechanism, not decoration**: it is the only thing anybody will ever
  see about an absent code mode, because there is no tool left to fail
  later, so it names what is missing, both places that were looked, and
  the way to supply it. A working host logs `codemode.ready` with the
  `gleam`, the `erl` and the seed it settled on.
- **A component of Loom is looked for in Loom's own tree before `PATH`.**
  The helper, the emulator and the compiler are all located from
  `code:root_dir()` first (`client/install`). For `loom-exec` that is a
  security property rather than a convenience: it is the binary that
  builds the namespaces and applies Landlock and seccomp, so a stray one
  an unrelated install left on `PATH` must not outrank the audited one
  shipped in the same tree as the running server. An explicit `--helper`
  still outranks both, because that is how an operator points at a helper
  they audited themselves, and a flag naming a missing file refuses
  saying so rather than falling through to one they did not choose.
- **Approved grants are validated structurally against the wanted diff**
  before being stored back in the runtime's internal vocabulary, so the
  consume path hands a re-execution exactly what was approved.
- **A grant reaches a policy decision through the call it was approved
  for, and by no other route.** `wiring.tool_context` builds `Ctx.grants`
  from `effects.ToolRun.grants` — what *this call's* clearance consumed —
  decoded from the escalation vocabulary here, because the runtime moves
  those payloads opaquely. A payload that will not decode is dropped
  rather than faulted on: skipping a grant can only narrow what the call
  receives, and the call still settles in band under whatever remains.
- **A base that covers every shipped tool can never park.** Composition
  refuses only when a tool's requirements exceed the base, and
  `base_policy` grants read of `/`, writes to the workspace, and the four
  environment names `bash` passes — which is every requirement any
  shipped tool has, since all of them are static rather than derived from
  call arguments. So the default posture is one where the escalation
  plane is real but dormant, and a host that wants approvals to mean
  something serves a narrower `Settings.base_policy`. This is why the
  base is a setting: a test cannot otherwise boot a real server into a
  state where a refusal happens at all.
- **Every policy refusal raises a durable record; only some park.** The
  two questions are separate on purpose. Raising is unconditional and
  deduplicated by a digest of `{strand, tool, wanted diff}`, so a model
  that retries lands on the record already pending instead of one row per
  attempt, and the in-band error stands alongside it. *Parking* — holding
  the call open until a human decides — happens only when
  `Config.interactive` says someone is attached, because a parked call in
  a headless session is a hang. Which raised records actually interrupt a
  person stays a client-surface decision: the hub already emits
  escalation events and lists pending ones in its snapshot, so approval
  fatigue is tunable in a UI rather than frozen in a deploy.
- **An approval is consent about an *action*, not about a want.** The
  record id digests `{strand, tool, wanted diff}` and says nothing about
  the command behind it, so two calls that differ only in what they run
  land on one row — which is right for deduplication and catastrophic
  for consent: a yes given to `bash "true"` would otherwise be spendable
  by `bash "curl -T ~/.ssh/id_rsa …"` in a different operation, later in
  the session (#65). So a raise carries `action_digest` of the call's
  effective arguments alongside the id, the record stores it, and only a
  claimant that digests the same inherits the approval. Anything else
  re-opens the record as a fresh `Pending` question bound to the new
  action, and the model sees the byte-identical in-band refusal a first
  denial produces — it must never be able to observe that an approval
  existed and was set aside. Nothing is excluded from the digest: a
  field the consent layer overlooks is a field the model may vary after
  consent. `escalate.spend` re-checks the binding beside the scope check
  and, on failure, settles in band leaving the record untouched.
- **Re-opening is bounded, because the party provoking it is the party
  being constrained.** The mismatch edge above is a *new* way into
  `Pending`, so `Config.max_asks` (3) caps the questions one row may put
  and the claim comes back `Exhausted` past it: nothing written, nobody
  asked, the call settled in band (#66).
- **A claim's checks and its commit are the same read.** The park's probe
  reads an `api.EscalationCell` and spends through
  `api.consume_escalation_at`, which CASes at that seq, so a claim
  landing between the scope-and-action checks and the consume loses the
  commit instead of passing unseen (#68). The cell travels through the
  `weft/poll` loop as the probe's own value, so moving the loop onto the
  primitive did not put a re-read between the decision and the CAS.
- **Both foreground waits make a first attempt immediately and a last one
  at the deadline.** That is `weft/poll`'s contract, not this package's,
  and it changed one behaviour worth knowing: `park` used to check its
  deadline *before* reading the record, so a window already shut settled
  without a read. It now costs one read, and an approval landing exactly
  on the deadline is honoured rather than missed. `agency.wait_loop` folds
  the map of already-settled handles from one attempt to the next, so a
  slice never re-asks the store about a child that answered on the first
  pass, and expiry hands that map back (`poll.RanOut`) so the settled
  children are still reported `Ready`.
- **And so is an approval's.** `approve` carries the diff and the action
  digest the client *rendered*; `gateway.approve` reads one
  `api.EscalationCell`, checks the echo against that value, and commits
  the `Approved` write CAS-guarded at that same seq — which is why it
  builds the transaction itself rather than calling
  `api.approve_escalation`, whose own read the checks would not be about.
  A refreshing claim is exactly what makes the check mean something: it
  changes what the record wants and bumps the register seq, so it either
  fails the echo or loses the commit. A mismatch answers
  `stale_approval` with the fresh record in `details` and writes nothing
  (`protocol-change/007`, #72). The record's `CallScope` is also what
  `op`/`strand` on the wire now come from, in place of a guess at which
  strand was busy (#67).
- **A raise *claims* the record; the scope is the call standing at the
  door now.** The digest deliberately excludes the call id, so under a
  retry the row is already there when a refusal arrives — and the call
  that opened it has already settled, because a model that reads an
  in-band refusal retries under a call id the provider mints fresh. So
  `api.claim_escalation` moves the scope to the live call under a CAS
  instead of refusing the duplicate: a pending record moves and refreshes
  its stored denial, an approved one moves and keeps its grants, and a
  consumed or rejected one re-opens as a new question with no grants.
  Without that the ordinary first-run sequence — refusal with nobody
  attached, a human attaching and approving, the model retrying — leaves
  an approved record scoped to a call that will never come back, which
  nothing can ever spend and nothing can ever replace (the register is
  write-once and there is no delete path). Two consequences are
  deliberate: two calls wanting the same thing at once share one prompt
  and therefore one authorization, and approving a want does not make it
  unaskable — the next call wanting it asks again, because a standing
  permission is a wider base policy rather than an approval that never
  expires.
- **The escalation set is bounded on both axes, because two constantly
  running paths scan the whole `escalation/` prefix** — a tool clearance
  looking for approvals attributed to it, and the gateway's pull turning
  new records into events. *Width*: a limit grant contributes its
  **field** and not its magnitude to the dedup digest, because `bash`
  turns a model-supplied `timeout_ms` into the `wall_s` it asks for, and
  under a narrow base that number reaches the wanted diff — a retry loop
  stepping it would otherwise mint a record, and a prompt, per attempt.
  The magnitude still reaches the human: it is in the record's stored
  denial, which is what an approval is granted against. *Count*:
  `Config.max_records` caps the distinct wants a session will file, and
  past the cap a refusal that would open a **new** record settles in
  band; one that lands on a record already there costs no row and is
  never turned away.
- **A park waits on the tool's own effect process, never on the driver.**
  `Hooks.run_end` is not the only thing that must not block `drive_loop`:
  a driver stuck inside a clearance stops serving `Nudge`,
  `RequestAbort` and `PollTick`, so a human who changed their mind could
  not abort the run they are being asked about. Parking in the broker
  seam — inside `Ctx.clear_call`, on the process the driver spawned and
  monitors — also means the wait needs no timer and leaks no process: the
  effect process is linked to the driver's reaper, so an abort or a
  driver restart kills the parked call and the driver settles it in band
  through the ordinary monitor path.
- **Provider wrappers inherit stream ownership.** `gateway.tap_provider` and
  `wiring.recording_summaries` each return a prepared provider surface. Each
  wrapper publishes a minimal custodian while its guard is parked; only after
  the parent adopts that owner does the guard prepare and adopt the inner
  stream, then grant its begin permit. The guard
  remains the inner stream's direct consumer; only each synchronous observer
  call moves to a monitored worker. The custodian adopts both and the inner
  owner, while the guard retains its own pre-begin drain monitor. It forwards
  cancellation inward and bounds missing acknowledgement with
  `CancellationUnconfirmed`, then stays alive until the registered subtree
  exits. An abnormal transitive Down becomes terminal `DrainProofLost`, never
  retry permission. This keeps the chain continuous from driver reaper to runtime
  custodian, relay custodian and guard, gateway custodian, guard and pump, and
  the native HTTP owner plus its dedicated handler; no wrapper may turn
  consumer death into a detached request.
- **Named helper traffic binds observation and delivery to one incarnation.**
  Ephemeral commit hints, provider deltas, hub casts, and holder calls resolve
  a registered name once, then send its tagged envelope directly to that PID.
  If an optional hub unregisters before resolution its hint is dropped; if it
  exits afterward the PID send is a no-op or the caller's existing monitor
  reports unavailability. Re-resolving the name inside `process.send` would
  leave a race that converts an ordinary restart into a caller crash, or asks a
  replacement while still monitoring its predecessor.
- **Wrapper comments narrate ownership handoffs.** The module story names why
  the guard, observer, and custodian are separate; comments at publication and
  adoption say what becomes safe after each acknowledgement. Do not reduce
  this to comments which merely restate a `spawn`, `send`, or monitor call.
- **A park is bounded by the configured window *and* by the call's own
  budget deadline, and the deadline is re-read immediately before the
  consuming commit.** The second bound is not politeness: the broker's
  ledger refuses a reservation past `deadline_ms`, so a re-clearance
  after that instant is a `BudgetRefused`, not a resumption, and holding
  a call past it would trade an honest "policy refused" for a confusing
  "deadline passed". The re-read is the same fact one step further in:
  the consume is a writer round trip, so a slice admitted just inside the
  window could otherwise commit `Consumed` on its way to a budget
  refusal, spending an approval on an execution that never happens. Both
  bounds are read from the session's own clock, which is why the seam
  must share it (spec §0.2). What the budget bounds is *admission*, not
  total elapsed time: a resumed call re-enters `reserve_budget` with its
  `CallSpec` unchanged and gets the original `wall_s`, so a parked call's
  lifetime is `park + wall`.
- **An approval buys exactly one re-clearance, of exactly one call.** The
  record's `CallScope` is checked — exact equality — before anything is
  spent, so a call that lost the claim to another call cannot burn the
  approval that other call is standing at; the consume is a CAS that must
  win *before* the grants compose into a policy; and the resumed call is
  cleared once, not retried in a loop — if the widened policy still does
  not satisfy the tool, the second refusal stands in band. Only a call
  whose denial digests to the record's own id can ever hold the claim, so
  "one call" is always a call wanting the same thing on the same strand
  through the same tool, and the grants it spends are the ones a human
  chose rather than its own. A lost CAS, a lost claim, a decode failure,
  a denial, a closed window, a passed budget deadline, a disconnected
  client, an unanswering hub and a crash all end in the same in-band
  refusal.
- **Asking another process a question never kills the asker.**
  `process.call` exits its *caller* on timeout rather than returning an
  error, and both questions this package asks on a parked call's own
  effect process — `gateway.attached` once a second for the length of the
  park, and `escalate.borrow` once per refusal — would therefore turn a
  merely slow answer into a dead tool call, settled by the driver as a
  death with no stated reason where the seam's doc promises an in-band
  policy refusal. Both send and select by hand instead, watching the
  callee's monitor: absent, dead, dying mid-answer and too slow all
  degrade to "nobody is there", which un-parks the call and settles it.
- **Compaction is answered by these seams, with the strand's own notes,
  and no provider is asked.** `compaction_hooks` answers every
  compaction's structural decision `VerdictSupplied` with the checkpoint
  `client/checkpoint` builds — the window header, the `agent/{strand}/`
  cells, the operator's instructions — and no usage, because nothing was
  billed. It declines a branch summary (notes say nothing about an
  abandoned branch, and nothing asks for one) and a checkpoint whose
  registers would not read (a declined threshold compaction leaves the
  run alive; publishing a false "no notes" would not be recoverable).
  `VerdictGenerate` is never selected: the machine's generate path is a
  frozen contract the simulation still drives, and a `SummaryRequest`
  reaching `dispatch` is refused terminally, since no prompt exists to
  make one with. The M3 demo installs *these* hooks over its scripted
  provider — it has no `demo_hooks` of its own — so the `CompactionEntry`
  it asserts on is the hook-supplied checkpoint production code
  published.
- **The reminder and the tool read the threshold's own numbers.** The
  `context` slot appends the notes reminder once a strand's context
  passes `checkpoint.reminder_point` — one reserve below the cut — and
  `context_remaining` answers from `checkpoint.remaining_seam`; both
  re-project the strand through `runtime/hooks.project` and price it
  with `hooks.context_tokens`, never from the message list in hand,
  because the fold has to skip what a compaction carried or it reads the
  pre-compaction usage and fires forever. The window is
  `wiring.strand_window`'s, the strand's own. Asked and told are one
  number.
- **The reminder is transient.** It is a transform on one request's
  messages, never an entry: a crash re-projects and re-decides, and the
  tree never holds it. `a_near_limit_request_carries_the_notes_reminder_test`
  pins both halves — that the request carries it inside the band and
  that the durable projection does not.
- **Role follows identity, and the role is derived at dispatch.** An
  `effects.RequestSpec` carries no strand name and one wiring config
  serves every strand, so `wiring.request_target` asks the *captured
  identity* which role it is on: the first routable role in canonical
  order (`main`, then `subagent`) whose usable chain **head** equals it,
  ties to `main`. A match dispatches `ForRole`, so the gateway walks that
  chain inside the one attempt and a rate-limited head costs a fallback
  rather than the machine's retry ladder. No match dispatches
  `ForResolved` on exactly the captured identity. Both answers are a pure
  function of durable state and boot configuration, which is what makes a
  post-crash re-attempt choose what the original attempt chose — recovery
  orphans an in-flight request and re-attempts it, it never re-dispatches
  one. There is deliberately no per-request rerouting, no mutable role
  registry, no health tracking and no sticky chain position: the head is
  tried first, every time.
- **A deferred poll is always `ForResolved`.** The handle belongs to the
  identity that minted it and ORCH-L4 validates the settlement against
  exactly the captured `{provider, model_id, api}`, so a poll that walked
  a chain would fetch a continuation nobody issued. The mirror cost is
  written down in `protocol-change/009`: a *generation* settled by a
  fallback target that returned `Deferred` fails the same check and drains
  as failure. Nothing settles `Deferred` today.
- **A catalogue entry's `thinking` seeds a strand; it never overrides a
  dispatch.** The per-turn level is absolute at dispatch and travels as
  the walk's overlay onto *every* target attempted, so a fallback cannot
  answer at a smaller reasoning budget than the head was asked for.
  Where the entry's level does take effect is strand *creation*, at all
  three points and by one lift (`wiring.strand_thinking_level`):
  `serve.seed_thinking` for `main`, `gateway.seeded_thinking` for
  `fork`/`create_strand`, and `agency.child_configuration` for a spawned
  child. `set_config model_name` deliberately leaves `thinking_level`
  alone — switching model is not a request to un-raise a budget somebody
  raised.
- **A spawned child's model is chosen once, at creation.**
  An explicit `SpawnRequest.model` selects a catalogue identity and its seed
  thinking from `agency.Config.models`; an unknown name refuses before any
  child state is written. Omission uses `Config.subagent_model`, which
  `client/serve` fills from the gateway, or inherits the parent if unrouted.
  The durable seed precedes the brief, so recovery with only that seed or
  with a completed lineage cell never resolves the choice again. The spawn
  receipt reads the child's current configuration. Existing role fallback
  and vision routing still apply to later requests.
- **Model facts follow the identity, not the configured role.**
  `wiring.Config.facts` is an `identity -> #(ResolvedModel, api)` seam
  `client/serve` builds from the catalogue, and it is what makes a strand
  switched off-route honest: admission is answered **per query** from the
  query's own configuration, the compaction threshold's window is the
  *strand's*, and an off-route dispatch target carries the switched-to
  entry's counts. The api half matters as much as the counts — it is
  captured durably into the generation intent and is what ORCH-L4 later
  validates a deferred handle against, so a boot-frozen answer named the
  main entry's dialect for a strand switched to the other one. Only an
  identity the catalogue does not know falls back to `Config.api` and the
  two `fallback_*` counts.
  For `OpenAiResponses`, `serve.adapter_api` uses the adapter's
  `"openai-responses"` constant for both the resolved settings and
  `catalogue_facts`. The client listing carries the distinct dialect through
  its existing open string; neither the wire version nor the durable
  `{catalogue-name, model_id}` identity changes.
- **Subscription profiles select credentials, never endpoints.** Catalogue
  validation requires `auth = "codex"`, bounds the profile name, and refuses
  API-key and URL fields. `codex/transport.validate_request` admits only the
  relative `POST /responses` shape with its fixed non-secret headers. The
  native profile owns token and signed subject binding; the bearer reaches
  only the fixed public Responses HTTP authorization boundary. Control events,
  durable messages and logs carry no token or account subject. Missing plan
  permission is explicit; an identity-only login cannot authorize inference.
  Native and installed Codex CLI credential stores remain separate.
- **The native subscription worker lives through HTTP drain.** The HTTP owner
  monitors the worker that prepared it even after begin. `codex_bridge` therefore
  monitors that owner before begin and keeps its creating worker alive until
  the owner exits. Its surviving Weft scope independently retains cancellation
  and drain proof; a normal worker return cannot cancel a still-admitted stream,
  and an abnormal native exit cannot become a clean scope exit.
- **A checkpoint never publishes a blank.** A strand with no notes is
  told, in the checkpoint, that it wrote none and where notes go; a
  checkpoint whose inputs would not read is declined rather than
  rendered from an empty board. Neither shape can replace a window with
  nothing, or with a false record of nothing.
- **The `before_compact` note lands in the checkpoint.**
  `runtime/strand_runtime` asks `Hooks.compaction_note` at the structural
  decision and appends every block after the harness's own text and the
  strand's notes; `extension/hooks.note_block` frames it for the model
  reading its next window, not for a summarizer. Still never a veto, and
  still under the replay rule: the decision is transient until the
  publication commits it.
- **The operator's `compact` instructions reach the checkpoint from the
  operation's durable state**, not from the preparation:
  `StructuralPreparation` has no field for them, because the preparation
  is the *input* the decision hook froze and the instructions are a
  property of the operation that asked. They are quoted in the
  operator's own words, in their own fence.
- **A manual `compact` cuts where an automatic one cuts.** The hub's
  preparation goes through `runtime/hooks.preparation` — the same
  builder the threshold and overflow hooks use — against the run's own
  settings snapshot.
- **The server has two supervision tiers, and the line between them is
  reachability.** A child under `Instance.services` — the commit
  forwarder, the Agency holder, the escalation holder, the scratch
  store, the rule scanner, the scheduled-heartbeat scanner, the
  search-index holder and its commit subscriber, the gateway hub —
  is addressed by
  a reclaimable reference, so a replacement binds the same address and a
  crash costs hints and the sockets already attached to the old hub
  rather than the server. The helper pool, the broker, and the summary
  sink are captured *by value* into closures built during the boot, so a
  replacement would be unreachable by everything already holding the old
  handle: restarting one leaves a server that looks alive and refuses
  every call, and failing closed is the posture the effect plane wants
  anyway. Those are fatal, along with the session tree, the listener,
  and the service supervisor once its own budget is spent.
- **A plane nobody configured costs nothing, and says so.** A
  `loom.toml` with no `[[rule]]` starts no scanner at all — not a
  scanner holding an empty list — and logs `rules.none`; a configured
  one logs `rules.loaded` with the count and the names. A `loom.toml`
  with no `[[schedule]]` takes the identical posture: `schedules.none`
  or `schedules.loaded`, no scanner started or a supervised one holding
  exactly the configured list. This is the `codemode.unavailable` line's
  reasoning applied again: an operator who configured something and
  sees no effect must have a line to reason from, and a host that
  configured nothing must run exactly the processes it ran before the
  feature existed.
- **A dormant rule is byte-absent from a context, not merely cheap.**
  Rules live in the configuration file, fired-marks and cursors live in
  reserved registers, and neither is an entry — so nothing a rule
  contains can reach a projection until the scanner commits an
  injection. The projection tests assert exactly that, in both
  directions.
- **Recall is a projection with no authority, and the wiring says so
  three times.** An index that will not open costs the `history_search`
  tool and one log line, never the boot. A holder that crashes is
  restarted and reopens the file. A sync that fails leaves the durable
  cursor where it was, so the next commit's poke retries it. Nothing
  about a session's correctness depends on the index being right, which
  is what lets every one of those failures be quiet.
- **A fatal death is an orderly shutdown, not a side effect.** The host
  traps exits, so a child's death is a message: it runs the whole
  teardown — listener, services, runtime (which releases the writer
  lease), broker, pool, sink — *before* reporting, and the entry point
  exits nonzero afterwards. The one case this cannot cover is the
  storage actor's own death, because it is the connection that would
  delete the lease row.
- **Only the host tears a booted stack down.** `serve.shutdown` asks the
  host (`host.retire`) and waits for its exit; it never runs a teardown of
  its own. Two concurrent teardowns cannot both hold the runtime's drain
  witness, and the one without it returns before the other has released
  the lease, which is how a boot straight after `shutdown` once found the
  old incarnation's lease. `open_instance` still leaves the close to its
  caller, which is safe only because nothing that close stops before the
  runtime is a fatal child.
- **The entry point has two output channels, and the split is
  deliberate** (§3.4). **stdout** carries the startup banner and nothing
  else — the ephemeral port, the token path, the prompt digest — because
  that is this process's contract with whoever launched it and a
  supervisor script reads it with `head -1`. **The log stream** carries
  everything about the running system, as JSON, one event per line, all
  of it correlated to the session. A *usage* error is on neither side of
  that split: it belongs to the person who mistyped a flag, before there
  is a session to correlate anything to, so it stays on stderr with the
  usage text. Everything downstream of a successful flags parse — the
  boot failure, the SIGTERM stop, a fatal child, an absent code-mode
  toolchain, a prompt-pack warning — is a log line.
- **The handler is installed before anything can fail.** `main`'s first
  act is `handler.install`, so no line of a boot lands on the VM's
  default text formatter; `LOOM_LOG_LEVEL` sets the threshold and an
  unrecognised value falls back to `info` rather than refusing to boot.
- **Only an entry point installs the signal handler.** `wait_for_sigterm`
  replaces the VM's default `erl_signal_handler`, whose answer to
  `SIGTERM` is an immediate `init:stop()`, so `boot` never touches it —
  `main` does, through `host.relay_sigterm`, and a test that boots a
  server leaves the node's signal handling alone.
- **`remember` writes typed notes and the notes index is derivable.** A note
  has a title, a description, a kind and text, and the seam rebuilds the
  `loom-memory.notes` index beside the store after each commit. `[memory]
  inject` defaults to `notes`, which injects that index (1 KiB cap, its own
  fence `loom-notes`, wrapped at injection time) and nothing when the index is
  absent. `serve.with_memory_source` joins the memory store to the history
  owner's sources, which is what makes `history_search kind=note` find it.
- **The proposal queue is written only by a person's decision.** `proposals`
  owns the queue under `proposal/<id>` in the domain's memory store and the
  host-owned `loom-rules.md`. The file is written only by an approved decision, and only
  after the digest recheck and, for a replacement, the unique-match recheck.
  The workspace's `AGENTS.md` and `CLAUDE.md` are never targets. The prompt
  carries the file last, in an `origin=approved-proposal` fence bounded at 16
  KiB, and it reaches new sessions only. Reading and deciding proposals are
  owner-only commands, and a `propose` call never raises an approval,
  escalation or file write.
- **A read with neighbours goes through the same checks as a single entry.**
  `client/internal/shared_history` answers `read` with `around` 1..5 by
  walking a window of descriptors (before via `history_source.before`, after
  via `page`) through the same fragment, validation and membership path as a
  single entry, one entry per mailbox turn; its reply is a list. Both recall
  seams are wrapped in `history_bridge.counted`, which logs
  `memory.search_called` (`scope`, `hits`, `note_hits`, never the query).
  `history.seam_with_logger` and `history.seam_for_with_logger` inject the
  logger; `seam` and `seam_for` log through the Erlang logger.
- **One module maps the tool's recall vocabulary to the index's.**
  `client/internal/history_bridge` maps `tools/history` queries and hits to and
  from `events/search`; both `client/history` (the per-session holder) and
  `internal/shared_history` (the domain owner) use it.

## Shipped fixtures run the daemon with an isolated home

Every fixture that launches the real `bin/loomd` named by
`LOOM_BOOTSTRAP_E2E_SERVER` reads that variable through
`test/support/shipped_server.from_environment`, never through `getenv`
directly. It returns a generated launcher script under
`build/shipped-home-<hex>/` that exports `HOME` as an empty private
directory, `XDG_CONFIG_HOME` inside it, and `GIT_CONFIG_GLOBAL` naming a
generated `Loom Fixture` identity, then execs the real server with its
arguments unchanged. A symbolic link to the server's sibling `loom-exec`
sits beside the script, so the launcher still passes `--helper` and
`test/support/enforcement.probe` still finds the helper. The daemon reads
the operator's `~/.claude/settings.json` hooks, home skills, installed
extensions under `~/.loom/extensions`, home guidance files, and global Git
identity from `HOME`. Before this, a developer's own hooks ran inside
fixture sessions and failed them on macOS, while `signoff/linux` passed
only because its container has no `~/.claude`. The test VM's own
environment is left alone: `git_identity_test` and other suites in the
same VM read it, and `os:putenv` would change it for all of them. A new
shipped fixture takes its server from `shipped_server.from_environment`.

The headless `loom_run_test` and `loom_acp_test` fixtures also use
`test/support/native_fixture.with_directory`. It allocates their private root
and `state` endpoint before the managed body starts. The body keeps its own
receive subjects and all session assertions. After success, assertion failure
or its managed deadline, the fixture calls `remote_daemons.retire` outside that
deadline and witnesses the recorded PID/birth identity's departure before
reporting the body outcome. Session hangup alone intentionally leaves the
per-user daemon running, so it cannot serve as native fixture teardown. The
existing EUnit deadlines leave room for this retirement. A killed test VM
cannot run this in-VM teardown. Native-process regressions exercise all three
body outcomes and clean up their own children even under the negative control.

## Shipped recovery observations

The reservation and identity recovery fixtures keep lifecycle mutations on
their original control connection. `test/support/daemon_observation` opens
one authenticated connection per lifecycle wait, using the fixture's original
endpoint and epoch. Its handshake and every `GetSession` read share the same
fifteen-second deadline. A transport failure ends that wait; it never retries
a retired control owner. Closure is requested before the observation outcome
is checked, and no probe launches another daemon. Mutation replies retain
their existing unknown-outcome semantics.

## Closure ownership at process boundaries

`hookserve.wire` binds each prior hook or tool function before composing its
wrapper. Capturing the enclosing `Hooks` or `ToolSurface` would copy unrelated
slots into every supervisor and worker that receives the effects. Likewise,
`wiring.compaction_hooks` captures the session for projection, and
`gateway.tool_output_observer` captures only event identity fields from
`ToolRun`. Their regression tests vary unrelated record contents and compare
flattened callback sizes; the size probe is confined to test support. See
[the daemon memory investigation](../../docs/design-notes/daemon-memory.md)
for the isolated workload measurements and their limits.

The session socket projects a resolved `Attachment` into a private authorization
record before creating its long-lived handler and gateway callbacks. That
record retains the binding, parser permit and registry handle; the resident
instance and runtime effects are no longer transport-owned. Authorization
still rechecks the original epoch, incarnation and credential on the registry.

The value the daemon manager holds per resident session, and replies to an
upgrade with, is `serve.Resident` rather than `serve.Instance`. The manager is
generic in that value and reads none of its fields: it calls only the
assembly's `fatal` and `drain`. So the narrowing is a change of the type the
daemon instantiates, not of the slot lifecycle. `owned_assembly_test` pins the
projection against a real assembly, and `runtime/drain_test` varies an effect
graph and checks that `api.draining` does not grow with it.

The daemon manager projects its command subject and assembly callback before
constructing the persistent instance host's builder. The host keeps that builder
after publication, so capturing the manager book would retain earlier resident
instances. Domain builders likewise capture only their projected callback and
source lookup. `daemon_manager_test` opens three real host pairs with large runtime
payloads and checks that host state stays bounded while publication and ordered
shutdown still succeed.

## Idle assembly actors hibernate

A session's weft actors take `runtime/residency.hibernate_after_ms` — one
constant, thirty seconds — and no site overrides it: `escalate`, `agency`,
`rulescan`, `jobs`, `scratch`, `history`, `internal/shared_history`,
`extension/hosts`, `advisor`, and the counters actor inside `hookserve.wire`.
`erlang:hibernate/3` sweeps and then shrinks the heap block to the live data,
so a parked session gives back the working heap of its last turn.

`runtime/strand_runtime` takes it too, and it is the one worth the most: it
holds the largest `Effects` heap in the assembly. It used to be out of reach
because it re-armed its checkpoint poll every 200 ms unconditionally. The poll
now runs at two periods — 200 ms while an operation is open, two minutes
between turns — so a parked strand's mailbox is quiet for four times the
residency interval while the doorbell-loss backstop is kept at the longer
period. `packages/runtime/CLAUDE.md` has the liveness argument and the reason
the chain only ever replaces itself.

Two kinds of actor are deliberately left awake, and the reasons are
load-bearing rather than oversights. The **gateway hub** ticks
`MaintainTransfers` every second through `actor.periodic`, which is a property
of the actor rather than of a `Next`, so a handler can neither cancel nor
re-time it and the receive timeout can never expire; reaching it needs either a
cancellable tick in weft or a `weft/state_machine` whose periodic timeout
belongs to the step. The **commit forwarders**
(`gateway.commit_forwarder`, `history.commit_pull`,
`history.supervised_shared_commit_pull`) and `serve`'s owned publication child
are stateless `Nil` processes: nothing to reclaim, and a wake sweep would land
on the hot path of every commit.

Hibernation returns garbage only. The live set it leaves behind is dominated by
this assembly's per-process copies of `Effects`, so this is a complement to
sharing that value and never a substitute; the measured local yield is 3 to 5%
of an idle six-session assembly across runs, and the yield on the installed
daemon is unmeasured. `client@assembly_heap_census_test` observes it — it
confirms `erlang:hibernate/3` through `process_info` rather than assuming the
interval fired — behind `LOOM_ASSEMBLY_HEAP_CENSUS`, and with a
`scripts/serial-tests` line because it differences `erlang:processes/0` and
suspends what it finds.
[The daemon memory investigation](../../docs/design-notes/daemon-memory.md)
carries the tables and the rerun command.

The advisor publishes `events/bus.GoalChanged` on `Outputs` only after
`put_reserved_fact` or `delete_reserved_fact` successfully returns for
`advisor.goal_key`. Guard and cursor writes publish no goal invalidation.
The gateway relays it as an uncorrelated `goal_changed` with an empty body,
through the same subscribed-peer delivery and authorization as other pushes
(protocol-change/056). A phase edge is not evidence that the asynchronous
goal evaluation has written its cell. `goal_e2e_test` holds the review's
provider response until the primary settles and an attached client reads
Active, then proves that satisfaction is notified without a primary wake.

## Held input and goal delivery reading path

For the #583 paths merged at `8b3455493`, the module `## Flow` comments name
local entrypoints and their owned helpers. `advisor.store_goal` and
`clear_goal` reach `write_cell` and `delete_cell`; only their successful
writer replies reach `goal_written`. `gateway.handle` relays the notice through
`push_to_subscribed` and `deliver`, preserving subscribed-peer authorization.
A bounded goal read refusal can keep the connection attached, so clients
must invalidate the observation on the correlated refusal itself.
The [delivery reading guide](../../docs/architecture/delivery.md#reading-the-held-input-and-goal-paths-in-gleam)
connects these paths to held queue projection and shared request ownership.

## Deep Docs

- [docs/architecture/codex-subscription.md](../../docs/architecture/codex-subscription.md)
  — the opt-in helper, credential, request, and drain boundaries and the
  remaining live interoperability and support gates.
- [docs/architecture/orchestration.md](../../docs/architecture/orchestration.md)
  — the runtime surface the hub dispatches onto.
- [docs/architecture/durability.md](../../docs/architecture/durability.md)
  — seqs, write-once rows, and why the event stream needs no side index.
- [docs/spec-gaps.md](../../docs/spec-gaps.md) — "From WP-L (`client`)":
  the historical client gaps and their dispositions, including the now
  shared compaction/navigation admission and brief-less strand creation.
- [protocol-change/007-escalation-carries-the-action.md](../../protocol-change/007-escalation-carries-the-action.md)
  — why `escalation` carries the tool, the action digest and a bounded
  argument preview, why `approve` echoes them, and the rendering rules
  that bind any client showing a preview.
- [docs/design-notes/agent-comms-and-system-prompt.md](../../docs/design-notes/agent-comms-and-system-prompt.md)
  — Part B: the pack's sections, the stability contract, and why
  the prompt is pinned rather than re-derived.
- [docs/review/m5-agent-comms-judgment.md](../../docs/review/m5-agent-comms-judgment.md)
  — change items 5 and 6, which the sandbox wording and the
  pin-around-the-lease ordering follow.
- [docs/architecture/code-mode.md](../../docs/architecture/code-mode.md) —
  the pipeline `client/codemode` wires, and what each layer confines.
- [packages/codemode/CLAUDE.md](../codemode/CLAUDE.md) — the pipeline's
  own package.
- [docs/architecture/memory.md](../../docs/architecture/memory.md) — the
  store, the pipeline, the lease rules, the lifecycle worker, the digest
  injection and the erasure cascade's rewind-on-drop (#124).
- [docs/design-notes/compaction-and-memory.md](../../docs/design-notes/compaction-and-memory.md)
  — Stage C0: which seams were inert, what each hook now decides from,
  and the cache arithmetic the summary request's shape follows.
- [packages/prompt/CLAUDE.md](../prompt/CLAUDE.md) — the pure half:
  the pack format, the renderer, the summarization pack, and what
  `Environment` may never grow.
- [docs/architecture/advisor.md](../../docs/architecture/advisor.md) — the
  advisor strand: why it is a peer rather than an Agency child, the feed's
  cadence and its coalescing backpressure, the three verdicts and the guard
  that rations them, the two cells, and what is deferred.
- [packages/tui/CLAUDE.md](../tui/CLAUDE.md) — the other end of the wire.
- [Root CLAUDE.md](../../CLAUDE.md) — repo ground rules and the doc graph.

The worktree observer enumerates tracked status separately from untracked
files. Its untracked query excludes only Loom's canonical generated
`.codemode` directory and the legacy `.blobs` directory before enumeration,
so toolchain caches cannot consume the observation budget. Nothing writes
`.blobs` any more; the exclude covers workspaces an earlier release used.
Tracked changes under those directories still appear. Both outputs retain NUL-framed path identity and the existing
read-only broker, deadline and byte bounds; no repository ignore file is edited.

The untracked query also passes `--directory --no-empty-directory`, so a wholly
untracked directory is one record ending in `/`, observed as `metadata_only`
with no patch, and a tool home of thousands of files costs one short record.
Only loose untracked files get a patch. When the attached directory is itself
wholly untracked, Git answers with that directory alone, and the observer
repeats the query without `--directory`. A listing past `status_byte_limit` is
cut at its last whole record and the board reports `limited`; the tracked
changes are never lost to it. A tracked status past the bound is cut the same
way.

Session assembly keeps `.codemode` out of the operator's own
`git status` without editing a repository file either: `prepare_directories`
writes `workspace_policy.ignore_everything` as `.gitignore` inside each, where none
exists. An ignore file inside an untracked directory hides the directory
itself, so no git metadata is resolved, and a linked worktree needs nothing
different. An operator's replacement file is left alone. `$TMPDIR` under
`.codemode/tmp` is therefore the persistent scratch the `bash` description
names: a clone or a download a later call reads goes there, never into the
repository and never into `LOOM_SCRATCH_DIR`, which the helper removes when
its execution retires.

## Child run lifecycle

The Agency keeps immutable `lineage.Lineage` for addressing and spawn replay,
while `runtime/child_run.Run` stores each operation's owner, deadline and stop
cause. `current_peer` selects active or latest work; old handles still read
operation-keyed results. `send` delegates idle admission to `api.send_to_child`,
which commits budget and owner with the new operation. Explicit budgets are
refused for busy children. Parent reaping matches the current run's owner and
records its cause before requesting an exact-operation abort. New cancellation
decisions do not update legacy `Lineage.reaped`. Proposal 042 records the wire
and storage contract; `docs/review/child-run-lifecycle.md` records the remaining
schedule and legacy held-rule policies.

## Connection admission configuration

`daemon/limits` validates positive `max_connections` and
`max_reserved_message_bytes` settings in the same `[daemon]` table as optional
`profile` and boolean `ui` (default false). Both `catalog` and daemon startup
use that parser. `daemon/main.prepare_startup` captures the web-view choice
and connection limits from one read; `--ui` enables the view even when the file
says false. The production entrypoint carries the resolved configuration into
UI construction and listener publication. `daemon/main`
loads the last explicit startup configuration before preparing the root;
session-specific configuration cannot alter a live root's limits. The root
captures the limits in its handle and accounting state, and the control hello
reports those captured values. Count and byte refusals name the exhausted
setting before parser activation. Existing transfer, cancellation and DOWN
accounting remain the owners of capacity release.

## Async collaboration (protocol 048)

`async_runs` is a session-owned weft actor. `Launch`, `Inspect`, `Reported`,
`Sweep`, `Recover` and `AbortOperation` manage durable execution records and
volatile scopes. `async_codemode` captures source, policy, grants, a fixed
deadline and a distinct broker step. `execution.receive` reads the bounded
durable input journal. `Finished` requires scope and owned-child drain proof;
restart records `Lost` and retries child cleanup without replaying a program.
Once a terminal phase is saved, the service sends the launching strand a
`client/notice` completion notice, except for an owner's cancel, an
operation abort and a session stop. `Wiring.heartbeat_ms` (the jobs
policy's) drives the same minute-sampled idle heartbeat the jobs actor
runs, over `Starting` and `Running` executions.

Agency serializes `SpawnChild`, `WorkflowChild` and `PeerRequest`; `Borrow`
keeps blocking waits outside that mailbox. `workflow_ledger` fixes a named
run's version/input and a named step's assignment/call site before admission.
`workflows` binds the current async custody. The immutable initial child
operation is committed with admission, so interrupted lineage publication
cannot select a later unrelated run.

`peer_mail` owns exact directional grants and atomic receipts in reserved
`client/peers/` facts. `peers` exposes `peer_roster`, `peer_send`, `peer_describe`
and the cap router. `daemon/main.peer_directory` resolves only residents and
reads saved metadata without opening stores. `Assembly.build` receives the
small manager handle; resident values carry an address-only peer endpoint.
The owner/epoch-checked `peers.link` and `peers.unlink` controls are the only
grant mutation surface. Owner-only `peers.inspect` reads one resident strand's
outgoing links and recipient-owned incoming grants. The `Grants` Agency command
returns incoming wake policy, while outgoing rows combine catalogue metadata
and the exact target strand's wake policy. Inspection sorts both directions
under one opaque cursor and keeps every serialized reply below 60,000 bytes;
pages are fresh observations. Unavailable recipients remain visible without
opening saved stores. Owner-only `peers.send` reuses the normal sender and
recipient handlers after checking the daemon epoch. It selects a resident source
strand but cannot bypass links or supply provenance metadata. Communication
grants confer no lineage or custody.
`peer_mail.Link` enforces 64 outgoing links per source strand before writing the
source index. Replacing an exact link at the limit remains idempotent.

Default peer links (protocol-change/077). `client/peer_defaults` decodes the
`[peers]` table (`default_links = "off" | "same_owner"`, `default_wake`),
strictly, and `catalog` validates it with every other table; `daemon/main`
captures it once at startup in `Config.peer_policy` and never rereads it. The
daemon hands each session `peer_mail.Defaults(policy, eligible)` through
`serve.Settings.peer_defaults` and `agency.Config.peer_defaults`; `Agency`
calls `peer_mail.handle_with`, and `handle` is the same with `no_defaults`.
`eligible` is `manager.unshared_sessions`, a registry read of the active
sessions with no membership row (resident or not, at most 256, from one `access.membered_sessions` query and the catalogue pages), evaluated at
each admission and listing. `peer_mail.implicit_wake` is the only place a
default link is decided (same_owner, both strands `main`, different sessions, no
denial, both sessions eligible), and delivery, `Roster`, `Links` and `Grants` all
use it: an explicit grant decides alone, a default delivery commits under the
guard that neither a grant nor a denial exists. `Revoke` and `Unlink` record
`client/peers/denial/<digest>` for a `main` to `main` pair and `Allow` and `Link`
clear it, each in one `api.edit_reserved_facts` transaction. Default rows carry
`default: true` in `Links`, `Grants` and `peers.inspect`; roster rows carry
`running`. `peers.send` queues a send to a closed recipient that its owner holds
(`peer_mail.NotOpen`, the next paragraph and the peer mail reach paragraph below)
and refuses one that no catalogue holds with `peers.not_running`; nothing opens a
session. Default entries share the 64-link bound after the explicit ones. A new `[peers]` key means `peer_defaults` and its test.

Sender outbox (protocol-change/078 addendum). `peers.send` records each message
in the sending session before it asks the recipient: `peer_mail.OutboxClaim`
writes `client/peers/outbox/<digest(strand, session, id)>` `pending`
(`put_reserved_fact_expecting`, expecting absent), the inline attempt runs, and
`OutboxSettle` flips the row to `admitted` (receipt) or `refused` (reason), and
rewrites a `pending` row only when its `wait` (`OnOwner` | `OnOpen`, stored as
`wait: "owner" | "open"`, absent in an older row and read as `OnOwner`) changes. An
unreachable owner is the typed failure `peer_mail.Unreachable` (`Endpoint.call`
and `Directory.resolve` answer `Result(_, peer_mail.Failure)`, where `Refused(reason)`
is a definitive answer), which a local endpoint never returns; `peers.send` then
leaves the row `pending` and returns
`{"state": "queued"}` (`peers.queued`, `peers.is_queued`), and the router
answers a program with the denial `peer_queued`, carrying the answer's own note,
because `cap/peer.send` is typed to a receipt. `peer_mail.NotOpen` is the third
failure: the owner holds the session and it is not resident. It is queued the same
way, as `peer_outbox.NotOpen` and `peers.queued_unopened` with
`peers.queued_unopened_note`. `client/peer_outbox` is the pure module (row, `claim`, `room`,
`settle`, `expire`, codec); `client/internal/peer_outbox_store` applies it to the
store inside the Agency actor; `OutboxDue` also refuses rows pending over an
hour, with `peer_mail.unreachable_reason` for a row that last waited on its owner
and `peer_mail.not_opened_in_time_reason` for one that last waited for an open
(`peer_outbox.expiry_reason`). `client/peer_outbox_drain` is a
`weft/state_machine` (`Idle`/`Waiting`) with one named timeout
`peer-outbox-drain`: a pass at session open, then every `retry_interval_ms`
(5000) while any row waits on an owner that did not answer, and a doubling
interval up to `max_retry_interval_ms` (300000) while every owed row waits for an
open (`backlog_of` decides from the list of outcomes, so the order of the rows
does not matter; a session that did not answer or is saved is asked once per
pass; `State.interval_ms` is the interval in force), no timer when none
is owed. The doorbell cannot say which row it announces, since the machine's own
settles ring it, so a new row waits for the next tick. It is
built from a `peers.Wiring` and an injected `after`, reads rows through
`OutboxDue`, and attempts each through `peers.resend`, which resolves through
`Directory.resolve` like `send`. `agency.Config.outbox_queued` rings it
(`peer_outbox_drain.poke`) after an `OutboxSettle(Unanswered | NotOpen)`; `serve` wires the
closure and adds the drainer beside the schedule scanner. Bounds: 64 rows per
strand (`outbox_full` when all pending, else the oldest finished row is evicted),
one hour pending, `Unlink` deletes the pending rows to the link,
the `peer.sent_receipt` router arm reads an admitted local row first. A refused row is replaced
by a repeat of its id. The drainer is not labelled with a `telemetry/owner` role
(roles are frozen by the protocol), so an ownership inspector reports it as
`unknown`. Tests: `peer_outbox_test` (pure), `peer_outbox_flow_test` and
`peer_outbox_drain_test` over `support/peer_rig` (two real runtimes behind a
scripted network, a fake timer wheel, a file-backed reopen; the rig's directory
answers `Resident`, `Saved` (`NotOpen`) or `Gone` (`Refused`), and any other
session is saved).

An owner's web page manages links through `daemon/ui_peers`: `run` executes a
`web_view/peer_links.Request` against `peers.inspect`, `peers.link` and
`peers.unlink_session` (also what the `peers.unlink` control calls), judges strands
and session identities again, resolves only resident sessions, and maps a refusal
to a fixed `Reason`. `ui_socket.peer_links_for` re-derives the page's owner at
each request, `peer_links_capability` hands the capability to an `Owning` page
alone, and `owner_accepts` alone admits events beneath `component.peers_path`.
`server.Attachment.peers` is the daemon's `peers.Directory`.

Attention feed (protocol-change/120). `client/attention_feed` builds one session's
`sessions.attention` row from one listing each of the ask and find prefixes, the
strand-state register and the last-result register, so a row costs a fixed number
of store calls: counts and short items for open owner-routed asks, open finds and
stuck strands (a non-main, non-advisor strand with no current operation whose last
result is a failed run), shed to 2,300 bytes in the order finds, stuck, asks,
oldest first, never reducing a count. A crowded row takes newest prefixes in
reverse eviction order, counting exact encoded item sizes and array commas
against the empty row's remaining budget. `peer_mail.AttentionFeed`, `AttentionRead`
and `AttentionSettle` are the Agency commands; `AttentionRead` answers the stored
record with its revision (the cell's seq) and `AttentionSettle` rewrites an open
record under that revision through `client/attention.settle`, which writes that
one cell only; `try_insert` retires settled records. `server.resident_rows` is the fan-out
`sessions.activity` and `sessions.attention` share. `daemon/attention_door` is the
walk of `attention.read`, `attention.close_find` and the home's answer: authority
from the registry (`forbidden` for an observer, `not_found` for a non-holder),
residency (`not_resident`), the record, state, revision, then for an answer
`core/attention_answer.check`, one `Prompt` to the asking strand through the
injected send, and only then the settle, so a refused delivery leaves the ask open.
`attention.answer` is a control command too (protocol-change/128): `server.dispatch`
runs `attention_door.answer` with a send made by `Config.strand_send`, which `main.listen_moving`
builds from `ui_socket.strand_sender` over its `gateway_of` projection, so a prompt
from the control socket and one from the home page are sent under one binding;
`server.answer_refusal` maps a refused delivery (`thread_send.Refusal`) to a code and
words that say whether the ask is still open. A test that builds `server.Config` names
a `strand_send`; `daemon_server_test.refusing_strand_send` is the default and
`fixture_answering` takes a real one. `ui_socket.answer_ask_for` and `close_find_for`
are the home's acts, and `server.home_attention` and `HomeAttachment.attention` are
the home's typed feed (`web_view/attention_feed`). `ui_socket.send_to_strand` and
`message_to_strand` take a strand; `send_message` and `message_to` stay the
main-strand defaults, and the gateway's `unknown_strand` is
`thread_send.UnknownStrand`. `sessions.saved_attention` reads the catalogue summary
(protocol-change/122) with `server.saved_rows`, the one read it shares with
`home_saved_attention`; an unreadable catalogue is `unavailable`, never an empty list.

`attention.dismiss_stuck` (protocol-change/131) is the third act of `attention_door`:
`dismiss_stuck` takes the owner or an Operator member (`held_for_acting`, the principals
that may retry), needs a resident session and sends `peer_mail.StuckDismiss(strand,
operation, by)`, which `attention_feed.dismiss_stuck` answers: the strand must be stuck
at that operation (`UnknownStrand` is `not_found`, `StaleFailure` and `DismissalLost` are
`conflict`) and `attention.record_dismissal` writes the `core/attention_dismissal` cell
`attention/stuck/<strand>` under the seq it read, succeeding without a write when the cell
already covers that failure. `attention_feed.feed` reads `attention.dismissals` and
`stuck_strands` leaves out a strand a dismissal covers, so `stuck.count` falls; a new failed
run has a new operation and lists again. `ui_socket.dismiss_stuck_for` (owner's home) and
`page_dismiss_for` (a session page) are the pages' acts, with `dismiss_outcome` for the
words. The catalogue summary has no stuck column, so a saved session's summary is unchanged.

Stuck items (addendum to 120) carry `reason` (the run's error code if it is a short
lower-case word, else `failed`), `retry_after_ms` and `failed_at` from the failed
response entry the run's leaf names (an assistant entry with `Errored`; any other
leaf gives no time), and `parent` from the `runtime/lineage` ledger; `Evidence` is
read once per row, only when a strand is stuck. `approval_evidence.read(runtime,
today)` adds `raised_at`, `network`, `policy` (`today_of` the session's base policy,
lent through `agency.Config.approval_today`, set from the assembled
`plane.census.base_policy` when `serve` starts the Agency; the Agency answers
`ApprovalRead` itself for that reason). The remembered-grants cell is read at each
read and a remembered full network makes the item `on`; a word that cannot be
exact (no policy, unreadable grants, loopback) is left out and `off` is never a
guess. The call and command inside a `code_mode` program are not read from its
source (a decoy would mislead) and the record holds none. `Overview` adds
`last_message_at` and `turn_started_at` (050 addendum), and `asks`, the count `attention.open_owner_asks` makes of the open asks routed to the owner (050 addendum on open asks), from one more prefix listing. `server.report_of` reads it totally into `Report.asks` (missing or malformed is 0), and `server.watches_of` narrows reports to `sessions.Watch` for the session page's sidebar.

`session.brief` (protocol-change/125): `client/session_brief` is the resident side
(`peer_mail.SessionBrief(since)`): one scan of main's last 80 message entries
(`of_window`), the roster from the strand-state and last-result registers, the goal
cell, shed to 12,000 bytes. `daemon/brief_door` is the walk: authority at any role
(`attention_door.held`), one `Allowance.reserve` from `ui_sessions.reserve_brief_read`
(six per four seconds per credential; `server.brief_allowance`), then the resident's
endpoint. `server.home_brief` is the home's typed read, `HomeAttachment.brief`.

`daemon/review_door` is the walk of `sessions.review` (protocol-change/123): the
registry's authority at the call (owner or an Operator member; `forbidden` for an
observer, as the Changes tab refuses one; `not_found` for a non-holder), residency (`not_resident` for a saved session or a
resident with no observation), one `Reach.reserve` from the credential's workspace
reads (the Changes tab's count, `ui_sessions.reserve_worktree_read`), then the
resident's own observation (`server.Config.worktree` projects `Resident.worktree`,
the `worktree_diff.capture_since` closure, which clears its Git calls through the
session's broker in its sandbox) in a weft run with a 14 s deadline. The board is
decoded with `worktree_view.decode` and built into a `web_view/review_feed.Review`;
a failure is `unavailable` in fixed words, never the observation's text. The daemon
runs no Git and reads no workspace byte itself (Rule Zero). `server.home_review` is
the home's in-process read; the control socket spends from the web view's allowance
when `config.ui` is set and from none when it is not.

Epoch-checked `sessions.activity` (`protocol.SessionActivity`)
takes 1 to 24 distinct canonical ids and reports what each resident is doing.
The owner is answered for any id; a member only for ids its credential holds a
membership in (`held`), the rest dropped as unknown ids are.
`server.activity` resolves each id through `manager.resolve`, which answers only
for `Running` slots, so saved or unknown ids are omitted and no saved store is
opened. It then calls the read-only `peer_mail.Overview` command on every
resident concurrently from the control socket's process, in one `weft` run
under a 2,000 ms deadline; any outcome other than an answer becomes a
`{"session_id","state":"unknown"}` row. `Overview` runs in the recipient Agency
actor and derives `state` (`needs_you` for a pending escalation or a failed,
stopped main; else `working` when any strand has a current operation; else
`idle`), counts, main's last run outcome, final assistant text, model, and at
most four glances whose operation is still current, `main`'s first when it
has one and the others newest first. The recipient bounds its
row to `peer_mail.overview_row_bytes` (2,300) by shedding glances from the
end, so `main`'s is the last to go, then the
message; the server re-checks 2,400 bytes per row and 60,000 per reply.

See [async collaboration](../../docs/async-collaboration.md) for bounds and
recovery semantics, [Protocol 049](../../protocol-change/049-peer-inspection.md)
for the read-only owner inspection extension, and
[Protocol 050](../../protocol-change/050-session-activity.md) for session
activity.

Input readiness is separate from the execution phase. `Ready` publishes an
immutable endpoint set and idle interval; `SendTo` journals a named value only
after that endpoint is ready. `ReceiveEnveloped` returns its sequence, endpoint
and value for satellite-side typed dispatch. Legacy `Receive` registers raw
`default` readiness. `Progress` and `Delivery` update bounded volatile
observations, exposed with lifecycle through `Check` and lost on service restart.
The eight-live session ceiling is complemented by 32 cumulative launches per
initiating operation, reconstructed from durable records during recovery.
Typed idle expiry closes admission and reaps the execution; successful callback
delivery alone resets its idle anchor. The fixed wall deadline remains separate.

`peer_mail` stores plain message text with `PeerOrigin(session, strand)` bound
by the sending harness. The receipt separately retains observed metadata.
The entry codec and provider projection preserve peer attribution after replay.
See [async architecture](../../docs/architecture/async-collaboration.md) for
custody, readiness, delivery and exclusive invocation boundaries.

The Agency's `frame_message`, `frame_brief` and `child_notice` build their
head, foot and contract lines from `session_view/strand_framing`, the one
definition the hosts also strip. Protocol-change 059's reader draws `StrandOrigin` and the writer sets it
in the same release: `agency.brief_message` and the
`agent_send` payload carry `Some(StrandOrigin(caller.strand))`, set from the
authenticated caller and from nothing a model emitted, with the framed text
unchanged. The origin is attribution only. `vision.image_bearing` retains
image access across a sibling message in this strand's projection, and
`harness/admission.image_bearing` also covers an image admitted earlier in
the same run; `vision_test` pins that image-then-sibling order, and
`agency_test` pins the origin for briefs (with and without a result schema),
downward sends and upward reports.

MCP layer retirement fixes one monotonic proof deadline before issuing stops.
Each parallel collector passes only the remaining budget to client shutdown;
late scheduling cannot grant a fresh per-client wait. The outer Weft scope
retains its collection margin so a verdict at the proof cutoff can be observed.

## Language servers

ADR-015 is the ruling, and ADR-016 §§1–2 makes a server's table a
language profile; these are the pieces that carry both in this package.

No language is built into this package. The first-party profiles for Gleam,
Go and Rust are extensions in their own repositories
([loom-lsp-gleam](https://github.com/Roasbeef/loom-lsp-gleam),
[loom-lsp-go](https://github.com/Roasbeef/loom-lsp-go),
[loom-lsp-rust](https://github.com/Roasbeef/loom-lsp-rust); ADR-016,
addendum), installed with `loomd ext install <url> --rev v0.1.0` and proved
with `loomd ext check`. The tests here use synthetic profiles, and a name
such as `lsp_go` in them is a fixture's, not a dependency on that repository.

- `client/lsp/profile.{LspServer, ProjectAccess, LspPath, ModuleCase,
  Places, decode_servers, decode_server, claim_extensions, expand_path,
  cache_place, cache_env_paths, private_cache_fault, mangling_fault,
  not_server_owned}` — the one
  `[lsp.<name>]` decoder, pure (no I/O, no external). `client/catalog`
  hands `decode_servers` the `[lsp]` table's entries, and so does
  `client/extension/manifest` for a profile extension, so the two can
  never accept different things. `encode_server` and `server_decoder` are
  the profile's JSON form in an install record (every field written,
  roots as written, the decoder total and structural: the load's
  comparison with the re-decoded manifest is what holds the table's
  rules), and `approval_lines` is what an install prints for one: every
  key, plus the two grants the jail derives (the executable's directory,
  read-only, and each private cache). `LspServer` carries the ADR-015
  keys, `cache_env: List(#(String, String))` (variable to a relative
  directory, sorted by name; `cache_env_paths` places each at
  `<cache>/loom/lsp/<server>/<dir>`, the one value-carrying environment a
  profile may set; a name follows the `env` rules and is not also in
  `env`, a directory has no empty, `.` or `..` component and no leading
  `/` and lies inside no other entry's, and the record decoder re-reads it under the same rule; an absent
  `cache_env` in a record reads as `[]`, since format 3 predates the key), plus four
  profile keys, each defaulting to the behaviour it replaced: `language_id: String` (always filled; default the first
  extension without its dot; written, `[a-z0-9][a-z0-9+._-]*` in at most
  40 characters), `qualifier_separators: List(String)` (default `["."]`;
  each non-empty, no whitespace, not `/`, listed once; `[]` refused),
  `module_case: ModuleCase` (`AsWritten` | `Snake`, from `"as-written"` or
  `"snake"`), and `hint: Option(String)` (one line, no control character,
  at most 200 bytes). `LspPath` is `AbsolutePath` | `HomePath(rest)` |
  `CachePath(rest)`, the last written `<cache>/rest` under the `~/` rules.
  **Invariant: no root names Loom's private cache.** A `readable` or
  `writable` root written `<cache>/loom[/...]` (compared by component, so
  `<cache>/./loom` too) is refused at decode, record decode included, and
  `private_cache_fault(server, places)` — called from
  `workspace_policy.lsp_server_roots` at boot and by `loom ext check` — refuses an
  absolute or `~/` root that resolves inside `<cache>/loom`, or a
  `writable` one that holds it (`~/.cache`): each would let a server swap
  a private cache for a link.
  `expand_path(path, Places(home:, cache:))` resolves both relative forms
  and refuses a missing or relative place; `cache_place(os, home,
  xdg_cache_home)` is the pure platform rule (`darwin`:
  `home/Library/Caches`; else an absolute `XDG_CACHE_HOME`, else
  `home/.cache`). `mangling_fault` and `not_server_owned` live here
  because `catalog`, which imports this module, shares them for its
  `[mcp.<name>]` and `[tools]` checks.
- `client/lsp/profiles.{Claimant, Conflict, Refusal,
  effective_lsp_servers, describe_claimant, describe_conflict}` — ADR-016
  §4, pure. `effective_lsp_servers(configured:, installed:)` returns the
  session's servers sorted by name plus the refused installed profiles.
  **Invariant: the operator's file wins whole, and conflicts refuse every
  installed profile involved, never first-wins.** A `loom.toml` table
  replaces an installed profile of the same name (not a refusal); every
  remaining installed profile is judged against the whole candidate set,
  refused for sharing a server name with another installed profile or a
  file extension with any server, so the answer does not depend on
  discovery order. A `loom.toml` server is never the refused side.
- **Invariant: a profile key's default is the old behaviour.** A table
  naming none of the four keys decodes to exactly what ADR-015 shipped;
  `catalog_lsp_test` pins it, and the resolve tests pass with `["."]` and
  `AsWritten` as they did before the parameters existed.

- `client/lsp/profile_check.{CheckOutcome, run, run_all, passed,
  describe}` — a profile's `[[check]]`s through a `query.Door`, and no
  other effect. `run(door, check)` asks `definition` or `references` with
  `SymbolQuery(symbol, path, line)` and answers `Passed`,
  `Mismatch(expected, got)` (both sorted, unique `path:line` lists) or
  `Errored(reason)`. **Invariant: sites compare as sets**, since a server
  answers in no fixed order and two references on one line share a
  `path:line`; `profile_check_test` pins it.
- `client/lsp/manager.{Manager, Config, Backend, Timing, Jailed, Search, Hit,
  Msg, start, supervised, addressed, stop, door, jailed, connect_jailed,
  probe, probe_server, search_jailed}` — the session's server pool.
  The manager retains up to `max(1, min(3, helper_pool_size - 3))`
  `{server, root}` identities (ADR-015, pool addendum). At capacity it
  evicts the least recently used idle server or waits for a bounded time
  if all are busy. Bare names and workspace diagnostics prefer the most
  recent identity. `after_write` looks up the file's warm owner instead.
  `probe_server(jailed, server, root)` clears the same probe over the
  same jail and answers its `CallOutcome` unjudged, for `loom ext check`'s
  jail line. The door's
  closures run in the caller: they ask the manager for the live client,
  then do the pull-resync, the requests and the conversion to `Site`s
  themselves, outside the manager actor. The probe
  (`probe_argv` under the server's exact policy) must pass under the
  session's demand before the server clears; `after_write` never starts a
  server. `supervised(name, config)` is the service-tier child (transient,
  bound to a `weft/registry` address); `addressed(name, config)` is the
  handle over it, resolving the address per exchange, so a replacement is
  the same manager to every door. `stop` requests shutdown of all keepers
  and bounds the caller's wait for them to stop.
- `client/lsp/resolve.{Identity, Owned, Unowned, Symbol, ResolvedSymbol, owner,
  admit, same, display, split_symbol, cased, satisfies, in_file, named,
  container, outline, site}` — the pure half: which `{server, root}` owns a path
  (nearest root marker, real path under the root; an absolute path is
  placed under the workspace as written or its real location, since the
  write observer hands over real paths), which server-named paths the
  harness may read (`admit`), how a symbol splits into qualifier and
  identifier (`split_symbol(symbol, separators)`, longest separator
  first, segments joined with `/`), which definition a qualifier selects
  (`satisfies(root, path, qualifier, module_case)`, the module-path match
  `cased` to snake_case under `Snake`; `named` compares an outline parent
  chain with the qualifier as written; `in_file` falls back when a lowercase
  module/path/alias qualifier misses in an explicitly named file, coalesces
  same-name parent+child declarations such as Gleam record types and their
  constructors into `ResolvedSymbol(name, at, companions)` so `references`
  and `observation` union both without failing as `Ambiguous`, and prefers a
  unique top-level declaration over nested fields of other types), and how a
  location renders as
  `path:line:anchor|text`. The manager splits a symbol only once it knows
  the owning server: after `owner` for a path, per server for a bare-name
  search. A document's `languageId` is `LspServer.language_id`.
- **Invariant: no server-named path is read, opened or echoed ungated.**
  The jail bounds what a server reads, never which paths it emits, and the
  door reads in the caller, unjailed. Every path out of an answer
  (definition, references, call edges, published diagnostics, a rename's
  `WorkspaceEdit`, bare-name hits) passes `resolve.admit(root:, protected:,
  path:)` — `tools/fs.resolve_writable` against the server's real root and
  `Backend.protected` (the session base's list, filled by `jailed`) — and
  becomes `Admitted`/`Withheld`. Withheld: shown at raw coordinates with
  `text: ""`, never `didOpen`ed (`resync` gates again), and a rename naming
  one answers `ServerRefused` whole. The bound is the root alone, not the
  server's `readable` roots, so a stdlib jump shows no line text.
  `resolve.read_text` has no discipline of its own; its callers pass
  `owner` or `admit` output only.
- **Invariant: one lapsed request ends a batch.** A bare-name search's
  `definition` fold answers `Unavailable` at the first `TimedOut`,
  `Unavailable` or `Unsupported`; the references `documentSymbol` fold stops
  outlining there and keeps the rest with no container. Neither holds a
  caller for one deadline per hit.
- **Invariant: the query that starts a server waits for its load, and
  no other query waits.** When a query's `Warmth` is `Started`, after the
  pull and before its first request it calls `lsp/client.ready` with
  `Timing.quiet_ms` (300 ms), bounded by `Timing.ready_ms` (60 s).
  `StillBusy(titles)` is `query.Unavailable("the language server is still
  loading (<titles>); ask again in a moment")`, never an empty answer
  (`rust-analyzer` answers mid-load with `[]`), and the server is left
  running. A `Warm` query never calls `ready`, and neither do diagnostics
  or `after_write`: a server that leaks a token costs one "still loading"
  at start, not a deadline per query, and a warm server re-indexing
  answers from its previous state as it does for any editor.
- `client/lsp/jail.{Placement, Jail, Launch, Executable, ExecutableFile,
  max_link_hops, operation, step_id, locate, regions, policy_for,
  directory_unlinked, caches_unlinked, call_spec, launch, transport}` —
  one server's jail and its transport.
  `Placement.places` (and `manager.Jailed.places`) is the daemon's
  `profile.Places`: it expands `~/` and `<cache>/` roots, and its `home`
  is the server's `HOME`.
  `policy_for` adds each `cache_env` directory to the writable roots on
  both sides and sets its variable last in the environment; `Jail.caches`
  lists them, and `manager.jail_for` makes them (`mkdir -p`) beside the
  scratch's `tmp` before any probe, search or server clears under the
  policy, since bwrap refuses a writable bind whose source is missing.
  `call_spec(jail, op, now_ms:, demand:)` takes the demand from its
  caller: the session's, which the probe proved.
  The transport's relay is a state machine over `Clearing`, `Relaying`,
  `Closing`, `Aborting` and `Draining`; its transition table, and a list
  of the attack each containment rule stops, are in the module doc.
- **Invariant: a server's executable region is directories, never an
  install prefix.** `locate` reads the executable without following it
  (`tools/fs.real_filesystem().read_link`, the existing
  `tools_ffi:read_link/1`; no FFI in this package) and follows a link to
  its regular file, relative text against the link's own directory, at
  most `max_link_hops` (32) links; a loop, an overrun, a dangling link and
  a non-file end are refused by name. `ExecutableFile` is
  `PlainExecutable | LinkedExecutable(chain)`, so `regions` is pure over
  that answer: the executable's directory plus each chain entry's.
  rustup's `~/.cargo/bin/rust-analyzer -> rustup` is `~/.cargo/bin` alone.
  The prefix rule this replaced put `~/.cargo/credentials.toml` in every
  rust-analyzer jail. `unshadowed` still judges every region, a target's
  directory included. `client/codemode.install_prefix` is code mode's and
  is no longer read here.
- **Invariant: no link on the executable's chain is one the server can
  rewrite.** Since the mounts follow where links point, `unrewritable`
  refuses a lease when the command path (if a link) or any intermediate
  link lies at or under the same `writes` list `unshadowed` reads — a
  writable project root, the scratch directory, each `writable` root —
  and tells the operator to name the target in `command`. The final
  regular file is exempt: a plain executable in a writable project mounts
  only its own directory. One check at resolution suffices, because
  nothing re-reads the chain; a link rewritten later points outside what
  was mounted and fails to execute.
- **Invariant: what the helper binds by spelling resolves to where the
  policy said.** `policy_for` stays pure; two disk reads run in
  `manager.jail_for` before anything is made or cleared, both through
  `tools/fs.resolve_real` rooted at `/`. `directory_unlinked(name,
  executable, writes)` refuses an executable whose spelled directory
  lies at or under a path the server writes and does not resolve to that
  write's real path plus the same components (a `node_modules/.bin`
  replaced by a directory link); a link above the write is admitted.
  `caches_unlinked(server, places)` refuses a private cache whose real
  path is not the cache place's real path joined with
  `loom/lsp/<server>/<dir>`, and runs both before `mkdir -p` (so a planted
  link is not followed to make a directory) and after (so the bound
  directory is the one judged). The cache place itself is resolved first,
  so a linked `~/.cache` is admitted. Both are point-in-time: they close a
  planted link, not one swapped between the read and the helper's bind.
- `client/lsp/leases.{Leases, Lease, Refusal, cap_for, start, acquire,
  release, stop}` — the per-session cap on session-lived helper leases,
  `pool_size - reserved_helpers`.
- **Traffic.** `manager.Msg`: `Acquire` joins or starts the requested
  identity, `Opened` records its documents, `KeeperReady` and `KeeperDown`
  report the corresponding keeper's outcome and exit, and `Shutdown`
  stops the pool. The keeper's own messages are `Begin`, `PreviousGone`, `Release`,
  `ClientDown` and `ManagerDown`: an evicted or released keeper, or one
  whose manager died, stops its client gracefully (`lsp/client.stop`).
- **Serve wiring.** The boot discovers installed extensions once
  (`workspace_plane.prepare`, into `Census.extensions`) and hands both
  readers that answer: the
  `Ready` records' `lsp` go through `profiles.effective_lsp_servers` with
  `Catalog.lsp_servers`, each refusal one `lsp.profile_refused` warning
  (`extension`, `server`, `other`, `reason`), and only `Jailed`
  extensions become tool contributions. `workspace_plane.start_local` builds
  the plane only when the effective server list is non-empty. Each server's `readable`/`writable`
  `~/` and `<cache>/` roots are expanded once with
  `profile.expand_path(_, places)`, where `places` is
  `workspace_policy.home_directory()` and `profile.cache_place` over
  `ffi_os.platform`'s OS name and the daemon's `XDG_CACHE_HOME`; a server
  whose roots will not resolve, or every
  server when the lease counter will not start, is refused with one
  `lsp.unavailable` line and the boot goes on. The counter starts from
  `Settings.helper_pool_size`, `jail.operation` mints the attribution
  operation, and the manager runs as a service-tier child under a minted
  address, over `manager.jailed` with `Settings.demand`. The same door goes
  to `contributions.built_in` and `codemode.over_lsp`, and the wired
  servers' hints go to `contributions.built_in` beside it. `close_instance`
  stops the manager after `api.close` and before the service tree, then
  aborts the plane's operation (the backstop) and stops the counter. A
  daemon session retired through custody loses the manager with the
  service tree; its keeper sees `ManagerDown` and stops the server, and
  pool close is the backstop there.
- `conformance/lsp_e2e_test` is issue #25's acceptance through
  `serve.open_instance`: references, an anchored `fs_edit`, a rename
  preview and apply over a real jailed `gleam lsp`, and a stale apply
  raced by a concurrent writer.

## Code-mode language servers

`codemode.over_lsp(config, Option(lsp/query.Door))` sets `Config.lsp`, the
one field behind four halves of one decision, exactly as `Config.mcp` and
`Config.notes` are: `seam_allowlist` admits `cap/lsp`, the description
therefore renders its surface, `seam_caps_on` appends
`codemode/lsp.serviced_caps`, and `workspace_router` installs
`codemode/lsp.routing` between read-only search and the MCP arm. `cap/lsp`
is on no static allowlist (`codemode/vet/policy.default_cap_modules`),
because its roughly 5.6 KB surface would otherwise sit in every session's
cached prefix to advertise imports that could only be refused; without a
door vetting refuses the import by name and `lsp.*` falls to the default
table's `unsupported_cap`. `lsp_on` excludes extensions and resident hooks.

The field holds the door, not a `codemode/lsp.Seam`, because the seam's
applied rename is bound to one execution's write boundary.
`client/lsp/codemode_rename.seam(door, workspace:, roots:, protected:)`
builds it per request from the request's workspace, its approved writable
roots and its base policy's protected list, the values `workspace_seam`
gives `cap/fs.write`: `door.prepare_rename`, then `tools/lsp.land` with
`fs.write_target` as the target maker, then `door.after_write` per landed
file. A protected path is refused to a rename in `fs_write`'s own words.
`test/client/lsp/plumbing_test` pins both polarities against a fake door.

## Durable code-mode notes

`codemode.serving` installs a narrow `codemode/notes.Door` from Agency's
note and notes callbacks for every selected code-mode surface, including the
explicit WorkspaceOnly deployments. `notes_on` excludes extensions and resident
hooks. The same optional door controls host imports, advertised capabilities,
router wrapping, and quotas. It gives an explicit workspace-only host durable
data access without cap/strand lifecycle authority. The real jailed notes fixture writes
structured analysis, closes SQLite, and consumes it from a fresh program after
reopening through both the typed notes API and the note:// JSON view.

See [protocol 045](../../protocol-change/045-code-mode-notes.md).

## Code-mode utilities

The server defaults to BothSeams; unnamed programs still select workspace and
explicit flags can restrict the offered surfaces. The advertised recipe
fixture runs both exact model-visible programs through the jail, using
scripted child answers and real SQLite notes, then reads orchestration results
from a fresh workspace execution.

## Blackboard read failures

Agency note scans preserve runtime read and decode failures as PlaneFailed.
An empty list means a successful scan found no cells. Child joins propagate
that same refusal when loading saved notes, so a failed scan cannot fabricate
an absent structured result for a completed child. Code-mode get/list and
virtual note reads use this shared path and retain the refusal.


## Caller-owned code-mode message inspection

`client/internal/message_inspection` reads current input membership from coherent
snapshot cuts, rechecks membership when copying pending payloads, and falls back
to the same captured caller leaf for materialized user messages. The router in
`peers` binds the launching strand; program arguments cannot select another
recipient. `peer.inbox` uses exclusive ID cursors and a twelve-item ceiling;
`peer.history` uses exclusive transcript sequence cursors and a sixty-four-item
ceiling. Both inspect without consuming or retaining new records.

`peer_mail` reads existing remote admission receipts through bounded
`snapshot.KeyPage` selections. It sorts captured cells by key before selecting
the scanned window and filtering recipient ownership. Foreign-only pages still
advance. Receipt keys are hashes, so a fresh poll must rescan and reconcile IDs;
the cursor is not an arrival watermark. Exact recipient lookups enforce target
identity, and sender lookups require a current outgoing link and bind the source
session and strand. Admission proves neither consumption nor a model read.

Protocol 056 records the public capability expansion and checkpoint policy.
The production next-request regression proves that queued local and remote
bodies appear in the first request after the current whole tool batch completes.

## Explicit session-lifetime background jobs

Protocol-change/058 records the lifetime contract. Finite jobs retain their
existing default and fixed deadline. Bash `mode: "background", lifetime:
"session"` and `cap/job.start_for_session` explicitly request no wall deadline.
Code-mode callers declare `permissions.wall_s: 0`; the launching action must
receive the missing wall grant before execution, and the job captures it.
Zero job wall/deadline denotes this authorized lifetime. Clearance and drain
remain bounded, other resource limits remain active, and session shutdown,
owner kill cancels the execution. A session job clears under a separate
custody operation; aborting the originating model turn leaves it running.
Finite jobs keep originating-operation cancellation. The durable `started_by`
field retains the launch's operation for audit. Quiet waiting
has no completion or heartbeat wake unless the caller explicitly asks for the
existing idle heartbeat. A VM restart loses the job and never replays it.

## Typed schedule projections (protocol 057)

`client/scheduleseam` projects its existing `client/schedule.Timing` into
`tools/schedule.Cadence` and `Expiry` for create and list responses. The
`client/codemode` adapter translates these into the workspace router's matching
types. Relative one-shots expose their resolved Unix second, recurring timings
expose granted bounds, and cron preserves its fixed UTC offset. Neither the
durable schedule encoding nor wake authority changes.

See [protocol 057](../../protocol-change/057-typed-capability-results.md).

## Standalone MCP dependency

`gleam_mcp` owns MCP protocol codecs, JSON values, framing, the client state
machine and native transport. `client/mcp` sets `with_client_name("loom")`
before connecting and preserves the parked-client publication and retirement
contract. The local `mcp` package retains code generation, name/schema
planning and direct `core/msgpack` conversion. `gleam_mcp/protocol.Other`
retains a raw non-text block; `client/mcp.content_block` deliberately drops
that payload when constructing the existing capability result. Core JSON
and capability wire contracts are unchanged.

## Watcher consent and LSP reliability (protocol 061)

`permissions.remembering_action` prepares the reserved
`client/action_grants/<digest>` fact for a singleton wall-zero grant. Its
identity includes the requesting strand, tool, and complete argument digest.
The gateway commits it atomically with the captured approval.
`permissions.read_for` adds it only to that matching invocation; general
`permission_grants` never acquire an unlimited wall grant. Mixed requests
and other resource grants remain once-only. Running jobs retain the authority
captured at launch, and session close still joins their cancellation.

## Remembered permissions: provenance and forgetting (protocol 073)

`client/permissions` also records who approved each remembered grant and lists
and forgets what a session remembers. The general fact keeps `grants`, the only
thing dispatch reads, and adds `version: 2` and a `remembered` array of
`{grant, provenance}` rows. A `Provenance` is `Approved(by, via, at_ms)` or
`Unknown`: `by` is the principal of the approving connection's binding, `via`
is `Login`, `Device` or `Uncredentialed` with the credential digest's
fingerprint, and `at_ms` is the gateway clock at commit
(`gateway.approval_provenance`). A web page's connection carries the fingerprint
of its browser sign-in in `Binding.signin`, copied from the page's own record,
and that is recorded as `Login`; any other connection records the kind of its
credential digest (`access.credential_kind`). A `loom ui` page is admitted under
the terminal's bearer, so the digest alone would label its grants `Device`. The decoder is total
and advisory: a missing or damaged row reads as `Unknown` and never changes what
is permitted, and a fact with no `version` reads with every grant `Unknown`.
Exact-action consent cells gain `tool`, `strand`, a preview of at most 200
characters and the same provenance.

`permissions.listing` reads the general fact and every consent cell with their
sequences, and `permissions.board` encodes it as the `permissions` snapshot
(`protocol.PermissionsSnapshot`). `permissions.forgetting` builds the guarded
edit for a `protocol.ForgetTarget` (one grant, one consent by its lower-case
hexadecimal id, or everything) as the operator saw it, and the gateway applies
it through `api.edit_reserved_facts`: a moved cell, or a target already gone,
is `Stale` and answers `conflict` with nothing written. The general fact is
rewritten and never deleted. `PermissionsGet` and `PermissionForget` count as
mutations in `gateway.read_only`, so an observer attachment is refused both and
neither runs while the session drains. Both, and `ApproveForSession`, are also
owner-only (`gateway.owner_only`): an authenticated attachment whose principal is
a member is refused with `forbidden`.

`lsp/jail.workspace_reads` intersects the workspace with session-authorized
readable and writable roots. Sibling dependencies become readable while writes
remain scoped to the selected package and private scratch/cache. Network-off,
protected paths, executable-region checks, and answer admission are unchanged.
The protocol client now preserves bounded error-level server window messages.
After a failure, empty answers and clean-looking diagnostics become
`Unavailable` until a substantive semantic answer demonstrates recovery.

The setup guide distinguishes host extension commands from a jailed Bash
command's private HOME. Neither the private installation nor a nested probe's
scratch refusal proves the daemon's global profile is missing or broken.

## Finite language-server observations

`client/lsp/manager.observation_door` fills `lsp/observation.Door` beside the
interactive `query.Door`. Collection holds one slot for the whole capture,
admits one configured server and root,
pulls the explicit source documents into that server, waits for readiness,
and queries only the requested outlines and reference seeds. It uses one
weft worker under the lesser of the invocation deadline and 75 seconds.
The death of its caller cancels that worker and its pending protocol id;
collection never stops the shared language-server lease.

A complete batch is bounded by 10,000 retained facts, 4 MiB of retained text
and fact strings, and 128 semantic requests, including seed outline
resolution. Counts retain server-withheld locations without reading or
opening them. A failure, unsupported feature, busy server, exceeded bound or
detected change refuses the whole batch. Canonical paths, content digests,
internal document versions, the opaque client generation and the checked
start/end interval describe the admitted observation.

The interval checks synced source text and actor state before and after the
queries, then rereads every admitted fact document and checks the original
source spellings. Returned reference files can carry no actor version when
the server never held them open. Those files are first read after the server
answer. Standard LSP has no transactional project revision, so the batch
does not establish atomic workspace coverage or detect edits in unseen
dependencies. SQL execution belongs to the code-mode satellite.


## Approved LSP dependency preparation

`lsp/profile.Preparation` is approved profile data. `AlreadyPrepared` is the
backward-compatible default; `GleamDependencies` authorizes the fixed, finite
`gleam deps download` recipe. `lsp/preparation` creates a separate broker
`CallSpec` with full network, a 60-second CPU/wall bound and bounded output.
`lsp/manager.connect_jailed` runs it after the enforcement probe and verifies
metadata before constructing the offline transport. `lsp/jail` gives setup and
server the same private HOME and XDG cache for cross-platform Gleam cache lookup.

`lsp/dependency_state.fingerprint` gates workspace-local real paths against
protected entries and the session’s existing readable or writable roots,
follows at most 64 package configurations, and retains
128 KiB at most per metadata file. The generated package inventory hashes
canonical table/string values, preserving package membership, versions and git
commits while ignoring the key order Gleam rewrites from maps. Unsupported
inventory values or more than three table levels refuse reuse. Manifest and
project configuration changes still use their complete source digests.
The query caller sends only a digest in
`manager.Acquire`; the actor compares it with the successful keeper start's
`Started.stamp`. A change uses the existing eviction path, reruns setup, and
reopens held documents. This snapshot tracks dependency preparation inputs,
not transactional workspace coverage. Profiles without the recipe skip these
reads and retain their existing network authority. Protocol 064 records the
new consent boundary and the refused external path-dependency scope.

## Model profiles (protocol 076)

`[profiles.<name>.roles]` tables name the roles a profile replaces
([protocol 076](../../protocol-change/076-config-profiles.md)).
`catalog.parse` validates every profile when the file loads, with the same
`parse_role_table` as `[roles]` and the table's own path in each message, and
`Catalog.profiles` holds each one already merged over the default role set.
`catalog.select_profile` returns the catalogue with `roles` replaced, or
`unknown_profile`'s message naming the profiles that exist.

The profile is part of the registration (`catalogue.Registration.profile`, a
name and never roles) and of `manager.Creation`. `serve.resolve_managed` passes
it to `resolve`, whose `load_config` applies `select_profile` before
`catalog.gateway` builds the session's gateway, so every consumer of roles reads
its own session's `Settings.gateway` or `Settings.catalog` and nothing is cached
daemon-wide. Every open resolves it again: a profile the file no longer defines
fails the open with the file's message, which the registration's startup reason
(055) carries, and never opens on the default roles. A profile with no config
file fails the same way. `serve.build_domain` passes no profile, so the shared
workspace domain loads the file under the default roles.

`server.create_session` checks the profile before reserving an identity
(`daemon/profiles.check` against the request's configuration, or the daemon's
own), and answers the code `unknown_profile`. The control dispatch words it with
the profiles that exist, the one refusal whose message is not "request refused";
the owner check runs first. `sessions.create` decodes `profile` as optional and
refuses a present value that is not a profile name
(`storage/catalogue.is_profile_name`), never reading it as the default.
`HomeAttachment.profiles` reads the names for the web form once, at page open,
and only for a page that holds the creation capability; `ui_socket.create_for`
takes the chosen profile and maps `unknown_profile` to
`creations.UnknownProfile`.

## Request accounting

Provider settlement and failure carry `core/accounting.RequestAccounting`.
The relay preserves that report through terminal delivery and uses an empty
report for refusals before dispatch. Goal accounting adds aggregate usage and
folds `cost_evidence` alongside the durable cursor; uncached token goals count
`input + output`, since input already excludes cache buckets. Client usage
pushes carry aggregate consumption and optional `last_usage` separately.
Context readers suppress only unknown all-zero final observations, retaining
historical nonzero readings and reported zero measurements.

`auxiliary.Answer` keeps the final attempt's usage apart from request accounting;
`auxiliary.Failure` retains the same report without an answer.
Glance and block summary requests commit one aggregate row with phase details
before parsing or publishing the text. A ledger commit failure prevents that
publication; an empty report writes no row. These auxiliary rows do not
replace the primary operation's context measurement.

### Pinned main model (protocol 080)

A session can also be created on one `[models.<key>]` entry. The key is a second
optional `sessions.create` field (`protocol.CreateSession.model`, decoded by
`model_field` against `storage/catalogue.is_model_key` and refused when present
and not a key), a field of `manager.Creation` and of the registration
(`Registration.model`, compared on a retry like the profile), and an argument of
`serve.load_config`, which applies `catalog.select_model` after
`select_profile`: the `main` chain becomes that entry alone and no other role
moves. Every open resolves it again, so a key the file no longer defines fails
the open with `unknown model "x"; the configuration defines: ...` and never
opens on the default model; with no config file it fails like a profile does.
`daemon/profiles` answers the daemon's pre-reservation question for both:
`check_choice` judges the profile and then the model (`check_model`, a third
`Refusal`, `UnknownModel`), `server.create_session` maps it to the code
`unknown_model`, and the control dispatch words it with the keys that exist.
`HomeAttachment.models` reads `profiles.model_keys` for the web form once at page
open and, as for profiles, only for a page that holds the creation capability.
`ui_socket.create_for` and `create_task` take a `creations.Roles` in place of a
bare profile and map `unknown_model` to `creations.UnknownModel`. The observer
socket's admission is untouched: the form's existing submit carries the field.

The model composes with a session's place (protocol 078): `manager.Creation` and
the registration carry the model beside `executor` and `pool`, `reserve_creation`
compares all of them on a retry (a pooled request still does not compare the
executor), and a session that moves keeps it because `session_move.Manifest`
carries `model` and `session_importer` registers it on the receiver. The web
form for a registered workspace draws no model select, so `create_for` passes
`creations.default_roles` for that place; the control command can pin a model on
an executor or pool session.

## Trusted distribution membership (protocol 078)

`client/distribution` is the membership layer for orchestrator and executor
daemons that trust each other as Erlang nodes. It starts TLS distribution on a
VM that was booted for it and connects to the configured peers. It sends no
message, registers no name and runs no service; the executor role and remote
tool calls are later slices that use the `Peer` it returns.

`Config` is built by `configure` (names, absolute credential paths, one to 32
distinct peers each with a 32-byte pin, optional `listen_port`) or read from
the `[distribution]` table by `from_document` / `parse`; both return a sentence
naming the key, and `None` when the table is absent, which means distribution
stays off. `catalog.parse` validates the same table, so a typo is refused
wherever the file is read. `tls_options` renders the `ssl_dist_optfile` text
and `boot_arguments` the three flags. `start` returns a `Membership`; `peer`
resolves a configured name to a `Peer`, `connect` makes an explicit hidden
connection under a weft deadline, and `describe` words a `Fault` for the
operator.

`client/internal/ffi_distribution` and `src/client_distribution_ffi.erl` are
the only foreign code: the ssl `verify_fun`, `net_kernel:start/2` and
`hidden_connect_node/1`, the checks of the emulator's own boot arguments, and
the launch of `epmd`. None of it is expressible in `gleam_erlang`, `gleam_otp` or `weft`. The verify
callback keeps every PKIX failure, and for the leaf it requires the SHA-256 pin
and the exact node name (the certificate's only DNS name containing an `@`) of
one configured peer, in both directions. Network input never makes an atom:
peer names become atoms once inside `start`, and `peer` looks them up by string.
The generated options file declares UTF-8 explicitly: OTP otherwise defaults to
Latin-1 and can alter quoted binary pin bytes. The options-encoding regression
round-trips all 256 repeated-byte pins through `ssl_dist_sup:consult/1`, checking
both TLS roles and the verification callback itself.
The foreign code also has a live mode (protocol-change/086), which `[distribution]
ledger` selects: `tls_options` renders no pin and the callback checks a leaf
against the `pins` row of the protected ETS table `loom_dist_pins`, refusing
every handshake with `ledger_unavailable` when the table is absent. See
"The membership ledger, TLS and dialing (slice 1c)" below.

Invariants that break things when violated:

- `start` checks the boot before it reads a credential: not already distributed,
  OTP 29 or newer, `-proto_dist inet_tls`, `-ssl_dist_optfile` present, no
  `-name`, `-sname`, `-setcookie`, `-nocookie` or `-ssl_dist_opt`, and an options
  file that is private and equals `tls_options` for this configuration. Each
  failure is its own `BootRefusal`, so the operator is told what to change.
- The configured cookie path must be the emulator's `$HOME/.erlang.cookie`,
  since the emulator reads the cookie from the init home when it opens its
  listener. The key and cookie must be mode 0600.
- `dist_auto_connect` is `never` and the node is hidden. Do not add a code path
  that dials a node that is not a configured peer, and never connect from
  inside a satellite: satellites boot with `-proto_dist none` and their
  environment is built from an allowlist, so `ERL_FLAGS` is not inherited.
- A failed `start` stops the partial distribution (`net_kernel:stop/0`) and
  returns no `Membership`.
- An epmd must answer before `net_kernel:start/2`. The daemon VM is booted
  without `-name`, and unlike `erl -name` at boot, a dynamic `net_kernel:start/2`
  never launches epmd, so on a machine with no epmd running the node fails to
  register (`econnrefused`, then `nodistribution`). `ensure_epmd` in the FFI asks
  loopback (under a deadline, since `erl_epmd:names/1` has none) and, when
  nothing answers, runs `epmd -daemon` from `code:root_dir()/erts-<version>/bin`
  or `PATH`, then polls up to three seconds. It does nothing under
  `-start_epmd false`, which the tunnelled-orchestrator recipe sets. The port is
  the VM's `epmd_port` argument (from `ERL_EPMD_PORT`); `ERL_EPMD_ADDRESS`
  reaches the daemon through the inherited environment. Failures are
  `EpmdUnavailable(port)` and `StartFailed`, never `InvalidCredentials`: that
  fault now means only a credential read or match failed. The fixture's
  `raw_wait` calls `ensure_epmd` too, so it works with no epmd.

The daemon calls `start` from `daemon/main.prepare_startup` before the
catalogue is opened and refuses to start with `describe`'s sentence, so a VM
booted without the flags fails before any state is touched. The launcher
`bin/loomd` (Makefile `server-shipment`) appends `-proto_dist inet_tls
-ssl_dist_optfile "$LOOM_DISTRIBUTION_OPTFILE"` to `ERL_FLAGS` when that
variable is set and is otherwise unchanged. `daemon/distribution_cli` is
`loomd distribution options CONFIG OUTPUT`, which writes the options file with
mode 0600 from the same table. The `loom` client runs that command itself and
sets the variable when it starts a daemon (`tui/distribution_launch`), so a
change to this command's arguments or output is a change to the client's
launcher; its stand-in test and the shipped-daemon fixtures both depend on it.

`[distribution] listen_address` (protocol-change/106) is an IPv4 loopback
address, parsed by `distribution.parse_loopback` into four octets and held in
`Config.listen_address`. `start` passes it with `listen_port` as one
`ffi_distribution.Listen` and the FFI's `set_listen` applies it as the kernel
parameter `inet_dist_use_interface` before `net_kernel:start/2`. It is not in the
options file or the boot-argument comparison, which stay exact. The
`listen_loopback` and `listen_all` scenarios read a table through the production
reader and inspect the address the listener socket is bound to.

`test/client/distribution_test.gleam` covers configuration refusals in process
and drives `test/client_distribution_fixture_ffi.erl`, which mints certificates
and boots separate emulators with the production flags: a correct pair connects
and exchanges a message; a wrong leaf pin (either side), a pin that matches but
carries another node name, a pin that matches but was issued by an untrusted
CA, and a cookie mismatch are each refused; a send to an unconnected peer does
not connect; and the boot and credential refusals leave the VM non-distributed.
Four scenarios give the child a private `ERL_EPMD_PORT` and so hold with or
without a machine epmd: start launches an epmd that registers the node and
stops it afterwards, a port held by a listener that never answers gives
`EpmdUnavailable` without hanging, a taken `listen_port` gives `StartFailed`,
and `-start_epmd false` launches nothing.
Removing the pin comparison, the name comparison, the PKIX failure or
`dist_auto_connect = never` from the callback fails exactly its own scenario.

`test/client/daemon_shipped_remote_test.gleam` is the shipped-daemon end to end
(issue #697, gated on `LOOM_BOOTSTRAP_E2E_SERVER` like the other shipped
fixtures, and on the sibling `bin/loom-exec` enforcing a policy, which
`enforcement.probe` measures; `make server-shipment` alone does not build the
helper, `make binaries` or `make sandbox` plus an install into `bin/` does).
`test/support/remote_daemons.gleam` mints a CA and per-node leaves with
`openssl`, writes each node's cookie at that node's isolated `$HOME`, renders the
`loom.toml` files and `loomd distribution options`, and starts an orchestrator, an
executor and a second orchestrator with a decoy pin through a wrapper that sets
`LOOM_DISTRIBUTION_OPTFILE`. `test/support/remote_probe.gleam` runs as a throwaway
emulator that each daemon lists as a peer and reports connections, makes a daemon
dial or drop a connection (`erpc`), and lists a daemon's hidden nodes. The
orchestrator's model is a `provider_http` script on loopback. Three tests share
the fixture:

- `daemon_shipped_remote_test_`: wrong pins are refused in each direction and no
  daemon dials the executor before a session exists; `sessions.create` with
  `executor`/`workspace` settles `resident`; the model writes a file with
  `fs_write`, reads it with `bash` and `fs_read`; the file is under the
  executor's checkout and nothing named like it or like `repo` is on the
  orchestrator; the executor then lists the orchestrator as connected with no
  probe dial; a stop leaves the executor's scope `closed`/`all_retired` at
  incarnation 1 (read from a copy of `exec-ledger.db`), and a reopen attaches at
  incarnation 2 and reads the earlier file.
- `daemon_shipped_remote_restart_test_`: the orchestrator is killed with
  `SIGKILL` while a `bash` call sleeps on the executor and started again. The
  reopen waits out the dead daemon's writer lease (up to 60 s), recovers the call
  from the executor's ledger, and the model gets the stored outcome; the
  side-effect file shows one run.
- `daemon_shipped_remote_partition_test_`: the probe has the orchestrator
  `disconnect_node` the executor mid-call; the surface repairs the link and
  re-sends the same `Run`, the file shows one run, and the executor lists the
  orchestrator again afterwards.

`test/client/daemon_shipped_remote_codemode_test.gleam` runs the two heavier
effects on the same two-daemon fixture, with no probe node. Both tests need the
build seed (`make codemode-seed`), which the fixture hands the executor with
`remote_daemons.start_with(layout, ["--codemode-seed", seed])`; the executor
reads that flag as a local daemon does (`executor_plane.machine`). The fixture
directory is a short one under `/var/tmp` because code mode's capability socket
is bound below the executor's state root and an AF_UNIX path is about a hundred
bytes. A missing seed, `gleam` or `rg` prints a `SKIP shipped remote code mode`
line and passes. The provider is started with `provider.with_server_for` for a
longer callback budget and, in the code-mode test, `provider.AlsoFailed`, which
lets the model receive an error result.

- `daemon_shipped_remote_codemode_test_`: one `code_mode` program is vetted,
  compiled and launched on the executor, writes a file through `cap/fs` into the
  executor's checkout and reports a computed value with the text of `README.md`;
  a second program that does not type check comes back as an error result with
  the compiler's diagnostic. The program's file and the `.codemode` and `.blobs`
  directories are absent from the orchestrator, and a stop leaves the scope
  `closed`/`all_retired`.
- `daemon_shipped_remote_lsp_test_`: the executor's `loom.toml` carries
  `[lsp.gleam]` and the orchestrator's does not. A `cap/lsp` program reads the
  hover, definition and references of `greet`; a rename preview names three files
  and leaves the disk alone; the apply rewrites all three in the executor's
  checkout with settled, empty diagnostics; an `fs_write` of a module that does
  not type check returns a settled diagnostics block with one error, and
  `lsp.diagnostics` reads it back. The executor is started with `--helper` naming
  the real `bin/loom-exec`, not the isolated launcher's symbolic link to it: the
  helper re-executes itself inside the sandbox profile, a language server's
  profile reads only the system directories and the project, and the link lives
  in the fixture's home, so the profile cannot follow it (the exec fails with
  `sandbox-exec: execvp() ... Operation not permitted` and the probe exits 71).
  `bash` and code mode run under a profile that reads the whole host and never
  notice.

`test/client/daemon_shipped_remote_tools_test.gleam` covers the rest of the
phase 1 workspace plane on the same fixture, one pair per test, with the pair's
arrangement in `test/support/remote_pair.gleam` (gating, the short `/var/tmp`
directory, credentials, both configuration files, `open_registered`,
`session_fact` and `session_socket`). `session_fact` reads a reserved fact from
a copy of the orchestrator's session store, and `session_socket` is the owner's
socket on the session for commands such as `goal_set` and `worktree_diff`. A
host without `rg` or `git` prints a `SKIP shipped remote tools` line and passes.
`provider_http` admits the advisor's standing brief (`advisor.brief`) as a
leading block of the first user message, so a scripted reviewer can be fed.

- `daemon_shipped_remote_search_and_cwd_test_`: `grep` finds a pattern in files
  only the executor holds and honours its `globs`; `working_directory` selects a
  subdirectory, the next `bash` reports the executor's path, a `bash` call's own
  `cwd` leaves the selection alone, the orchestrator's store holds
  `client/working_directory/main`, and after a stop and reopen a `bash` call
  still starts there.
- `daemon_shipped_remote_jobs_test_`: a `bash` call whose `timeout_ms` passes
  becomes a background job, and ends when the test creates a file in the
  checkout; the executor's completion notice wakes the idle session through the
  owner port, and `job_poll` reads its exit status and output. A second job,
  started with `mode: "background"`, appends to a file every fifth of a second;
  `job_kill` stops it and the file stops growing. `live_jobs` lists both while
  they run and none after, and the store holds a `job/<id>` record for each, in
  the phase it ended in.
- `daemon_shipped_remote_hooks_test_`: the checkout's `.claude/settings.json`
  runs nothing until the orchestrator holds a trust record for the hash of the
  bytes the executor sent (the test writes it with `hooktrust.trust`, as the
  absent `loom hooks trust` will). Then a `SessionStart` hook runs once and its
  output rides the first request, a `PreToolUse` hook runs on the executor
  around a `bash` call with the call as stdin and the checkout as its working
  directory, a `PostToolUse` hook replaces the output the model reads, and a
  `PreToolUse` hook that exits 2 refuses an `fs_write` with its message as the
  error result. A `PostToolUse` note added beside the output is a second content
  block, which `provider_http` does not admit, so the hook rewrites instead.
- `daemon_shipped_remote_goal_test_`: a goal's check runs in the executor's
  checkout. One check passes on a file only the executor holds and prints the
  executor's path; the other fails because the file it names exists only in the
  orchestrator's launch directory. The board and the reviewer's feed (a second
  scripted provider on the `advisor` role) carry each result.
- `daemon_shipped_remote_git_and_guidance_test_`: the executor's `AGENTS.md` and
  `CLAUDE.md` and the operator's global `AGENTS.md` reach every request's system
  prompt, and same-named decoys in the orchestrator's launch directory, under the
  registered name there and in its home reach none. A `git` call reports the
  executor's branch and commit; the orchestrator's store holds that commit as
  `session/git-start` and the root and branch in `client/peers/git-observation`;
  the `worktree_diff` board lists a file the model added. The system prompt has
  no Git state (`prompt/default`), local or remote.

`test/client/daemon_shipped_remote_strand_test.gleam` and
`daemon_shipped_remote_owner_loss_test.gleam` run a `code_mode` program on the
executor that spawns a child strand, on the same `remote_pair` fixture. Both
need the build seed (`remote_pair.code_mode_seed`, passed to the executor as
`--codemode-seed`) and print a `SKIP shipped remote ...` line without it. A
spawned child makes the glance loop ask the `summarize` role for a title, and an
unrouted role falls back to `main`, which is the scripted provider and refuses
the request as out of order; `remote_pair.models_without_glance` routes the role
to a closed port so the script lists only the conversation under test. A child's
first request is matched by `AwaitPromptPrefix(strand_framing.brief_head("main"))`.

- `daemon_shipped_remote_strand_test_`: the program calls `strand.spawn` and
  `strand.wait`; the orchestrator's Agency creates the child and runs its turn
  against the same scripted provider. The child's `bash` call prints the
  executor's checkout as its working directory and writes a file there, which is
  absent from the orchestrator. The child's final text returns through the join
  into the program's report, and the scope closes `all_retired`.
- `daemon_shipped_remote_owner_loss_test_`: the program joins a detached child
  whose `bash` call takes 40 seconds. After the call has started, a probe (the
  third distribution node, issued by `remote_pair.probe_identity`, listed in
  both configurations by `remote_pair.configure_trusting`) has the orchestrator
  drop its connection to the executor (`remote_pair.drop_link`). The program is
  told `owner_unavailable` and the model answers within 20 seconds of the cut,
  with the child's command run once and the provider's script consumed in order.
  An owner that is up and silent is not covered: its bound is a constant of the
  executor, and no daemon can be made to hold a reply back without a hook in
  production code.

`test/client/evolution_remote_acceptance_test.gleam` runs governed evolution
for a session registered on an executor, on the same `remote_pair` fixture
(`make e2e-evolution-remote`). The model is scripted: it writes a candidate into
the executor's checkout with `fs_write`, proposes and tests it in a `code_mode`
program importing `cap/evolution` (`support/evolution_programs`), and the owner
approves and selects it through the session socket's `evolution` commands. The
socket is opened after the turn that produced the candidate, because a
subscribed socket is pushed every event and the command protocol reads only a
bounded run of them before its reply. The executor is given the build seed with
`--codemode-seed`. It skips under `SKIP remote evolution acceptance` when the
seed, `gleam`, the shipment or an enforcing helper is missing.

- `fixed_executor_test_`: an extension is proposed, tested, approved, selected
  and invoked, and the answer carries the implementation's own marker. The
  build exists in the executor's evolution scratch and nowhere under the
  orchestrator's state, and the source is in the checkout only.
- `program_candidate_test_`: a program candidate's selection commits in the
  reply, since a program is not staged. Its invocation writes a file with
  `cap/fs`, which exists in the executor's checkout and not on the
  orchestrator.
- `executor_restart_test_`: the session is stopped, the executor process is
  retired and started again, and the session is reopened. The selection is
  still in the orchestrator's catalogue, the new executor stages it afresh, and
  the same extension answers.

A pool of executors, a link cut during staging and an orchestrator restart are
not covered.

### Provisioning a deployment (issue #697)

`loom distribution` (also `loomd distribution`, and `dist` for either) takes an
operator from nothing to a trusted deployment with no openssl and no script.
`loom` forwards the verb to `loomd` the way it forwards `ext`
(`packages/tui/CLAUDE.md`); the implementation is here, in five modules that
each own one step:

- `client/distribution_plan` reads the plan (`[[node]]` tables, in TOML or JSON
  by file extension) into a neutral `Tree`, decodes it once, and validates it:
  unique executor-grammar node names and Erlang names, roles closed, `executors`
  only on orchestrators and naming executors, `workspaces` only on executors
  under `catalogue.is_workspace_name` with absolute roots, every executor used
  and every orchestrator peered. `peers` derives the edges: an orchestrator
  peers with the executors it uses and with the other orchestrators, an executor
  with the orchestrators that use it, always symmetrically.
- `client/distribution_provision` mints one authority, one certificate per node
  and one shared cookie, builds a `Bundle` per node and the secret-free
  `System` (`system.json`), and writes `<node>.loombundle` (mode 0600) and
  `system.json` into a 0700 directory it refuses to reuse without `--force`. The
  CA key is dropped when `provision` returns. `render` is `show`.
  `provision_ledger` is the ledger mode (below), which the command uses unless
  `--static`: it keeps the key and the cookie, returns them as an `Authority` for
  the caller to seal or drop, and `write` adds `ledger.log`.
- `client/distribution_bundle` is the single-file bundle: JSON, marker
  `loom-distribution-bundle/1` (or `/2`, below), the node's role, `Trust` (peers
  with pins, or a ledger), role tables and the CA, certificate, key and cookie
  inline. `decode` is the install gate:
  strict keys, the plan's own `check_node`, the daemon's own `configure` for the
  node and peers, the cookie rule, and `ffi_pki.inspect` (readable PEM, chain to
  the CA and validity, key matches certificate, exactly the node name as the
  only `@` DNS name, the host present). `config_tables` renders the `loom.toml`
  tables the bundle owns.
- `client/distribution_install` is `install BUNDLE [--home] [--config]
  [--force]`. It decides every destination (create, unchanged, replace or
  refuse) before it writes anything, merges the owned tables into `loom.toml` at
  the text level (append what is missing, skip what is equal, refuse or with
  `--force` remove the bundle's own sections and append), reads the merged text
  back through `distribution.from_document` and `executors.from_document`, and
  generates the options file from the merged `[distribution]`. A different
  existing cookie at `$HOME/.erlang.cookie` is refused unless `--force`, since
  Erlang reads one cookie for every node the user starts. Rerunning with the
  same bundle changes nothing.
- `daemon/distribution_cli` dispatches `init`, `provision`, `show`, `install`,
  `options` and the six ledger commands (`daemon/ledger_cli`, below). `run`
  returns the text to print; `main` prints and halts. No command prints a key,
  cookie, passphrase or certificate. `provision` writes a ledger unless given
  `--static`, and takes `--drop-authority`, `--passphrase-file` and `--home`
  (below); the tui carries a byte-identical copy of the usage text, which
  `scripts/cli_help_test.sh` compares.
- `daemon/executor_cli` is `loomd executor release SESSION [--processes-gone]
  [--state-dir PATH]`
  (`loom executor release` forwards to it from the launcher, with the help text
  duplicated in `tui` and compared by `scripts/cli_help_test.sh`). It takes the
  state directory's endpoint reservation through `daemon.claim_endpoint`, which
  refuses while a live daemon holds it, with or without the flag, then opens
  `<state-dir>/exec-ledger.db` and calls `exec_ledger.release`, or
  `exec_ledger.release_processes_gone` under `--processes-gone`, which also takes
  an `open` scope on the operator's word that the executor is stopped and the
  owner no longer runs. Both end the scope `Closed(AllRetired)`, so the owner's
  next attach is answered `StaleIncarnation` at its own incarnation and heals
  through `workspace.learn_unrecorded_close`. The output names a worktree record
  the release kept. `workspace.close_scope` logs a close that got no answer or
  was refused as `workspace.close_lost` (warning), because a close lost at
  shutdown otherwise leaves no trace. It never creates the state directory. The
  orchestrator's side of the same exit is `scope.attach_at`: a close with unknown
  cleanup attaches at the next incarnation, which the executor refuses until the
  release and reopens after it.

The only new foreign code is `src/client_pki_ffi.erl` behind
`client/internal/ffi_pki`: `authority`, `issue`, `pin`, `inspect` and
`random_bytes` over OTP `public_key` and `crypto`, because no Gleam library
generates or signs X.509, then `sign` and `verify` for the ledger, and
`derive_key`, `encrypt`, `decrypt` and `read_secret` for the authority key at
rest (PBKDF2 and AES-GCM, which `gleam_crypto` lacks, and a prompt that does
not echo). Keys are ECDSA P-256, signatures
ecdsa-with-SHA256, the authority lasts 3650 days and node certificates 1825 days.
Renewal, adding a node without reissuing the others, and revocation are certificate
rotation, which is later work: today a changed deployment is provisioned again and
every bundle is reinstalled with `--force`.

Invariants:

- A bundle holds the key and the cookie. It is written 0600 through
  `bootstrap.atomic_write_private`, and no command or error message may contain
  `Bundle.key`, `Bundle.cookie` or any PEM. The tests assert this for the
  summary, `system.json`, `show` and `install` output.
- `install` writes nothing when any destination is refused. A new destination,
  or a new refusal, goes into the plan phase before `ensure_private_directory`.
- The text merge touches only `[distribution]` (with its peer rows),
  `[executors.<name>]` and `[workspaces.<name>]` sections the bundle names. The
  read-back in `accepted` is what proves a section was replaced; keep it.
- A plan or bundle rule is the daemon's rule by construction (`check_node_name`,
  `configure`, `is_executor_name`, `is_workspace_name`), never a copy.

`test/client/distribution_provision_test.gleam` covers the plan in both
spellings, each refusal, provisioning modes and `system.json`, the pins and the
exact certificate names (recomputed in `client_distribution_fixture_ffi` with
`public_key` directly), install into scratch homes, idempotence, the cookie,
conflicting-table and credential refusals, tampered bundles, the commands, the
`dist` alias, and two real emulators booted from files `install` wrote: they
connect with pins checked on the executor's fixed port, and changing one peer pin
in the orchestrator's installed `loom.toml` makes the connection refuse.

## Naming a registered workspace (protocol 078)

`sessions.create` takes an optional `executor`. `client/executors` decodes the
`[executors.<name>]` tables (`node` only, which must be one of the
`[[distribution.peers]]` nodes, so a document with executors and no
`[distribution]` is refused); `catalog.parse` validates it with every other table
and `daemon/main.prepare_startup` captures the list once in `Config.executors`,
which `listen_serving` copies into `server.Config.executors`. It is never reread.
A new `[executors.<name>]` key means `executors.row`, `scripts/config_keys.sh`
and `docs/configuration.md`.

With an `executor` the workspace is a registered name. `protocol` decodes it
under `catalogue.is_workspace_name` (no `/`, no NUL, at most 128 bytes), takes the
executor under `is_executor_name`, defaults the domain scope to `session_only` and
refuses `workspace_private` as malformed. `server.create_session` then skips
`bootstrap.canonical_directory` for it, answers `executor_unknown` when
`executors.find` misses, does not call `manager.remember_folder`, and passes the
name through `manager.Creation.executor`, which `reserve_creation` compares on a
retry. `view_json` and the owner `sessions.get` add an `executor` member only
when it is non-empty, so a local record is byte-identical.

Every use of `Registration.workspace` that a registered session reaches is
guarded by the shape of the text (a name never starts with `/`) or by the
executor itself: `serve.resolve_managed` resolves a registration with
`RegisteredWorkspace`, so `resolve` neither canonicalizes the name nor looks for a
helper or Go caches for it;
`ui_project.locate` returns `None` for a workspace that is not an absolute path;
`ui_socket.known_workspace` only matches local sessions, so a home page can never
re-create into a name; `catalogue.set_workspace_default` refuses a registered
session; the domain record holds the name under a session-only domain, which
`storage/domain.validate` alone allows. Creating such a session starts its
opening (create initializes) and the daemon assembles it with
`serve.assemble_registered` (see "Assembling a registered session" below). A
daemon that cannot reach the executor (no `[distribution]`, an unconfigured name,
a refused handshake or attach) fails the build, and `operations.get` reports
`start_failed` with an `executor_unavailable: ...` reason; the registration stays
`reserved`, so `sessions.open` answers `not_initialized` and the creation key
retries. `test/client/daemon_registered_test.gleam` covers the wire, and
`executors_test` the table.

Both first-party clients create such a session. The terminal sends the same
`sessions.create` from `loom --executor <name> --workspace <registered name>` (see
`packages/tui`). The web home reaches `create_session` through
`ui_socket.create_for` with a `creations.Registered(executor, workspace)` place:
`placed` judges only the shape of the name (`creations.registered_name`) and never
calls the folder check, `executor_of` puts the executor on the `manager.Creation`,
and `scope_of` makes a registered place session-only whatever the form said, which
the control decoder does for `domain_scope` and a direct `create_session` call does
not. `server.create_session` then answers `executor_unknown` for an executor the
daemon does not configure, which `creation_refusal` words as
`creations.UnknownExecutor`. The page learns the executor names from
`server.HomeAttachment.executors` (`list.map(config.executors, ...)` in
`home_upgrade`), which `ui_socket.upgrade_home` hands to `home.Start.executors`
only for a page that holds the creation capability; nothing about it is on the
control protocol. `listed_entry` copies `Registration.executor` into the sidebar's
`sessions.Entry`, and `with_projects` skips a registered entry, whose workspace is
a name and not a path to look a repository up from.

## Remote tool calls (protocol 078)

`client/remote/*` is the mechanics of running a session's tool calls on another
machine: the executor's host, the orchestrator's surface and owner port, and the
closed message vocabulary between them
(`docs/design-notes/distributed-runtime.md` section 6, `protocol-change/078`).
It is generic over the workspace plane, so nothing here depends on how `serve`
assembles one; an integration supplies a `host.PlaneFactory` on the executor and
composes `surface.Functions` into a `ToolSurface` on the orchestrator. The
orchestrator side is assembled by `remote/workspace` and `serve`, and the
executor side by `daemon/main.start_executor`, which starts the host from
`[workspaces.<name>]` rows with `executor_plane.factory`; both have sections
below.

- `remote/protocol` is plain data only: `Key`, `HostMessage(census)` (`Attach`,
  `Run`, `Query`, `QueryOrFence`, `ListUnacked`, `Ack`, `Close`), `OwnerMessage`
  (one constructor per `OwnerServices` function, plus `Tail` as a cast), the
  replies (`RunAnswer` = `RunFinished | RunLost | RunRefused`, `Lookup` =
  `Missing | Admitted | Terminal | Unknown | Fenced`), `Refusal`, and
  `CloseOutcome`. The census is a type parameter the host never reads.
  `unknown_outcome_text` is the model's wording for a lost call and
  `did_not_run_text` the wording of a fenced one. `Attach` carries
  `protocol.version` (10); the host refuses any other value with `VersionMismatch`.
  Version 6 added the state messages `StateCapture`, `StateChunk`, `StateStatus`,
  `StateFetch` and `StateApply`, the refusal `NoStates`, `RemoteCensus.states`
  (`Moves` or `Stays(reason)`, from the helper's health and a resolved Git
  binary), and `AskGitIdentity` with `GitIdentity` and `git_identity_of`, the one
  check an author passes on both sides of the link. `StateCapture` carries a
  `state_object.Basis` and a `state_object.Content` (`WithWorkingTree` or
  `CommittedOnly`) and answers an optional state (`None` is a committed-only
  capture with nothing beyond its base). `StateApply` names a state the node's
  store holds, is fenced like `StateCapture`, and answers the tip it checked out
  or `ExecutorFault(reason)` for a workspace that refused it; only a worktree-mode
  workspace takes one. Version 10 added its `state_object.Ground`: `CleanGround` refuses a
  tree with changes, `KeptGround` keeps what the session added (`session_states.renew`, for a
  routine only, where `apply` stays the one before the first turn). Its run is not cancelled when the requester exits
  (`host.to_completion`), because a checkout cut off half way leaves a tree with
  changes that every resend would refuse.
  `Plane.state` is an optional `host.Capturing` (a `capture` and an `apply`
  function), which `executor_plane.factory_capturing` fills from the daemon's
  `state_capture.Capturer`; a plane without one answers `NoStates`.
  Change the version whenever a constructor or field changes. Version 2 moved
  the executor's clock reading out of the census and into `Attached`, so each
  reply carries the time it was sent. Version 3 added background executions
  (`StartExecution`, `StopExecution`, `LaunchExecution`, `InteractExecution`,
  `Unacked.executions`, `Lookup.Executed`) and `AskMcpPlan`, the MCP plan the
  executor asks the owner port for while it builds a plane. Version 4 added the
  `WorktreeFailed` refusal and `RemoteCensus.branch` for worktree workspaces
  (protocol-change/095), and `host.PlaneFailure` is how a factory says which
  refusal a failed build is. Version 5 added the eight evolution messages
  (`EvolutionSnapshot`, `EvolutionEvaluate`, `EvolutionStage`, `EvolutionRun`,
  `EvolutionHook`, `EvolutionTransition`, `EvolutionRetire`,
  `EvolutionInventory`), their plain-data types (`Coordinates`, `Handle`,
  `Staged`, `Prepared`, `TransitionStep`, `TransitionAnswer`, `Target`,
  `Activation`, `EvolutionRequest`), the refusals `UnknownHandle`,
  `AlreadyPublished`, `StaleGeneration` and `NoEvolution`, and
  `RemoteCensus.evolution` (`Compiles(identity)` or `Uncompiled(reason)`).
  `coordinates_of` builds a `Coordinates` from a door's `tool.Ctx`. The host's
  arms judge the fence first (`exec_ledger.current`), then ask the plane's
  optional `host.Evolution`; no plane has one yet, so each arm answers
  `NoEvolution`. `Attach` keeps the
  shape it had in version 2, so a peer of either version reaches the version
  check and is refused by value; never add a field to it, or the refusal
  becomes a crash of the host and the executor daemon. Every other message
  assumes a peer built from the same source.
- `remote/address` is `{registered name, node}`. `deliver` and `watch` go through
  `internal/ffi_remote`, three stock-OTP `@external`s (`erlang:send/2` and
  `erlang:monitor/2` on a `{Name, Node}` destination, and `gleam_stdlib`'s
  identity to make a `Name` from fixed text) because `gleam_erlang` resolves a
  named subject only on the sending node. No `.erl` file, and no atom is made
  from network input.
- `remote/codec` stores a `ToolOutcome` as the `core/codec` JSON in an envelope
  and decodes it totally.
- `remote/host` is the executor's node-level actor (`weft/actor`), registered under
  `address.default()`. It owns the one `storage/exec_ledger` handle, builds a
  `Plane(census)` per session through the `PlaneFactory` as a weft run (the
  scope is `Building` until it reports), runs each tool as a weft run whose
  result arrives as a message, and commits `finish` before any waiter is
  answered. A fresh result is answered from the value in hand
  (`SettledFresh`); only a row read back from the ledger is decoded. A `Plane` is `run`, `census`, `children` (adders for a per-scope
  supervisor the host starts through an owner process) and `close`, which is
  handed a function that stops those children. Read its module doc for the
  admission table.
- `remote/owner_link` is the executor's `OwnerServices` over messages: monitored
  calls (`broker/internal/call.try_call`), in-band failure when the owner is
  gone, and a one-cell `Link` that `host.attach` re-points when a later runtime
  attaches to an open scope.
- `remote/owner_port` is the orchestrator's per-session actor. Every request runs
  in a weft run cancelled when its requester exits (`cancel_when_exits`), and a
  `Tail` is served inline. It reconciles acknowledgements on `bind` and on a
  weft periodic timer, acknowledging only keys the injected `settled` accepts.
- `remote/surface` is `attach`, `run`, `recover`, `ack`, `places`, `functions`,
  and for the evolution messages `ask`, `ask_within`, `incarnation` and `token`. A lost connection is repaired with `weft/poll.fold_until` on a
  doubling interval and the same `Run` is sent again. `recover` sends
  `QueryOrFence` for a call whose `run.replay` is `ReplayNever` and plain
  `Query` for a `ReplaySafe` one. `run` and `start_execution` go through
  `with_plane`: a refusal of `NoPlane` or `PlaneBuilding` (the executor restarted
  and holds no plane for the scope, or another request is building it) sends the
  same attach again, with the surface's own token, and then the request once.

Invariants that break things when violated:

- Every session open calls `surface.attach` once, before its first `run` or
  `recover`, and shares that one surface across every strand and every strand
  or runtime restart inside the open. The fresh token is the only fence against
  a dead open's in-flight `Run`; Erlang orders messages per sender pair only. A
  second attach with a new token inside one open rotates the token and gets
  another strand's live `Run` refused as `StaleToken`. The one repeat that is
  allowed is `surface.reattach`, which sends the held token again: the ledger
  rebinds without changing a row, and it builds the plane an executor restart
  lost. `recover` assumes the attach ran, because "no row" means "never started"
  only after it.
- `NoPlane` and `PlaneBuilding` may only be told to the scope's current runtime.
  `host.unplaced` judges the fence (`exec_ledger.current`) before it answers
  either for a key with no row, so a dead runtime hears `StaleToken` and does not attach
  again, which would take the token from the live one. The repair is tried once
  for each request: a refused repair is the answer, and a second `NoPlane` is
  not repaired again. Not repaired: `ask` and `ask_within` (evolution and state
  messages) and `query`, which return the refusal to their caller.
- The session's broker handle is `broker.over(owner_port.broker(port), clock)`,
  not the census's subject. The port forwards to the broker the latest attach
  named (`surface.Config.attached` calls `owner_port.retarget`, which returns
  once the port holds it), so after a repair the hooks, goal checks, worktree
  observations and an operator's abort reach the new plane. Capture no
  `RemoteCensus.broker` for non-tool callers.
- A `Run` is idempotent by call key and the host never starts a second run for a
  key. The surface relies on this to re-send after a reconnect; do not re-send
  `Run` anywhere else.
- The host cancels a run only when its last waiter exits with a reason other
  than `noconnection` (`host.cancels_run`). `noconnection` leaves the run going
  and its outcome in the ledger. A waiter that exits with `noconnection` is
  dropped, and its re-send adds it back.
- The ledger row is made `terminal` before any reply, `unknown` before a cancelled
  run's worker is killed, and a request for an `unknown` key never starts the
  call again.
- An escalation crosses as a remaining duration, never a deadline. The plane must
  be built on `AttachSpec.clock` so the executor's deadline and the owner link
  read one time base.
- A `Run` for a scope with no plane in this VM (after an executor restart,
  before the next attach) is answered from the ledger first: a key with a stored
  outcome gets it, a key with an unknown or orphaned-admitted row gets `RunLost`,
  and only a key with no row is refused with `NoPlane` or `PlaneBuilding`, after
  the scope's fence. The refusal says nothing started, which is false for a call
  the restart cut off (`answer_without_plane`; model: `RefusalMeansUntouched`).
- A scope with no plane in this VM closes as `UnknownCleanup(0)`: without a
  plane there is no retirement witness. A session that calls after an executor
  restart has its plane rebuilt by the surface's repair first, so only a session
  closed before its next call reaches this. A failed plane build leaves the scope
  open for a retry attach at the same incarnation.
- The plane build, a tool run and a close are each a weft run, so none blocks
  the host or another session. While a scope is `Building`, a second `Attach`,
  a `Run` and a `Close` for it are refused with `PlaneBuilding` before the
  ledger is touched; do not move the check after `exec_ledger.attach`, which
  would replace the token the first attach is waiting on. `surface.attach` treats
  that refusal as "ask again": it re-sends the same attach, with the same token,
  until `attach_within_ms` runs out and only then returns `PlaneBuilding`, so a
  repair that re-sends an attach whose build is still running does not fail the
  open.
- A repeated `Close` on a scope that already ended at that incarnation answers
  the stored `CloseOutcome` and does not ask the plane again, so an orchestrator
  whose reply was lost, or whose move resumes after a restart, learns the
  cleanup finished. The scope row is the evidence, not the host's memory. A
  `Close` at another incarnation is still refused. A second `Close` that arrives
  while the first is running is not guarded yet: it finds no plane and records
  `UnknownCleanup(0)` before the first job finishes.
- Recovery of a `ReplayNever` call must fence (`QueryOrFence`). A plain `Query`
  that finds no row leaves a window in which a dead runtime's `Run` is still in
  flight and then starts the call that recovery just reported as not started.
  Making `exec_ledger.query_or_fence` insert nothing fails
  `a_fence_before_a_stale_run_stops_the_run_from_starting_test`.
- The host's death must end the daemon. The planes it builds (pool, executor
  service, broker) are not in its link set, so a lone restart would leave them
  running and build second ones on the next attach. `daemon/main.start_executor`
  unlinks the host and `wait` halts on its monitor.
- `ffi_remote.send` to an unregistered name on the local node raises, so same-VM
  tests must keep the host up; across nodes the send is dropped instead.
- The owner port's requester is a pid on the executor's node, and
  `owner_port.answer` hands it to `weft.cancel_when_exits`. That needs weft
  >= 0.4.6, which watches a remote pid by monitor alone; 0.4.5 raised `badarg`
  from `erlang:is_process_alive/1` and took the session down on the first
  executor callback. The test builds an unconnected node's pid with
  `client_test_ffi:remote_pid/0`.

Tests: `remote/{codec,host,owner_port,surface}_test` run one VM against a real
ledger and a fake plane (`support/remote_fixtures`, which counts how many times
the fake tool ran and can hold one session's build open). `remote/remote_nodes_test` drives
`client_distribution_fixture_ffi`'s `remote_*` scenarios on two real emulators
(`support/remote_nodes` holds the roles): an undisturbed call that round-trips an
owner callback, a connection dropped while the tool runs and repaired at once,
and one that stays down until the tool has finished. Each asserts one outcome and
one tool run. Making the host ignore the attach token fails the stale-token
tests, making `noconnection` cancel fails `only_noconnection_leaves_a_call_running`
and both outage scenarios, and making the surface skip the re-send fails both
outage scenarios.

## Assembling a registered session (protocol 078)

`remote/workspace` is the orchestrator's workspace half. `workspace.attach`
turns an executor's attach reply into the `workspace_plane.WorkspacePlane` that
`serve.assemble_in` already reads, so the conversation half is assembled by the
same code for both placements and only the `Home` (`Here(prepared)` or
`There(placement)`) and the `Half` it yields differ. In order, an open: reads
`remote/scope` and chooses the candidates (the executor the cell names, else the
`Placement`'s, see "Executor pools" below); connects the candidate's peer
(`Reach.connect`, failure keeps the `executor_unavailable:` prefix); writes the
cell, naming the executor and the incarnation; starts one `owner_port` over the
same `OwnerServices` a local session builds; attaches once; compares the census
with the executor's declaration; builds the plane. `serve.assemble_registered` is
the entry point, `daemon/main` keeps the `distribution.Membership` and builds the
`Placement` (`workspace.fixed` or `workspace.pooled`) for a registration with an
`executor` or a `pool`, and `Instance.pool` and `Instance.executor`
are `None` for such a session (`test/support/local_workspace` unwraps them for
local fixtures).

- **Tools.** The registry takes `contributions.described_tools(census.tools)`
  where a local session takes its plane's `decls`, so the order, the pinned
  prompt index and the active list match a local session's. `wiring.run_placed`
  routes by `tool_placement`, unchanged; `plane.run` for a registered session
  ignores the authority `run_placed` read, because the surface reads its own
  with `wiring.read_authority` at the send. `ToolSurface.recover` is
  `Hands.recover`: a workspace tool asks the executor's ledger, an owner tool is
  judged by its replay policy as it is in a local session (safe is offered for
  replay, anything else is unknown). Clearance stays local.
- **Non-tool callers.** Imported hooks, the goal check and Git observation use
  `plane.broker`, a `broker.over(census.broker, clock)` handle, and
  `Half.call_clock`, this machine's clock shifted by the reply's `executor_now_ms`
  (the host reads its clock for each `Attached`, a rebound one included) minus the
  local reading at receipt (`workspace.rebased`). A `CallSpec` deadline is
  absolute and the executor's broker compares it with its own clock, so every
  caller that builds a deadline must read `call_clock`, not `clock`.
  `with_imported_hooks`, `goal_check_wiring` and `worktree_wiring` take it.
- **Prompt.** `render_prompt` is unchanged: the user's guidance is read here, the
  workspace's arrives in `census.prompt`, and the platform, shell and policy
  facts come from `census.census`.
- **Evolution.** `Hands.evolution` is `Reachable(Link)` when the census says
  `Compiles(identity)` and `Withheld(reason)` otherwise, with `evolution.unavailable`
  logged once naming the executor (`Registered.logger`). `Half.evolution` carries
  it to `assemble_in`, which opens the catalogue under the census identity and
  builds the live owner over `machine/remote`, or for `Withheld` registers the
  usual cell over `evolution/capability.refusing(reason)` so a program reads the
  executor's reason. A model reaches it through `cap/evolution`: on the executor
  `executor_plane.offering_evolution` computes the compile identity from the
  configuration with its evolution door withdrawn (`evolution/identity` hashes
  the seam allowlists, so the identity must come from that host, and the
  evolution actor's `local.Config` is built from it too), and only an `Ok`
  identity calls `owner_codemode.offering_evolution`, which admits the import,
  advertises the six names and their ceilings, and installs a stub builder that
  never runs because `over_owner` sends the owner-bound names first. On the owner
  `codemode.OwnerSide.evolution` is `capability.door_for_call(name, clock)`: the
  doors are built for each call from its coordinates alone (an empty workspace,
  policy and filesystem), keyed `(code_mode call key, slot, ordinal)` by
  `capability.call_index`, with recovery the `code_mode` call's `replay: Never`.
  The executor's `StaleGeneration` refusal is `store.Stale`; other refusals are
  `Unavailable`. Tests: `owner_codemode_test` (door reached, ordinals keyed
  apart, refusing reason, listing). The link reads the session's standing
  authority (`wiring.read_standing`) for each check, because the executor needs it
  and only this side holds it.
- **Scope record.** `remote/scope` keeps `{incarnation, closed, executor}` in the
  reserved cell `client/remote/scope`. No cell attaches at 1, a close that ended,
  clean or with unknown cleanup, at the stored incarnation plus one, anything
  else at the stored one. The unknown-cleanup case asks for the next
  incarnation so that an operator's `loomd executor release` on the executor
  turns the executor's `UncleanClose` into a reopen. It is written
  straight to the store (the way `session_git` writes), so only while no runtime
  owns it: after the connection and before the attach is sent, by the close
  below, and removed by `scope.clear` after a first open's capacity refusal. A
  `StaleIncarnation` from the executor fails the open naming both numbers, except
  in one case: when the record never saw the close of the incarnation it just
  attached under (`closed: None`) and the executor reports that same incarnation,
  the scope is closed cleanly there. The open then asks the executor to close it
  (a closed scope answers its stored outcome), records the answer, and attaches
  once more at the incarnation the record now allows.
- **Close.** `custody.Workspace` (after `Services`, before `Mcp`) runs
  `plane.close`: ask the executor to close the scope, record what it reports,
  stop the owner port. An unanswered or refused close records nothing and still
  succeeds, since the scope is then open on the executor and the next open
  rebinds it; failing custody over an unreachable machine would only hold the
  reservation. `plane.fatal` is empty, so a partition is not a fatal root.
  `close_instance` stops the broker and helpers only for a local workspace.
- **Settled.** The port's reconciler acknowledges a key when `workspace.settled`
  says this session no longer holds the call pending: the operation's state is
  gone, or its `Tools` batch for that step no longer lists the call as planned or
  running. A staged, interrupted or aborted call is therefore settled; a call
  still running is not. The host retires the row on the acknowledgement and keeps
  a tombstone for the key until the scope's incarnation changes, so a `Run` for
  an acknowledged key, which a dead runtime's effect process can still have in
  flight, is answered `RunLost` and never starts (`Existing(Acked)` in
  `admit_run`; a `Query` reports `Unknown`).
- **Jobs.** `plane.live_jobs` reads the `job/*` cells from the session's store
  and builds the board with `jobs.live_board_of`.
- **Refused or omitted.** Extension tools (`tool_placement` answers `Error(Nil)`,
  so none are registered, with one notice per extension installed on the
  executor) and operator directory additions (`resolve_directory` refuses).
  Owner-bound code-mode capabilities
  (`strand.*`, `notes.*`, `schedule.*`, `peer.*`) are answered:
  `OwnerServices.capability` is `owner_codemode.answering` over the session's
  own Agency, scheduling door and peer wiring, where a local session keeps
  `no_capability` because it never calls it.

What `assemble_in` does not do for a registered workspace, and which is why
nothing touches the registered name: `workspace_plane.prepare` is skipped (it
discovers the toolchain, composes the base, creates the blob store, tool
home, tmp and scratch directories, and `blobs.adopt_legacy` does not run); `start_local` is replaced by the attach (the
helper pool, executor, broker, jobs, scratch, LSP and code-mode host live on the
executor); `code_mode_mcp` is replaced by `started_mcp` over only the
orchestrator-placed servers, whose façades the owner port hands the executor
in its `McpPlan`;
extension
discovery and registration are skipped; `resolve` skips `find_helper` and
`gocache.locate`. The rest reads only the orchestrator's own files (session,
index, memory, home, skills), the census, or the executor through the broker
handle. Owner tools still run `wiring.run_tool` here; with no directory
additions and no filesystem grants for them, `revalidate` has nothing to stat.

Invariants:

- One `Surface` per session open. Do not attach per strand or per driver restart.
- The hook wrappers (`hookserve.wire`, `extension/hooks.wire`) must carry
  `tools.recover` forward; they run after the surface is composed.
- Anything that puts an absolute deadline in a `CallSpec` for the executor's
  broker reads `Half.call_clock`.
- Never write the scope cell while a runtime owns the store.

Tests: `remote/workspace_test` and `remote/scope_test` (real host and ledger, fake
plane via `support/remote_orchestrator`) cover each incarnation shape, token
rotation with recovery, the settled rule, the clock and jobs;
`remote_assembly_test` assembles a whole registered session under custody and
drives a scripted model through a workspace tool and an owner tool.
Routing a workspace tool to the owner path fails `a_workspace_call_runs_on_the_executor_...`,
attaching at the stored incarnation after a clean close fails the reopen tests, and
dropping the clock offset fails `the_non_tool_clock_reads_the_executors_timebase_test`.

## Background code mode and MCP on a registered session (protocol 078 addendum)

The protocol-change/078 addendum "background code mode and MCP façades on a
remote session" is the rule book; `docs/architecture/distributed.md` has the
diagrams. In one paragraph: the orchestrator keeps the execution's durable
record in `async_runs` exactly as a local session does, and the executor only
runs the program, under the ledger key `(session, op, "async/<id>", 0)` with
tool `execution` (`protocol.execution_key`, `protocol.execution_id`).

- **Launch.** `code_mode` with `mode: "launch"` runs on the executor as a tool
  call. Its tool shell sends `OwnerMessage.LaunchExecution(terms)` over the
  owner link; `owner_port.serve` hands it to `Executions.launch`, which is
  `async_codemode.remote`: it claims the record (`Starting`, with
  `Launch(step, source_index)` naming the launching call, F5) through
  `async_runs.launch_fallible`, and the record's worker calls
  `HostLink.start`, i.e. `surface.start_execution`, which sends
  `StartExecution(key, incarnation, token, terms, remaining_ms)` and repairs a
  dropped connection with the same start forever. The host admits the key
  through the same `admit_call` a `Run` uses, runs `Plane.execute` (the
  executor's `codemode.execute` under step `async/<id>`), commits the stored
  value before any reply, and answers `ExecutionFinished`, `ExecutionLost` or
  `ExecutionRefused`. A result larger than
  `Config.execution_result_bytes` (1 MiB, the reservation per row, per
  executor) is stored as an errored value naming its size.
- **Interact.** `check`, `send`, `join` and `cancel` run on the executor as
  tool calls too (`code_mode` is placed there by name) and cross as
  `InteractExecution`, which `async_codemode.interact` answers from the
  record. They wait out a link cut like any tool call; that is a documented
  limit.
- **Owner-bound calls from the program** carry step `async/<id>`.
  `owner_codemode.answering_executions` binds them to the record (it must be
  starting or running, the call's strand and operation, and name its launching
  call) and answers with the arms a local background program gets; a closed
  record is refused `execution_closed`, a missing one `execution_unknown`.
  `owner_link.patience` (F1): `execution.receive*` waits out a cut within its
  own `within_ms` and then answers "no input yet" (`CapOk(NilValue)`);
  `execution.ready`, `progress` and `delivery` wait up to the 120-second
  capability budget and then deny; every other owner-bound call is denied at
  once as before. Waiting is safe only because each of those calls may be sent
  twice.
- **Stop.** A record closes on a recorded decision only (cancel, abort, stop,
  deadline, idle, restart). `async_runs.Wiring.abort` is then
  `Hands.stop_execution`, a `StopExecution` cast: `exec_ledger.stop_or_fence`
  turns an admitted row unknown (`Stopped`) or bars a missing key (`Barred`) in
  one transaction, and the host halts the program with `Plane.abort_step`.
  `noconnection` never stops anything.
- **Reconcile.** `owner_port`'s reconciler lists running executions with
  `HostLink.list` (`Unacked.executions`) and stops each whose
  `Executions.standing` is not `RecordLive`; it acknowledges an execution row
  only when `workspace.settled_by_kind` finds the record `RecordClosed`, so a
  value the worker has not read is never discarded.
- **Recovery.** After an orchestrator restart `async_runs` asks
  `Wiring.surviving_value`, `AskWhere(read)` for a remote session
  (`Hands.execution_lookup`, `surface.query`, 5 s), about each record still
  starting or running: `Lookup.Executed(value)` keeps it finished, anything
  else loses it and stops it. The questions run all at once in a weft run
  beside the service (`ask_survivors`), and their answers arrive as
  `Recovered` messages, so the service answers checks and launches while an
  executor is unreachable; such a record reads as running until its answer
  lands. A local session's `NothingSurvives` loses every unfinished record
  before the service serves any request.
- **MCP placement.** `catalog.McpServer.runs_on` is `RunsOnOrchestrator`
  (default) or `RunsOnExecutor`. For a registered session `serve` starts only
  the orchestrator-placed servers, gives the owner port their façades as
  `McpPlan.served` and the executor-placed names as `McpPlan.expected` (the
  executor's plane build asks for it with `AskMcpPlan`), and logs each
  `remote_census.McpStatus` as `mcp.ready` / `mcp.unavailable` with
  `placement: executor`. The executor starts expected servers from its own
  `[mcp.<name>]` table (`executor_plane.Machine.mcp_servers`,
  `catalog.parse_mcp`), refusing a missing one with "this executor declares no
  [mcp.<name>] table", and answers their calls locally
  (`owner_codemode.over_owner_serving`). The executor's client is filed under
  `custody.Mcp`; closing kills the server at once and a process whose exit is
  not witnessed within 5 s is logged
  `executor.mcp_retirement_unconfirmed`, never counted as `UnknownCleanup`. The
  plan is fixed for an incarnation: a `Rebound` attach keeps the plane's plan
  and census.

Invariants that break things when violated:

- The record is claimed before its worker starts, and every close decision is
  durable before the stop is sent; a stop is always a cast that the reconciler
  repeats.
- Never acknowledge an execution row whose record is live
  (`settled_by_kind`), and never stop a program on `noconnection`.
- `StopExecution` must bar a key with no row, or a start a dead worker sent
  before the record closed runs the program after it was cancelled.
- Only the `execution.*` calls named in `owner_link.patience` may wait out a
  cut; anything not idempotent or keyed keeps the immediate denial.

Tests: `remote/host_execution_test` (admission, finish, stop and fence,
oversized values, restart), `remote/owner_link_test` (F1 over a real link
cut), `remote/owner_port_test`, `remote/workspace_test`
(`settled_by_kind`), `async_runs_test`, `agency_test` (F5),
`owner_codemode_test` (an executor-placed server answered locally),
`catalog_test`, `mcp_test`, `remote/codec_test`; across two shipped daemons,
`daemon_shipped_remote_background_test` (input, progress, a cut link, an
executor restart, an orchestrator restart that keeps a finished value) and
`daemon_shipped_remote_mcp_test` (each placement and a missing executor
table). The P model `protocol/models/remote-execution` covers the execution
path with mutants M8 to M12.

## The executor role (protocol 078)

A `loomd` whose `--config` file has `[distribution]` and at least one
`[workspaces.<name>]` row serves those checkouts to the peers it pins.

- `client/workspaces` decodes `[workspaces.<name>]` (`root`: absolute, no
  `..` segment; `mode`, `shared` or `worktree`; and `base`, only with `worktree`,
  which parses into `Mode = Shared | Worktree(base)` so a base on a shared
  workspace cannot exist) the way `client/executors` decodes executors, and requires
  `[distribution]`. `catalog.parse` validates it; `catalog.parse_lsp` reads only
  the `[lsp.<name>]` tables because an executor has no model catalogue. A new key
  means `workspaces.row`, `scripts/config_keys.sh` and `docs/configuration.md`
  move together.
- `client/executor_plane` is the real `PlaneFactory`. `machine` reads this
  executor's own settings once (`--helper`, `--config`, `--codemode-seed`,
  `--best-effort`, `--full-enforcement`, `--read-scope`, `--network`,
  `LOOM_HELPER_POOL`, `LOOM_DISABLE_TOOLS`, and the `[tools]`, `[workspace]`,
  `[lsp]`, `[jobs]`, `[secrets]` tables). `factory` resolves the workspace name
  against the rows, canonicalizes the root, creates `<state>/scopes/<session>`
  fresh (the helpers' scratch lives there; the session name is validated before
  it names a path), creates the session's blob store (below), and calls
  `workspace_plane.prepare` then `start` with the
  `OwnerServices` from the `AttachSpec`, `owner_codemode.over_owner` as the
  owner's code-mode arms and `codemode_wiring.seam` with
  `owner_codemode.advertising_peers` as the `code_mode` tool. The census it
  returns is
  `RemoteCensus` (plain data plus the broker's subject; the prompt facts are read
  once, at attach; `evolution` is `Compiles(identity)` or `Uncompiled(reason)`,
  below). `workspace_plane` itself is unchanged apart from `WorkspaceSpec.blob_root`
  and `Started.view`.
- **The evolution plane** (protocol-change/098). When a scope has a code-mode
  configuration, `executor_plane.evolution_of` computes the compile identity
  once (`executor_evolution.identity`) and starts one `executor_evolution` actor
  for the scope, over a `local.Config` built from this machine's own inputs:
  `Built.code_mode` without its evolution door, the plane's base policy and
  environment, `serve.hook_coordinates_at` for the hook coordinates, memory
  through `extension_memory.over_facts(spec.owner.facts)` (written back to the
  owner under the reserved `ext/` prefix), secrets from the executor's own
  `[secrets]` table and environment (`secret.lookup(machine.secrets, ..)`, the
  store MCP and the workspace plane read, never the orchestrator's), and
  `<state>/evolution/run/<session>` as the candidate scratch. The `view` is
  `Started.view`, the `WorkspaceView` `plane_over` already builds, kept out of
  `WorkspacePlane` because that record is copied into every process holding the
  instance. The actor is filed as `#(custody.Evolution, retire_all)`, which
  ranks before the broker and the helpers, and `host.Plane.evolution` is its
  `plane`. A scope with no code mode, or whose identity cannot be observed,
  starts no actor, files nothing and reports `Uncompiled` with the toolchain's
  reason. `<state>/evolution` is created before the base policy is built and
  masked from the session's own jails (`workspace_policy.protecting_evolution`,
  a conditional mask like the memory files); a candidate's build jail lifts
  the mask for its own directory and narrows its readable roots to it, which is
  what separates one scope's build from another's. The per-session scratch is
  removed on `AllRetired` with the scope directory. A generation's retire runs
  inside its owner task (`Perform`), because `local.stop_host` unlinks the
  extension host from the process that runs it before it kills it and the host
  is linked to the owner.
- **A remote session's blobs.** They live in `<state>/blobs/<session>`, passed as
  `WorkspaceSpec.blob_root`. Not in `<state>/scopes/<session>`, which is removed
  when a scope retires cleanly while a reopened session must still read the
  blobs its transcript names; and not in the checkout, for the reason the
  daemon keeps its own out of the workspace. `blob_directory` validates the
  session name like the scope directory does and creates the store private if
  it is not there, adopting it if it is, and nothing removes it. The base the
  factory composes carries `workspace_policy.protecting_blobs` for it, so every
  jail on the executor masks it (the state-root masks name the entries the
  daemon writes, not this directory), and `tools/fs` still reads it. The
  census carries it (`Census.blob_root`), so the owner sees the root. No
  `adopt_legacy`: it copies what an earlier release left in a workspace, and
  no release wrote a registered session's store into a checkout.
- The plane's cleanups cannot go to custody, because the factory runs in a
  short-lived weft run. The `Retain` it passes files each `(Part, cleanup)` in the
  build process and calls `transfer` (unlinking the build from the resource).
  `retire` runs them in `instance_owner.Part` order after the language servers
  and the scope's children, and reports `AllRetired` only when nothing failed and
  the `Helpers` cleanup (`executor.close`, which ends in `exec.close_pool`)
  succeeded. No helper cleanup means `UnknownCleanup`. The scope directory is
  removed only on `AllRetired`.
- **Worktree workspaces** (protocol-change/095). `executor_plane.worktrees_of`
  starts `client/worktrees` (the sandboxed Git of `client/worktree_git` and one
  gate for each worktree workspace) and `factory` takes the result. For a
  worktree workspace `build` calls `worktrees.open`, which creates, adopts or
  recreates the session's tree at `<state>/worktrees/<workspace>/<session>` on
  `loom/<session>`, and builds the plane over the tree's path, so `Built.root`,
  the policy's writable root, `seed_of` and `gocache_of` all see the tree. A
  failed open is `host.WorktreeNotMade`, answered as `WorktreeFailed`; a build
  that fails after the tree exists settles it. `plane_over`'s `close` calls
  `settle_tree` only after `AllRetired`: a clean tree (`git status` with
  `.codemode` excluded, and a symbolic HEAD) is removed, anything else kept.
  `protecting_siblings` masks `<state>/scopes` for a worktree session (sibling
  trees are not masked: a per-sibling mask goes stale when a sibling closes and
  the Linux helper then refuses every call). The ledger rows are `exec_ledger.Tree`, written from
  `exec_ledger.connect`ed connections of the gates' own, never the host's.
  Reconciliation is the gate's first job. Nothing deletes a branch or a directory
  the ledger does not name; `forget_directory` deletes only the layout's path for
  the session. `daemon/executor_cli` has `release --worktrees` (`worktrees.sweep`).
  Tests: `worktrees_test` (the lifecycle against a real repository, the
  reconciliation matrix, the operator sweep), `executor_worktree_test` (the plane,
  the jail and the close through the host), `daemon_executor_cli_test`.
- **A session's own worktree on a local folder** (protocol-change/133). A session
  created with `worktree` (`manager.Creation.worktree`, the control member
  `{"base"}`, `loom --worktree`) works in a linked worktree of its folder.
  `client/local_trees` is a registry process started with the daemon
  (`main.start_local_trees`) that starts one `worktrees.start` service for each
  folder, named `local-<sixteen hex of the SHA-256 of the folder>` and built the
  way `project_env.worktrees_for` builds one, so the folder's sessions share one
  gate. `main.placed_in_worktree` runs in the session builder before
  `serve.resolve_managed`: it reads `manager.worktree_base`, opens the tree and
  hands `resolve_managed` a registration whose `workspace` is the tree, so the
  settings, the jail's roots and the Git widening are the tree's. The
  registration the rest of the build sees keeps the folder (domain key, memory,
  grouping). `assemble_in` files `Settings.released` as the session's `Workspace`
  custody part (the part a local session otherwise lacks), which custody runs
  after `Helpers`, so a tree is judged only once its helpers are confirmed gone
  and an uncertain retirement never reaches it. It is filed before the workspace
  half starts, so a half that fails to start still settles its tree. `server.create_session` refuses a worktree of a
  folder with no `.git` directory (`not_a_repository`) before reserving. The base
  is a side table of the catalogue (v24) read by `manager.worktree_base` and, for
  a listing page, `manager.worktree_bases`; `server.with_worktree` adds the
  `{base, branch}` member to the create reply, `sessions.get` and
  `sessions.list`. A kept tree is not covered by `executor release --worktrees`.
  Tests: `local_trees_test`, `daemon_server_test` (the wire and its refusals).
  The CLI fixtures check both enforcement postures: a missing delegated cgroup
  must refuse without changing either tree, even for a forced removal; the
  delegated Linux jail lane runs the same module and requires success.
- `daemon/main.start_executor` starts `remote/host` under `address.default()`
  with the ledger at `<state>/exec-ledger.db`; a daemon with no rows starts
  nothing. The host is unlinked and monitored; its death halts the daemon.
  Rows are checked to be directories at startup (`existing_roots`) and again at
  each attach.

Tests: `executor_plane_test` runs the factory over a temp checkout with the
shipped helper (write then read, `bash`, close then reopen, a blob written in
one incarnation read after the reopen and kept out of the checkout, an unknown
workspace, the census walk for function values and its `term_to_binary` round
trip, an 8 MiB read, the `code_mode` description listing the owner-bound
capabilities where a seed exists, a real program whose `strand.roster` and
`notes.put` reach the owner's Agency through the owner port where the host
has a jail, and `retire` with injected cleanups; with a seed and a jail, the
evolution plane's stage, promoted run, undeclared hook, retire, close without a
retire, evaluate with a duplicate key, and the `Compiles` census).
`daemon_executor_test`
covers the boot decision. `remote_nodes_test`'s `remote_workspace` scenario
serves a real workspace to a second node. Making `retire` ignore the helper
witness fails `a_scope_with_no_helper_cleanup_has_no_witness_test`; building the
plane back inside the host actor fails the two build-isolation tests in
`host_test`.

## Executor pools (protocol 078)

A session may be created in a `[pools.<name>]` instead of on one executor
(`sessions.create{pool}`, exclusive with `executor`). The executor is chosen when
the session first opens and then never again.

- `client/executors` also reads the optional declarations of a row: `platform`
  (`<os>/<architecture>`, the label `system_prompt.platform` writes),
  `enforcement` (`enforced` or `degraded`, the census's `PromptFacts.helper`) and
  `toolchains` (`codemode` or an `[lsp.<name>]` key). They are the operator's
  claims. `executors.contradiction(row, observed)` compares them with what an
  attach census says and words both values; a row that declares nothing, or that
  provides more than it declared, is never contradicted. `client/pools` reads
  `[pools.<name>]` (`executors` in listed order, plus the same three keys as
  requirements) and `pools.candidates(pool, configured)` is the whole filter, a
  pure function of configuration: an executor that declared nothing cannot
  satisfy a requirement. `catalog.parse` validates both tables.
  `pools.spread(candidates, open)` is the only ordering: it sorts the candidates
  by the open scopes this orchestrator holds on each, fewest first, and the listed
  order breaks ties, so a pool nothing uses is first-fit. `workspace.pooled` takes
  a `claim` function, called once per first open with a chooser from the counts
  to the executor names in order. `daemon/main` implements it with
  `manager.claim_placement(registry, session, resident, choose)`, where
  `resident` is `ledger_holdings.resident_in` (the resident count of
  `placements`, by executor name, made from the rows of the registry's running
  slots that the turn reads itself, so it is bounded by the session limit and
  never walks the catalogue; an unknown tally is an empty dict and so the listed
  order). A session is resident only after its attach, so the registry's
  `Book.claims` (session to executor) adds one count per session still being
  built, runs `choose` and stores the head of its answer, all in the one
  `ClaimPlacement` turn, which is what makes concurrent opens see each other. A
  claim is live only while its session's slot is waiting or building
  (`live_claims`), so nothing releases it: a resident, failed, closing or removed
  slot stops counting, and each claim prunes the dead entries. `seed_executor`
  re-points a claim at the executor that took the scope. Asking twice replaces
  the session's claim. Down and full executors stay in the list and the attach
  skips them (`placement_claim_test` runs eight concurrent claims over four
  executors).
- `workspace.attach` is the placement loop (read its module doc for the order of
  steps). The scope record names the executor, and it is written after the
  connection and before `Attach` is sent. That one ordering is what makes "a
  session whose record names an executor has only that candidate" structural, and
  a reply lost after delivery is retried against the same machine, where the
  ledger's `Rebound` arm makes it converge. A first open (no record) goes to the
  next candidate on exactly two outcomes, both of which prove no scope exists: the
  connection failed, or the executor answered `CapacityExhausted` (decided inside
  the attach transaction before any plane is built). After the capacity refusal
  the record is cleared. A capacity refusal at reopen, an unanswered attach, a
  version or workspace refusal and a build failure all fail the open and leave the
  record where it is. The census is compared with the declaration after the attach;
  a contradiction asks the executor to close the scope and fails the open.
- `workspace.Placement` is three functions so that the configuration and the
  catalogue stay outside this module: `first` (the candidates for a session with
  no record, or why there are none), `named` (a configured executor by name, for
  a record that names one) and `chosen` (told the executor after every successful
  attach, because an earlier open whose reply was lost may have named it without
  the catalogue hearing). `workspace.fixed` and `workspace.pooled` build them.
  `chosen` is `manager.seed_executor`, a cast that runs `catalogue.seed_executor`
  in the registry's turn, which writes the `executor` column once, only for a
  registration with a pool and no executor.
- The catalogue is at version 16 (v13 adds `catalogue_session_moves`, the
  custody of a session moving between orchestrators, read with
  `catalogue.custody`; v14 adds the deletion mark; v15 adds `catalogue_delegate_sessions`, read by the
  registry's `movable` check and written by `manager.delegate_session`; v16
  adds that table's `state` and `catalogue_remote_releases`, see "Release").
  `Registration.pool` is part of the creation
  request and `reserve_creation` compares it, and for a pooled request it does not
  compare the executor, which is the first open's choice (`named_same_executor`).
  `view_json` adds `executor` and `pool` members only when non-empty. The control
  decoder refuses `executor` with `pool`, a `workspace_private` scope and a
  workspace that is not a registered name; `server.create_session` answers
  `pool_unknown` for a pool the daemon does not configure.
- `LOOM_EXECUTOR_MAX_SCOPES` (`executor_plane.scope_limits`) lowers the number of
  scopes an executor admits before refusing an attach; the ledger default is 16.
  It is how a test makes an executor full.

Tests: `remote/placement_test` runs real hosts and ledgers, each with a limit of
one scope and its own name, in one VM, and covers the order, a connection that
fails, a pool full everywhere (the record is withdrawn), a reopen into a full
executor, a bound executor that is down, a link that breaks after the attach was
delivered (`remote_orchestrator.lossy_link`), and declarations the census
confirms and contradicts. `daemon_registered_test`, `daemon_protocol_test`,
`executors_test` and `pools_test` cover the wire and the tables, and
`daemon_shipped_remote_pool_test` boots an orchestrator and two executors with
`support/remote_daemons.trio`. Dropping the record write before the attach fails
five tests of `placement_test`, and letting a reopen treat a capacity refusal as
"next" fails `a_reopen_into_a_full_executor_never_moves_to_another_test`.

## Two orchestrators (protocol 078, phase 3)

A deployment may run two orchestrators, each with its own catalogue. A session is
created on, and owned by, the orchestrator the client is connected to, and a
daemon asked about a session its catalogue lacks asks the others which one holds
it. The decision is the owner's option C: a Khepri-shaped directory interface
backed, for now, by a parallel lookup over pinned peers; each catalogue stays the
source of truth; phase 5 added the write half (`activate`) and kept the catalogues
as the authority (the next section); failover is deferred.

- `client/orchestrators` decodes `[orchestrators.<name>]` (`node`, which must be a
  `[[distribution.peers]]` node as an executor's must, and an optional `address`
  held to `host/claim.remote_address`, so a bearer never goes over cleartext to a
  remote host or into a URL with credentials). Two names for one node are
  refused. `catalog.parse` validates it and `daemon/main.prepare_startup`
  captures it in `Config.orchestrators`; a new key means `orchestrators.row`,
  `scripts/config_keys.sh` and `docs/configuration.md`.
- `remote/address` is `Address(message)`: the node and a `Name(message)`, no longer
  pinned to the executor host's `HostMessage`.
- `remote/orchestrator_port` is the answering end: one weft actor per daemon under
  the fixed name `loom_orchestrator`, with its own closed `Message` (`Owns(session,
  reply)`) and `Ownership` (`Owned | NotOwned`). It reads the catalogue through a
  function `daemon/main.catalogue_holds` builds over `manager.get`: a registration
  in any state and either visibility is `Owned`, a missing one `NotOwned`, and a
  read that fails sends nothing, so the asker's deadline reports it as unreachable
  and a fault is never mistaken for proof. `daemon/main.start_orchestrator_port`
  starts it, linked to the process that runs the daemon's services, whenever
  `[distribution]` is present, whether or not the daemon lists any orchestrator.
  `ask` takes the monitor before it sends, as `surface` does, so a node that is
  already gone ends the wait at once.
- `client/session_directory` is the interface: `Directory(lookup)` answering
  `Ok(Here)`, `Ok(Elsewhere(Orchestrator))`, `Error(Unknown)` or
  `Error(Unreachable(names))`. `peers` is the phase 3 backing: the local
  catalogue first, then every configured orchestrator at once in one weft run
  under `deadline_ms` (2 s), each task `distribution.connect` then
  `orchestrator_port.ask`. `decide` is the pure policy: the first holder in
  configuration order wins over any silence; with no holder, any silence makes the
  miss `Unreachable`; only a full set of "not held" is `Unknown`. A callback that
  crashes or runs past the deadline is silence. Nothing is cached, registered or
  retried, and no connection is made at startup. One command retries:
  `peers.link` has no outbox and no client retry behind it, so a link whose
  lookup finds the owner silent calls `Directory.settle` (`settle_over`: every
  listed orchestrator connected at once under `settle_ms`, 5 s) and asks once
  more, because the silence may be a first TLS handshake that outlasted the
  lookup's `connect_ms` (1.5 s) and finishes in the background
  (`daemon_shipped_peer_mail_test`'s slow-handshake test).
- `daemon/server` takes the directory as `Config.directory`
  (`session_directory.none()` when there is no distribution or no orchestrator).
  `dispatch` runs `sessions.get` and `sessions.open` as it always did and, only
  when the answer is `not_found` and the principal is the owner, asks the
  directory (`redirected`): `Elsewhere` becomes `not_owner` with `orchestrator`
  and the row's `address`, `Unreachable` becomes `owner_unreachable` with
  `orchestrators`, and `Here` or `Unknown` leave `not_found`. A member is always
  `not_found` and the directory is not asked, because a member's standing is the
  owning daemon's to judge; a stale epoch is refused before the lookup. Control
  refusals are the `Refused(code, message, detail)` record, whose `detail` is
  empty except for these two, and `refusal_with` writes the members.

Not built, on purpose: a merged `sessions.list`, a `register` step (ids are UUIDv7
and creation is local), a `not_owner` on the session socket, an address advertised
by the owner, any automatic follow (a client would need a credential for a second
daemon), and a new constructor on `remote/protocol.HostMessage`.

Peer mail across orchestrators (protocol-change/078, the peer mail addendum). The
only same-node assumption in peer mail was the recipient's `peer_mail.Endpoint`,
so the work is a second kind of endpoint and a directory that returns it:

- `orchestrator_port.PeerCommand(session, command, reply)` is a second `Message`
  beside `Owns`. `served` names every `peer_mail.Command` constructor and accepts
  only `Allow`, `Revoke`, `Deliver`, `SentReceipt` and `Roster`; any other
  (`Inbox`, `History`, `Link`, `Describe` (the write of the recipient's own
  self-description), `Outbox*`, ...) is answered `Refused(peer_unserved)`
  without calling the handler, and a new `Command` constructor is a compile error
  there until someone decides. The handler is the `start_serving` argument;
  `start` keeps its signature and refuses every peer command.
  `daemon/main.peer_command` is the production handler: `manager.resolve`, then
  the resident's own endpoint. A session not resident here answers
  `peer_mail.not_open_reason` when this catalogue holds it and
  `peers.not_running` when it does not. The command is plain data. The port runs a
  command in its own loop, so a wedged session delays the next `Owns` by at most
  the Agency's 5 s holder timeout.
- `orchestrator_port.Describe(session, reply)` is a third `Message` (a constructor
  an older port lacks raises `case_clause` and halts it, and a new
  `peer_mail.Command` would too, since `served` has no catch-all, so the port
  assumes same-build peers): what this
  daemon's catalogue says about a session, answered in the port's own turn by the
  `start_with` argument `Describer` (`server.local_description`, which is
  `manager.get` and `view_json`, and `moved` for a tombstone). It never opens the
  session, so a saved one is described. `start`, `start_serving` and
  `start_importing` refuse every description with `peer_unserved`.
  `orchestrator_port.ask_description` is the asking end.
- `remote/remote_peer` builds the other end. `at(address, session, within_ms)` is
  an `Endpoint` whose `call` monitors the port (`address.watch`) before it sends,
  then waits for the answer, the `DOWN` or the deadline: an answer is `Ok` or
  `Refused`, except that the text `peer_mail.not_open_reason` is `NotOpen`
  (`failure_of`, the one place the wire text becomes the variant);
  `noconnection`, `noproc` and the deadline are `Unreachable`. `wait_ms` is the
  bound: `read_ms` (2 s) for a `Roster`, `call_ms` (7 s) for everything else.
  `over_distribution(membership)` resolves the pinned peer, connects (1.5 s) and
  asks with `call_ms` (7 s). A reply after the deadline reaches nobody, which is
  the lost-reply case the outbox expects: the retry gets `same_receipt`.
- `session_directory.Directory` has a second field, `reach(orchestrator, session)
  -> Endpoint`, and a third, `describe(orchestrator, session) ->
  Result(JsonValue, String)`. `none()` and `peers()` give an endpoint that is
  always `Unreachable` and a description that is `owner unreachable`;
  `with_reach` and `describing` set them, and `daemon/main.session_directory_of`
  sets `remote_peer.over_distribution` and `session_directory.description_over`
  (2 s once connected).
- `peers.routed(local, sessions)` is the one `Directory.resolve` both
  `server.peer_directory` (control commands, the web page) and
  `main.peer_directory_across` (a session's tools and drainer) use. A session
  resident here is answered by `local` and the directory is not asked. Only a
  miss calls `lookup`: `Elsewhere` gives `reach`, `Unreachable` gives
  `peer_mail.Unreachable`, and `Here` or `Unknown` keep `local`'s failure. `local`
  is `server.local_peer`, which knows the difference: `NotOpen` when this
  catalogue holds the session and it is not resident, `Refused` when it does not.
  `main.peer_directory` keeps its two-argument form with `session_directory.none()`.
  `peers.described(local, sessions)` is the same shape for `Directory.describe`:
  this catalogue's row first (`server.local_description`), otherwise the owner's
  through `sessions.describe`, `owner unreachable` when no owner could be asked.
- `LinkPeers` resolves its target through the directory, so `peers.link` writes
  the grant on the recipient's orchestrator (`Allow`). `unlink_session` revokes
  there (`Revoke`), and an unreachable revoke is reported in `recipient_grant`.
  `peer.sent_receipt` asks the recipient's orchestrator (`SentReceipt`) when the
  sender's own row has no receipt.
- Peer mail reach (the peer mail reach addendum). A recipient on another
  orchestrator lists as a local one does. `peers.roster` asks the owner's
  `Roster` and reads `Error(NotOpen)` as `running: false` with `exported_strands`
  null; an owner that does not answer leaves `running: true` and an `unavailable`
  object, and metadata `unavailable` too, so one silent owner never fails a
  listing. `peers.inspect` takes `wake` from the same `Roster`. The owner lists
  only the strands the recipient granted the asking session, the sender asks only
  about sessions its own links and grants name, and a default link
  (`[peers] default_links`) joins the sessions of one daemon only.
- A recipient its owner holds saved is `NotOpen` and is queued, not refused, here
  and on another orchestrator alike (`server.standing` classifies a non-resident
  session as `Unopened`, `Handed` (a tombstone; waits, so the next lookup follows
  the move), `Archived` (refused: opening needs a restore) or `Unheld`): `peers.deliver` maps it to
  `peer_outbox.NotOpen`, the row stays `pending` waiting for an open, and the
  send answers `peers.queued_unopened`. Each attempt resolves the recipient
  again, so a moved session is followed to its new owner and a deleted one is
  refused `not_running`. protocol-change/077 refused this; its addendum in 078
  records the change. The drainer's backoff and the two refusal texts are in the
  sender outbox paragraph above.

Tests: `orchestrators_test` (the table), `remote/orchestrator_port_test` (the
answers and the silence), `session_directory_test` (the policy, the fan-out's
concurrency and its deadline, a crashing question), `daemon_directory_test` (a
stub directory behind the real control socket: which commands ask, which
principals are redirected, what the refusals carry; and `catalogue_holds` against
a real registry including a reserved and an archived row),
`daemon_shipped_directory_test` (two shipped daemons), `peer_remote_test` (two
real ports in one VM: link, send, receipt and unlink across them, the refused
commands, an unreachable then returning owner under the drainer, a lost reply,
the roster and description of a resident and a saved remote session, a hidden or
unlinked one staying hidden, a send to a saved remote session waiting then
delivered once, expiry, deletion and a move while waiting),
`daemon_peer_lookup_test` (the real registry: `local_peer`, `peer_command` and
`local_description` for a held, an unheld and a tombstoned session), and
`daemon_shipped_peer_mail_test` (two shipped daemons: a send to a stopped
orchestrator is queued and delivered once, and a session stopped on the other
orchestrator is described, listed, queued to and delivered to once it is opened,
over the fixture in `support/remote_duo`).

## Moving a session between orchestrators (protocol 078, phase 5)

An owner hands a session on an executor to another orchestrator with
`sessions.move`. Two catalogue rows are the authority, the source's `moving` and
`moved` and the receiver's `imported`, ordered by a write-ahead intent. No third
store decides and the executor records no owner; its incarnation fence is a second
guard, because a copied cell makes the receiver attach at `incarnation + 1` and
the executor refuses the old token by value. The storage half is in
`packages/storage/CLAUDE.md` (`Custody`, `export_closed`, `release_export`,
`domain.import_session`). `docs/design-notes/distributed-runtime.md` section 8 and
the protocol-change/078 addendum on moving a session have the protocol.

- `session_move` is the vocabulary and nothing else: the six `Step`s (and `Checkout`, taken only by a session that works in a directory on the source), the `Manifest`
  (the registration without its path and configuration, which name files on the
  source's machine), `Chunk`, `Activation`, `Stage` (`Absent | Received |
  Activated`), `Verdict` (`Accepted | Refused(Refusal) | Failed`) and the file and
  lease-owner names. It performs no I/O, so the mover, the importer and the port
  import it without importing one another.
- `daemon/manager` carries the catalogue half. `begin_move` commits `moving` and
  cancels the slot in one registry turn, so nothing can open the store after the
  intent. `prepare_slot` reads the custody row and refuses `moving` and `moved`
  (`SessionMoving`, `SessionMoved`), before it reads visibility; restore, delete,
  rename and isolate refuse them too (`AdminMoving`, `AdminMoved`). Archive
  refuses `moving` only: the stub of a `moved` session may be archived, and its
  tombstone keeps naming the owner (protocol-change/078, addendum). `movable` refuses a session with no executor, an
  archived one and a reserved one (`AdminNotMovable`). `finish_move`, `abort_move`,
  `moving_sessions` and `custody` are the mover's reads and compare-and-sets, and
  `import_session` registers, records the import and renames the copy into place
  in one turn, finishing the rename for a repeat and removing a late duplicate
  instead of putting it over the placed file. It reads whether the import already
  committed before it checks for an open slot, and `AdminBusy` refuses a first
  import only.
- `sessions.move` also refuses a session that still serves a selected extension
  or program: the selection lives in this daemon's evolution catalogue and the
  manifest does not carry it. `server.selections_stay_behind` reads
  `evolution/store.session_selections(<state>/evolution, id, clock)`, which lists
  the `Session`-scoped selections whose approval still holds (a revoked
  selection serves nothing and is not listed; `evolution revoke` is the remedy
  the refusal names) and answers `[]` without creating anything when there is no
  `evolution.db`. It runs in `move_session` and not in `movable`, outside the
  registry's turn, because the catalogue open waits up to one second on the
  store's lease. A `Workspace`-scoped selection does not block a move.
  A catalogue that cannot be read refuses the move too.
- A refused `sessions.move` or abandon carries its cause in the error's
  `message`. `dispatch` serves the two commands through `move_command` and
  `abandon_command` (not `dispatch_class`, whose refusals are bare codes), and
  `move_refusal_words` words each `MoveRefusal`: a reason the registry or the
  daemon's checks wrote (`AdminNotMovable`) is passed on as it is, the rest are
  fixed sentences, and nothing names a path or quotes a catalogue's own error. The
  pages still word the refusals in their own fixed sentences. How a move ended is
  not readable after the fact: it is the daemon's log, `daemon.move_finished` or
  `daemon.move_aborted` with the reason.
- The move's log lines: `session_mover` writes `move_finished` and `move_aborted`;
  `move_checkout` writes `move_checkout_captured`, `_sent`, `_applied` and `_closed`
  (session, op, state's short hash, bytes, `elapsed_ms`); `session_importer` writes
  `move_imported` and `move_activated` on the receiver. A stall is logged by
  `session_movers` through `session_mover.note_stall`, after the first, second,
  fourth, eighth attempt and so on (`stall_is_logged`), from a count kept on the
  mover's `Entry`.
- `remote/orchestrator_port` gains `Import`, `ImportStatus` and `Activate` beside
  `Owns`, and `Ownership` gains `Moved(to)`. The daemon supplies an `Importer` of
  three functions, so the port knows neither the catalogue nor the filesystem. A
  daemon that never receives sessions starts the port with `declining()` and
  refuses all three. Pieces and the status run in the port's own turn, so the
  pieces of one copy land in order; `Activate` hashes and opens a whole file, so it
  runs in a task linked to the port and cancelled with its requester, and `Owns` is
  never kept waiting behind it.
- `session_directory` is `Directory(lookup, activate)` and `Courier(send, stage)`.
  A catalogue's own tombstone answers `lookup` as `Elsewhere` with no question to a
  peer, and a peer's tombstone redirects when nobody holds the session. The
  courier and `activate` are built over the pinned connection, one connection
  attempt per call, as `over_distribution` is.
- `session_importer` is the receiving end. `take` writes pieces to a `.part` file
  that becomes the copy only when the last piece lands; a piece that does not
  start where the file stands is `OutOfOrder` and the sender begins again.
  `activate` asks the registry first, and a repeat of the same move is answered
  `Accepted` without looking at the copy or at who asks, using the origin the row
  recorded (an operator who renamed the sender's `[orchestrators]` row meanwhile
  changes nothing). Only then does it check the sender's node against
  `[orchestrators.<name>]`, then the digest, then the scope cell read from a
  scratch copy (opening a session file rewrites it), then the executor row, and
  only then hands the registry the import. A copy refused for a reason a resend
  cannot cure is removed. `stage` returns `Result(Stage, Nil)`: a registry read
  or a copy path that cannot be examined is `Error(Nil)` and the port sends no
  reply, because `Absent` would make the source send the file again to a receiver
  that may hold the session, and `Activated` over an unexamined path could let the
  source retire while a copy still waits.
- `session_mover` is the source's driver. `drive` takes the steps in order and every
  run starts from what is on disk: it reads the row, asks the receiver how far the
  move has got, and does what remains. A move finishes, is abandoned only on an
  answer, or stalls. `Abandon` comes from an unproven cleanup, an executor that
  refused the close, a corrupt or oversized file, a receiver's `Refused` and
  nothing else; silence is `Stall`, because an unreachable receiver may have
  activated the session. A digest the receiver refuses, or a copy it no longer has,
  sends the whole file once more. A send that finds the receiver's stage
  `Activated` goes straight to the retirement. Each step is bounded by a weft deadline of its
  own (`Budget`), and an expiry is a stall. `Environment.after` is told after each
  step; a daemon passes the crash knob and a test passes a recorder.
- `move_checkout` is the seventh step of a move (protocol-change/107, slice 4c), taken
  between the stop and the close by a session whose registration has no executor and no
  pool. `carry` captures the directory with its working tree (`Ports.capture`, the
  daemon's `local_capture`), records the state in a reserved cell of the session file
  (`client/move/checkout`: the operation, the state, `Taken | Done`), pushes it with
  `state_transfer.send` over `Ports.link` (`state_link.via_host`, which resumes at the
  executor's offset), and has `Ports.land` attach a scope for the session
  (`workspace.attach` over the stopped file with `owner_services.declining`), send
  `Hands.apply_state` (a fenced `StateApply`) and close the scope, which writes the clean
  close the later steps read. A rerun uses the cell's state while the store still holds
  it, and a cell for another operation is ignored. Every write of that cell also
  writes `client/moved_calls` (`client/move/interrupted`): the `ReplayNever` calls the
  stopped file holds effect-pending. They ran in the directory, so the receiver's
  `workspace.recover_by_placement` answers them `OutcomeUnknown` without asking an
  executor whose fence would say they did not run. `Refused(stage, reason)` is what
  resending cannot change and abandons the move; `Unfinished` stalls it. The source's
  row is never rewritten: `relocated` gives the later steps a copy of the registration
  with the executor and workspace of `orchestrators.CheckoutTarget`, so the manifest
  carries them. `Environment.checkout` is `None` for a daemon with no capturer.
  `manager.begin_move_from(.., departure: WithLocalCheckout)` admits a local session
  and `server.departure_for` judges the place, the listed executor and a primary
  checkout before it. Tests: `session_move_checkout_test` (the real host, plane and
  stores), `daemon_move_test`, `orchestrators_test`.
- A move back is refused by the receiver, not built (protocol-change/107, the addendum
  "a move back is refused, and an open scope for an unserved name is freed"). `session_importer.not_back_to_a_directory` runs after the sender is
  known to be listed and before the copy is verified: a session whose custody here is
  `Moved`, whose kept registration is local (`move_checkout.is_local`) and whose manifest
  names an executor or a pool is `Refused(Malformed(..))` with the sentence that its
  work is on the executor and that moving it back is not supported yet. The import keeps
  a registration it already holds and replaces only the move row, so without the check
  the session reopens in the old directory without the executor's commits. A variant of
  `session_move.Refusal` would cross the node boundary, so none was added.
- `remote/host.close_unbuilt` closes an attach's scope as retired when the build finds
  the workspace unserved, its root is not a directory, or the session's Git worktree
  cannot be made, for a created, reopened or rebound scope alike, provided
  `holds_nothing`: a rebound scope with a tree record, or with results the attach
  reported unacknowledged or lost, stays open, because it is a session's own and an
  executor restarted with the workspace dropped must not close it. This is what frees the
  open scope that a source dying in the attach leaves, since the retry is a rebound
  attach. `workspace.refused_attempt` still closes only a scope its record shows it
  opened, so after the host's close the source's record still shows an attach with no
  close. The corrected name is attached at that incarnation and the executor answers that
  the scope is there; `workspace.learn_unrecorded_close` asks how the close ended, the
  executor refuses the question under the corrected name for the workspace the scope is
  bound to, and the source then asks again under the workspace the refusal names, which
  the executor answers with the stored outcome of the closed scope, and the attach
  rebinds. A close is not a read, and the ask is safe because the incarnation never goes
  down: a scope seen closed at `held` is open again only at `held + 1`, where the executor
  refuses the ask as stale and the source records nothing. The corrected name lands in one
  move with no operator step (`an_open_scope_bound_to_an_unserved_workspace_is_freed_by_the_retry_test`);
  a name corrected while the scope is still open takes one round of the advice
  (`a_name_corrected_before_the_retry_needs_one_round_of_the_advice_test`).
  `workspace.mismatch_words` is shown for a scope that is open, closing, closed without
  proof or holding a tree, and says so.
  A build that fails before any plane exists for want of a tree or a root is closed the
  same way, because the orchestrator ends a session refused as final and never closes a
  scope it holds no plane for: left open, the scope counted against
  `LOOM_EXECUTOR_MAX_SCOPES` until the executor was restarted. `close_unbuilt` takes
  three failures as "nothing built": an unserved workspace (`NoPlaneBuilt` with the
  `protocol.unserved_workspace` prefix), a workspace root that is not a directory
  (`host.RootNotDirectory`), and a worktree Git could not make (`host.WorktreeNotMade`).
  A rebound scope closes only when no tree record exists, and a failed `git worktree add`
  leaves one itself, so a rebound scope whose own attempt ran Git stays open. The source's
  record stays `open` after such a refusal, so the retry meets `StaleIncarnation` and
  learns the close as it does for the unserved name. A failed `owner_link.start` replies
  `NoPlane` after the scope was admitted and never reaches `close_unbuilt`.
- `session_movers` is the daemon's actor, started beside the orchestrator port and
  linked to the process that starts the daemon's services. `Control` carries the
  listed orchestrators, `begin` and `holds` (the ask of an origin's port). One entry per session;
  `Begin` starts a mover once, a tick runs a stalled one again, `resume` begins every
  `moving` row at boot. It is not the registry, whose turns are bounded by five
  seconds while a move waits an executor's minute.
- `remote/workspace.close_stopped` closes the scope of a session that has no
  runtime and tells `CloseRefused` (final) from `CloseUnanswered` (retried). A
  repeated Close at a closed scope answers the stored outcome (`remote/host`), which
  is how a restarted mover learns a lost reply had landed.
- `daemon/server` has `sessions.move` (owner, epoch, destination in
  `Config.movers.orchestrators`, then `inbound_settled` for an imported session,
  then `selections_stay_behind`, then `manager.begin_move`, then
  `Config.movers.begin`), the `moving` and `moved` members of `sessions.get`
  (`with_custody`) and of every `sessions.list` record (`listed_json`, which reads
  one `manager.custodies` for the page and encodes with the same
  `custody_members`), `moving` on `open` (`in_flight`), and `not_owner` from the
  tombstone for open, restore and delete, and for archive of a session that is
  not moved away (`tombstoned`). `daemon/main`
  builds the movers in `start_movers`, gives the port its importer, and reads
  `LOOM_MOVE_CRASH_AFTER`.

`LOOM_MOVE_CRASH_AFTER=<step>` is **test-only**: it halts the VM the moment the
named step (`intent`, `close`, `cut`, `send`, `activate`, `retire`) is durable,
so `daemon_shipped_remote_move_test` can lose the source at each step. It is read
once at startup, is not a configuration key, and is not an operator setting.

Invariants that break things when violated:

- Once the receiver has committed `imported` under an operation, every `Activate`
  for it is answered `Accepted`, whether or not a slot is open, the sender is still
  listed, or the copy is still there. The source abandons on any refusal other than
  a bad digest or a missing copy, so a refusal after the commit leaves two owners.
  `Move.tla` models it as `RefuseUncommitted`, with `MutantRefuse` as its check.
- A move is begun on an `imported` session, and `sessions.delete` removes one,
  only after the orchestrator it came from answers `Moved` for it
  (`inbound_settled`, through `Control.holds`, outside the registry turn; a move
  is refused `not_movable` and a delete `busy`). `begin_move` replaces the
  `imported` row and `abort_move` deletes it to `resident`, so a move begun
  earlier loses the record the source's retry needs, and a return move meets the
  source's own `moving` row. A delete removes the row, so the retry imports the
  session afresh. Both daemons would abandon and both would be resident. The
  web page's delete in `ui_socket` does not make this check yet. A session
  directory member does not apply this hold (next section): the record decides,
  and the origin's abandon expects its own `moving` record, so it fails once the
  receiver activated.
- The intent is committed in the registry turn that cancels the slot, and admission
  reads the custody row in the turn that reserves a slot. Moving the read out of
  that turn lets a runtime open a file whose copy is being cut.
- Only an answer abandons a move. An unreachable receiver, an unanswered close and
  an expired deadline are stalls. Abandoning on silence can leave two owners.
- The activation is the compare-and-set on the receiver and the retirement is the
  one on the source; `moved` has no way out under the same operation, and a
  returning move needs a new one.
- The receiver reads the copy's cell from a scratch copy and never from the file it
  hashed. A path that holds no file is refused before `scope.read_at` opens it,
  because opening creates a missing file.
- A returning session keeps the registration and mapping its catalogue already
  has; only the custody row changes.
- The cut reclaims its own lease and nothing else's. `sqlite.release_export` frees
  it on abort and before the original is set aside, so a refused move never makes
  the owner wait out ten minutes.

Not built, on purpose: a merged list, an owner column on the executor, resume inside
a file, abandoning after a send except on a refusal, failover, a local-session move,
memory-domain, membership and claim transfer, and a web surface.

Tests: `session_move_test`, `session_importer_test` (the pieces, every refusal, a
return trip), `session_directory_test` and `remote/orchestrator_port_test` (the new
answers and messages), `daemon_manager_test` (the registry's half),
`remote/workspace_test` and `remote/scope_test`, `session_mover_test` (two
registries, the real port and an executor host in one VM: every interruption, the
trip there and back, the movers' retry and resume), `daemon_move_test` (the command,
views and refusals across the real control socket), and
`daemon_shipped_remote_move_test` (three shipped daemons, a clean move and the
source lost after each step). The terminal's side is `tui`'s `sessions_move_test`.

## Subagents on another orchestrator (protocol 084, slices S1 to S4)

Slice S1 of phase 1 is the policy and the messages. Slice S2 is the box's side:
the delegate session and the Agency that serves a remote parent. Slice S3 is the
laptop's side: the stub, the sending end, the second drainer, and the Agency's
spawn, wait and roster. A remote child is always detached, so the laptop has no
run-end path. Slice S4 is the box's deadline tick and retention sweep. The
shipped two-orchestrator test is S5
(`daemon_shipped_remote_subagents_test`, run when `LOOM_BOOTSTRAP_E2E_SERVER`
is set), with the P model in `protocol/models/remote-subagents`.

- `spawners` is the `[spawners.<name>]` table, read by `daemon/main.prepare_startup`
  into `Config.spawners` and validated by `catalog.parse` too. A `Spawner` has its
  `node` (a pinned `[[distribution.peers]]` node no other spawner uses), one
  `Placement` (`OnExecutor`, `InPool` or `InDirectory`, resolved against the
  executors and pools), a `profile` that must be a `[profiles.<name>]`, a `tools`
  ceiling (`default_tools(max_depth)` is every built-in tool except `agent_spawn`
  under a depth of 1, `remember`, `peer_*` and `schedule_*`), `spawn_on`, and `max_depth`, `max_sessions` (at most
  16), `max_within_s`, `default_within_s` and `retain_s`. The decoder refuses a
  `default_within_s` above `max_within_s` and a `retain_s` below it, naming both
  values, because either may be a default the file never wrote. `find` and
  `by_node` resolve a spawner; the port uses `by_node` on the node a message came
  from. A new key means `spawners.row`, `scripts/config_keys.sh` and
  `docs/configuration.md`.
- The orchestrator name grammar is the profile grammar, which excludes `@` and `#`.
  A remote handle's parse (`{strand}#{operation}@{orchestrator}`) depends on that,
  and `orchestrators_test` pins it.
- `remote_spawn` is the plain-data vocabulary: `Parent`, `Origin` (the sender's
  node beside the parent), `CallSite`, `Request` with `Detach`, `Spawned`, `Joined`
  (`Ready | Pending`), `ChildUsage`, and `SpawnRefusal` with `Cap`. It reuses
  `tools/agent`'s `Handle`, `Minter`, `Outcome`, `TerminalResult` and
  `ResultSchema`. S1's temporary `Unimplemented` refusal is gone. The module also
  holds the pure half of taking a message to the Agency: `Terms` (the spawner's
  figures in milliseconds), `Delegation` (the parent, its depth and tools, the
  terms), `agent_request` (judges the deadline and the tool names against the
  terms and builds `tools/agent.SpawnRequest`: a deadline is always finite, above
  the cap is refused and not clamped, a name outside the ceiling is
  `ToolOutsideCeiling`, context is always fresh), `clamp_tools` and `refusal_of`
  (the Agency's refusals as the sender reads them; the one cap refusal is named
  by the number it hit, and a tie is `FanOut`). `join_cap_ms` (25 000) is the
  longest one join waits.
- `orchestrator_port.Message` gains `Spawn`, `Join` and `RunEnded`. `answer` runs
  each through `detached`, as it does `Activate`, so none of them delays an
  `Owns`. `detached` now hands its computation the requester's node
  (`ffi_remote.node_of`, a stock `erlang:node/1` binding: there is no pure way to
  ask where a pid lives). The functions behind the messages are a `SpawnHost`
  that `start_with` takes as a fifth argument. `refusing_spawns()` is the host of
  `start`, `start_serving` and `start_importing`, and answers `UnknownSpawner`.
  `daemon/main.spawn_host(config.spawners, delegates)` is the production host: a
  node no spawner names gets `UnknownSpawner(node)`, and a configured one is
  served by the `agency.DelegateEndpoint` that `delegates(spawner, parent)`
  returns (`delegate_host.resolver` in the daemon). The spawn carries the
  spawner's `delegate_host.terms_of`. A host that crashes sends nothing, so the
  asker's deadline reads silence. `ask_spawn`, `ask_join` and `ask_run_ended` are
  the thin sending ends the tests use; slice S3 builds the real one on
  `remote_peer` and uses the first two. Nothing sends `RunEnded` in phase 1.
- The delegate session (slice S2). `delegate_host.resolver(Context)` is the step
  between the port and an Agency: `manager.delegate_session` finds or creates the
  session of a (spawner, parent session) pair in one registry turn, under
  `max_sessions`, through `create_scoped` with `SessionOnly`, with a request key
  derived from the pair, and records it in the catalogue
  (`catalogue.claim_delegate`). The resolver then waits (`open_budget_ms`, 20 s,
  `weft/poll`) for the session to become resident and returns its
  `DelegateEndpoint`. The endpoint is a field of `serve.Instance` and
  `serve.Resident` (`spawns`), three closures over the Agency holder's name and a
  trimmed `Config`; keep them small, because `manager.resolve` copies the
  projection to the caller. A placement is `creation`: an executor or pool
  workspace is kept as written, a directory is canonicalized.
  `movable` in the manager answers `AdminNotMovable` for a session with a
  catalogue delegate row. Not built in S2: refusing members on a delegate session.
- `agency` serves a remote parent through `delegate_spawn`, `delegate_join` and
  `delegate_run_ended`, each a call into the holder or a wait outside it, and
  `delegate_endpoint` projects the three. `spawn_on` takes a private `Source`
  (`Local | Delegated(Delegation)`). A delegated caller is the reference `^main`
  with the call site's coordinates, so `child_name` and `adopt` run unchanged. For
  a delegated source: the depth is the message's plus one against the spawner's
  `max_depth`; the parent's tools are the message's, clamped to the ceiling before
  the holder sees them; the base configuration is the session's own `main`
  strand; the brief's origin is `PeerOrigin(parent session, parent strand)`. The
  ended fence `delegate/ended/{operation}` is read by `admit_run` only on the path
  that creates or finishes a child, not on adoption, and written by `run_ended_in`
  inside the holder before `reap_run_in`. `run_ended_in` counts the runs the
  operation owns that were `Unstopped`, so a repeat counts nothing. `delegate_join`
  cuts its window to `join_cap_ms`, waits as `^{strand}` (`wait_for`, which `wait`
  also uses) and adds each settled child's usage from `child_usage.of_strands`
  (one ledger scan, rows summed by branch entry). Grandchildren inside a delegate
  session are bounded by `max_depth` too, which the daemon sets as the `depth_cap`.
- `runtime/api` refuses a strand name starting with `^`
  (`InvalidStrandName`), in `seed_strand`, and reserves the `delegate/` fact
  prefix.

The laptop's side (slice S3):

- `remote_child` is the parent's durable record. `Stub` is `remote-child/{call
  site digest}` (`agent.call_site_digest` of the caller), written by `admit` before
  anything is sent and holding the orchestrator, the parent strand, the call site,
  the parent's depth and tools, the whole `remote_spawn.Request` and the child's
  derived name. Its `State` is `Requested` (the spawn is owed), `Spawned(Placed)`,
  `Settled(Placed, Outcome, ChildUsage)` or `Refused(reason)`. `admit` expects the
  cell absent and returns `Existing` for the stub already there. `spawned`,
  `refused` and `settled` are compare-and-set steps that leave a stub alone once it
  has left the state the step starts from: a late `Spawned` never undoes a
  `Settled`, but it does move a `Refused`, because an answer that names a child
  means the child exists. `spawned` writes the lineage cell
  (`orchestrator: Some(..)`, `detached: True`) before the stub moves. A refusal
  never removes a stub: the effect process that hears one and the drainer both
  record `Refused`, so a later answer from the other asker of the same call site
  still has a stub to move, and the child is never left with a lineage cell and no
  stub. `is_live(stub, now)` is true for `Requested`, and for `Spawned` until
  `placed.deadline_ms`, so a stub frees its slot by the clock with no network.
  The decoders are total. The only reserved prefix is `remote-child/`.
- A remote child is always detached. `agency.remote_request` sends `Detached`
  whatever `detach` the model gave, and the child outlives the run that asked for
  it, bounded by its deadline and the box's retention sweep. Nothing on the
  laptop sends `RunEnded` in phase 1: `reap_run` aborts the local children and
  stops there. The port's `RunEnded` message and the box-side fence are S2's and
  stay, for the phase that releases children.
- `remote_reach.Reach` is what the Agency asks through: `session`, the
  `orchestrators` it may name, `offered` (asked at each spawn: the owner holds the
  session alone) and the two functions `spawn` (which also takes the most the call
  may wait, in milliseconds) and `join`, each answering `Ok`,
  `Error(Refused(reason))` or `Error(Unreachable)` as peer mail's endpoints do. It
  is its own module because `orchestrator_port` sits above the Agency in the
  module graph (`notice -> owner_services -> remote/protocol -> remote/address ->
  orchestrator_port`); the Agency cannot import the port. `spawn_ms` (30 s) is the
  longest one spawn call waits. `remote/remote_spawner.over_distribution` is the
  production reach: it resolves the name through the configured `[orchestrators]`,
  connects to the pinned peer and calls `orchestrator_port.ask_spawn` and
  `ask_join` (the spawn's window as given, a join's window plus 2 s). A name that
  is not configured is a definitive refusal. `daemon/main.reach_of` builds one per
  session, with `offered` reading `manager.unshared_sessions`;
  `serve.Settings.remote_reach` carries it to `agency.Config.remote`.
- `agency` admits `agent_spawn` with `on` through the holder (`AdmitRemote` ->
  `admit_remote`: the depth cap, `check_capacity` counting live stubs beside live
  cells, then `write_stub`), and runs the network on the caller's process
  (`ask_until_answered`: `poll.until_on` on the Agency's clock, doubling 50 ms to
  2 s, for `remote_window_ms` = 30 s; each attempt is told to wait only what is
  left of that window). A refusal is recorded as `Refused` (`record_refusal`) and
  answers `RemoteRefused`, unless the drainer was answered with a child first, and
  then the stub says `Spawned` and the model gets the child; the window running out
  answers `RemoteSilent` and leaves the stub `Requested`. Every exit that leaves the stub for the drainer, and every
  `Spawned` write, calls `config.remote_queued`. `is_live` is false for a cell with
  an `orchestrator`, and the stub carries the count. `context: my_conversation`, an
  unknown `on`, an unshared session and a background program are refused before
  anything is written. `wait` reads the stubs: a handle is remote when a stub holds
  it (the `@orchestrator` suffix is parsed and dropped), and a wait with any
  remote handle is `wait_across`, which runs the local wait and one `Join` per
  orchestrator as `weft` tasks. An unreachable join gives `Pending(unanswered:
  Some(orchestrator))`, a refused one `RemoteRefused`, and a `Ready` entry moves the
  stub to `Settled`. `roster` lists local cells and then `remote_peers` from the
  stubs, with a `Spawned` stub whose deadline has passed shown as `PastDeadline`.
  `send` to a remote child is `send_remote` (slice S9, below).
- `remote_drain.pass` is the second `peer_outbox_drain` instance's pass, in two
  steps over one read of the stubs, and the orchestrators the spawn step found
  silent are skipped by the join step. `spawn_pass` resends each `Requested` stub,
  skips an orchestrator that did not answer earlier in the same step, keeps a
  refusal it learns as `Refused`, reports `Owed` after it records a child as
  `Spawned` (the join step does not see that child until the next pass), and has
  no time to live. `join_pass` settles children nobody waits on: it groups the
  `Spawned` stubs whose deadline has not passed by (orchestrator, parent strand),
  sends one `Join` with a window of 0 for each group, and records every `Ready`
  with `remote_child.settled`. It stores no report, since a later `agent_wait`
  reads it again from the box. A pass is `Owed` while any child is running, so the
  drainer ticks every 5 s, and `Clear` when none is, so it goes idle; a stub past
  its deadline is not asked about. A refused join is logged and not retried within
  the pass; its slots are released by the deadline. `peer_outbox_drain.Options` is
  `{pass, after}`; `options` builds the peer-mail instance and `over` any other;
  `Backlog` is public. `serve` supervises both beside each other in the
  restartable service tier, rung by name (`outbox_queued`, `remote_queued`).

Not in S3: the shipped test and the P model (S5), remote token metering (a child nobody waits on runs to its
`within_ms`, bounded by `max_within_s`), the stub's usage counting against a
goal's token budget or appearing in a status bar, releasing a child early (phase
2), and refusing `sessions.move` for a parent that holds a live stub.

The box's deadline and retention (slice S4):

- The deadline tick. `agency.Config.deadline_tick_ms` is `None` for every session
  but a delegate session, whose `serve.Settings.deadline_tick_ms` the daemon sets
  from `main.deadline_tick_of`: `Some(agency.delegate_deadline_tick_ms)` (15 s,
  provisional) when `manager.delegate_of` finds the session's catalogue row. The
  holder then runs `actor.periodic` with `DeadlineTick`, which reads the ledger
  and calls `reap_overdue`, writing the same durable `BudgetExpired` mark a wait
  writes. It is a periodic timeout on the holder actor and not a separate
  `weft/state_machine`, which the design note first named: the holder is already
  an actor, and a fixed delay is all the shape needs. The first pass is one
  interval after the session opens, and the session opens on the next `Spawn` or
  `Join` after a restart, so a child that went overdue while the daemon was down
  is stopped at that first pass and the time spent down counts.
- The retention sweep (slice S7 added the hourly run, idle close and spawner
  removal). `catalogue.delegates` lists the rows, and
  `manager.sweep_delegates(Sweep(standing:, activity:), now_ms, sessions)` does
  three steps and answers `Swept(deleted:, closed:)`. In one registry turn
  (`SweepDelegates`), a row with no slot is deleted, through the same
  `remove_registration` a delete uses, when `spawners.standing` says `Removed`
  (the table is gone, whatever the age), when its release has begun, or when its
  last contact is older than `retain_ms`; and an `Open` row with a running slot
  whose spawner is `Removed` or silent past `idle_close_ms` is returned as a
  `Candidate(session_id, last_contact_ms, instance)`. Outside any registry turn,
  the caller asks `activity` of each candidate; the daemon answers with
  `agency.DelegateEndpoint.occupancy`, and `agency.delegate_occupancy` runs its
  ledger reads in a deadline-bounded weft task and answers `Occupied` for any
  child with a run or any fault. In a second turn, `CloseIdle` takes the `Quiet`
  candidates as `(session_id, seen_contact)` and calls `stop_slot` (the ordinary
  stop) only if the row is still `Open`, the slot is still running, and
  `last_contact_ms` still equals `seen_contact`. A `Spawn` or `Join` claim moves
  `last_contact_ms` in a registry turn before it reaches the Agency, so a claim
  between the two turns changes the compared value and the session is kept. A
  spawn that lands while a closed session is draining is refused with
  `StoreFailure("the delegate session is stopping")`. A failed
  deletion is skipped for the next sweep. `daemon/main.sweep_delegate_sessions`
  runs it once at boot, before the orchestrator port starts, and
  `daemon/main.start_delegate_sweep` runs it every `delegate_sweep_every_ms`
  (one hour) from a weft periodic, logging `daemon.delegate_sweep` with the two
  counts. `[spawners.<name>] idle_close_s` defaults to 3600. No `SpawnerRemoved`
  stop exists: nothing runs in a closed session. The sweep does not remove a
  directory-member record (#934).

- Release (phase 2, slice S6; protocol-change/084 addendum of 2026-10-16). The
  parent session was deleted on the spawning orchestrator, and the box stops its
  children and deletes the session that held them. `orchestrator_port.Message`
  gains `Release(parent, reply)` (answer: how many children were stopped),
  `ask_release`, `SpawnHost.release`, `agency.DelegateEndpoint.release` and
  `remote_reach.Reach.release`; `remote_spawner.release_over` is the
  connect-and-ask for a caller that is not an Agency. On the box,
  `delegate_host.resolve_existing` finds the Agency of a pair that already has a
  session and creates none, and `delegate_host.releaser` composes the stop with
  the registry. It must not reuse `resolver`: a `Release` for a pair with no row
  answers `Ok(0)` and makes nothing. The holder's `DelegateRelease` writes
  `delegate/released` (a fence on the whole session, read by `admit_run` on the
  create path after adoption) and then stops every running child with
  `child_run.Released` / `tools/agent.Outcome.Released`, whoever owns it.
  `manager.release_delegate` marks the row `releasing`, stops the slot and
  deletes the session when the slot drains (`finish_drained_release`, which moves
  the row to `released` first); `delegate_session` answers `DelegateReleased`
  (`ParentRunEnded` to the sender) for a releasing pair, and `sweep_now` deletes
  any delegate session that is not open and holds no slot whatever its age. On
  the laptop, `manager.delete_registration` (owner delete and the directory's
  finish of one) reads the closed file's stubs (`remote_release.stubs_at`),
  writes one `catalogue_remote_releases` row for each orchestrator in
  `remote_child.holders` and rings the bell `manager.on_releases_owed` installed,
  before the registration is removed. `main.start_release_drain` starts the
  third `peer_outbox_drain` instance, whose pass is `remote_release.pass`: `Ok`
  or `Refused` settles a row, `Unreachable` leaves it, a silent orchestrator is
  asked once per pass, and a row has no time to live. `session_mover` abandons a
  move whose session has a stub that is `Requested` or live (`remote_child.live_on`)
  with a reason beginning `not_movable`. Tests: `delegate_host_test`,
  `daemon_manager_test`, `remote_release_test`, `remote_release_drain_test`,
  `session_mover_test`, `agency_test` (the holder and the port), the shipped
  `daemon_shipped_remote_subagents_test` (delete with a child running), and the
  P model's `EveryReleaseIsTold` and `ReleasedSessionHasNoRunningChild`.
- Metering (slice S8). `[spawners.<name>] token_budget_per_day`,
  `child_token_budget` and `max_per_day` are optional (`Spawner` fields of
  `Option(Int)`; `spawners.metered` says whether any is set). The day's spend is
  `catalogue_spawner_spend`, hourly buckets read as the last 24. A new spawn is claimed
  by the Agency's holder (`agency.spawn_delegated`, `claim_if_new`): only when
  the call site has no child yet and the fences have passed, it calls
  `Config.claim`, which `main.spawn_claimer` makes from `manager.claim_spawn`. The
  registry's `ClaimSpawn` turn (`claim_now`) reads the spawner's 24 buckets,
  refuses with `DelegateDayCap` (mapped by `delegate_host.refused` to
  `CapReached(TokensPerDay | SpawnsPerDay)`) and counts the spawn, touching only
  the catalogue. A resend is adopted first and so is neither counted nor refused;
  an unanswered claim is a `StoreFailure`. `manager.add_spend` is how tokens arrive, from the process the
  usage hook spawns. For a delegate session of a metered spawner `main.metering_of`
  fills `serve.Settings.metering`, and `serve.with_metering` wraps the usage slot
  with `agency.metering_hooks`: one `spawn_unlinked` on the driver, which reports
  the request's tokens and, with a `child_token_budget`, reads
  `child_usage.of_strands` and sends the holder `StopChild(strand,
  TokenBudgetSpent)`; the holder reaps through the usual path. The goal cell has
  `remote_tokens` (a total beside the ledger cursor; `advisor.summed` adds only
  its growth over `remote_child.settled_tokens`), and the gateway fills the full
  snapshot's optional `remote_usage` from `remote_child.usage_by_orchestrator`.
  Tests: `spawners_test`, `delegate_host_test` (the caps, the day rolling),
  `agency_test` (the hand-off stop), `advisor_test` (counted once),
  `goalstate_test`, `protocol_test`, `remote_child_test`.

- Messaging and `with_on` (slice S9). `remote/link_keeper` is a daemon-level
  `weft/state_machine` per `[orchestrators.<name>]` (`main.start_link_keepers`,
  `Config.keepers`): `Idle`/`Holding`, votes (`hold`/`drop`) in the data, a
  monitor on each voter, and a 2 s periodic that calls `Link.connect` only when
  `Link.connected` (`distribution.is_connected`) is false. `remote_drain.pass`
  votes through `Reach.keep` each pass (`vote`) and has a third step, `send_pass`,
  that resends `remote_send` rows (`remote-send/{id}`) and removes a row on any
  answer. `orchestrator_port.Message` gains `ChildSend` (served by
  `SpawnHost.send`, then `DelegateEndpoint.send`, then `agency.delegate_send`,
  which stores `delegate/receipt/{id}` in the delivering commit). A failed
  post-commit run-metadata read returns `Admitted`; a receipt read failure after
  a conflicting delivery remains uncertain through `remote_spawner.send_answer`.
  A healthy receipt still rejects different content for the same ID. The box to
  laptop `ChildMail` and `ChildProgress`, served by `ChildHost`
  (`main.child_host`, `refusing_children()`), each `detached` with an `Origin`
  the host judges. The Agency side is `agency.ChildInbox` (`child_inbox`,
  projected as `serve.Resident.inbox`): `AdmitChildMail` runs in the holder,
  finds the stub by `remote_child.find_named` (name and parent strand, any
  state, never the handle), asks `admits(orchestrator)`, and steers the parent
  with `api.steer_marking` writing `remote-mail/{id}`; no open run writes a
  `Declined` receipt instead. `Stub.glance` is kept by `remote_child.progressed`.
  `remote_mail` is the vocabulary (`Receipt`, `ChildRefusal`, `Landing`) and
  `remote_send` the row. On the box, `Config.spawner`
  (`main.spawner_link_of`) makes `queue_upward` write a
  `delegate_outbox` mail row and answer `Queued`; `serve.with_upward_drain`
  runs `delegate_drain.pass`, which sends only while
  `remote_spawner.laptop_over(..).connected()` and never dials. A run
  a send starts on a delegate child gets the child's absolute spawn deadline
  (`api.run_deadline_for`) and is refused after it; `Joined.Ready.owed` and
  `Stub.owed` keep the link voted while a settled child's mail is undelivered;
  `peer_outbox_drain.ring` runs a pass at once; `ChildRefusal.Busy` is retryable.
  Remote handles belong to a stub by strand.
  Tests: `remote/link_keeper_test`, `remote_mail_test`, `delegate_outbox_test`,
  `remote/orchestrator_port_test`, `agency_test` (mail on a `Requested` stub,
  declined into an idle parent, origin mismatch, glances, upward row, sends and
  the resend row, the vote, `delegate_send`), `daemon_spawn_host_test`,
  `support/fake_orchestrators` (`deliver_to_laptop`, `voting`), and the P model.

- Approvals (slices S10 and S11, protocol-change/089). `spawners.Spawner` gains
  `approval_ceiling: Option(approval_ceiling.Ceiling)`; `approval_ceiling.admits`
  names every `broker/policy.Grant` constructor. `delegate_outbox.SpawnerLink`
  carries the ceiling, and `delegate_outbox.answers(link, laptop)` is the second
  half of a delegate session's `escalate.Config.interactive` (a ceiling and a
  connected spawner node; nothing dials). `escalate.Config.parked` is called
  once as a refused call is about to park, and `serve.announce_to_spawner` writes
  `delegate/outbox/escalation/{id}/{seq}` (`delegate_outbox.announce`, `Question`)
  and rings the upward drainer. `delegate_drain.question_step` sends the record
  (`escalation_view.view`, with `admitted` set from the ceiling), marks the row
  `Acknowledged`, sends the decided state once and drops the row, or drops it when
  a newer raise or the closed answer window (`delegate_outbox.answer_window_ms`,
  five minutes past the call's five-second park) made it moot. The laptop clears
  filed requests only for a refused spawn (`remote_child.clear_requests`); a
  settled child's requests stay answerable: the box still commits a decision, and
  `remote_decision.answered` then calls `escalate.notify_spawner_decision`, which
  steers a running child and wakes an idle one (`notice.deliver_to_remote_child`,
  the S9 admission: detached, bounded by the child's spawn deadline, refused past
  it) into a run that re-issues the call and spends an approval; a denial wakes it
  too. A grandchild whose parent is a local strand is only steered, and a local
  operator's decision (`notify_decision`) never wakes a subagent. `ChildEscalation` is served by
  `ChildHost.escalation` (`main.child_host`) into `agency.ChildInbox.escalation`,
  which finds the stub by name in any state and files the record with
  `remote_escalation_store.keep` (newest seq wins, under
  `remote-escalation/{orchestrator}/{id}`, reserved by
  `api.remote_escalation_fact_prefix`). `Resolve` is served by `SpawnHost.resolve`
  into `DelegateEndpoint.resolve` (filled by `serve` with `gateway.decide`) and
  judged on the hub's turn by `remote_decision.admit`. The internal result keeps
  validation answers separate from a committed record that cannot be read back;
  gateway `DecisionFailure` distinguishes pre-send `HubUnavailable` from
  post-send `DecisionUnknown`. `serve` maps them to existing `NotYetOpen` and
  `StoreFailure` envelopes. Child resolve keeps the latter uncertain through its
  operation-specific conversion; no wire or grant type changes. A session approval commits
  with `permissions.Spawner` provenance, `permissions.withdraw_spawner_grants`
  runs from `serve.withdraw_outside_the_ceiling` at open, and
  `permissions.forgetting_for_spawner` backs `Forget`. On the laptop the gateway
  reads the prefix for snapshots, events and the cut, and routes `approve`/`deny`
  on an id with a slash (`from_elsewhere`) to `Reach.resolve` from a weft run
  (`start_resolve`, `PendingResolve`, `resolve_reported`). `Options.spawner` and
  `Options.remote` carry the link and the reach. `protocol.EscalationRecord`
  gains `placement` and `admitted`. `remote_escalation` is the vocabulary
  (`Decision`, `Scope`, `Answer`, `Decider`). Tests: `spawners_test` (the
  ceiling), `remote_decision_test`, `delegate_question_test`, `gateway_test`
  (routing, `decide`), `agency_test` (a request against a `Requested` stub,
  newest seq wins), `remote/orchestrator_port_test`, and the shipped
  `daemon_shipped_remote_subagents_test`.
- A delegate session that does not open in `delegate_host.open_budget_ms`, or
  goes back to saved while the host waits, answers
  `remote_spawn.NotYetOpen`, and `remote_spawner.answer` reads it as
  `Unreachable` (`spawn_answer` as `peer_mail.NotOpen`, see below), so the
  laptop resends and the stub stays `Requested`. After a
  box is killed, the dead writer's lease on the session file refuses every open
  until it expires (up to `lease_ttl_ms`, 60 s). A failed reopen can retain its
  slot as `Closing` while the original custody drains. Both a resolver already
  waiting and a new admission must preserve that retry: `returning_delegate`
  returns the existing `Stopping` descriptor and `resident` answers
  `NotYetOpen`. A retained `RecoveryBlocked` descriptor still gives a definitive
  store failure, and a released parent still wins before either descriptor.
  The held-cleanup regressions in `delegate_host_test` cover both Closing entry
  paths, reuse of the durable pair, blocked cleanup and release priority.
  A full pool (protocol-change/107, addendum of 2026-11-17): the spawn tool and
  the drain ask for the same seeded child at once, and the port serves both, so
  nothing on the box ends a child's row because its build failed for want of
  room. A reservation the row names with no slot is built again in the
  registry's turn by the next ask (`manager.unslotted`, through
  `create_session` under the row's request key) unless its kept failure is not a
  lack of room (`manager.no_room`, which `delegate_host.no_room` calls): then the
  failed start is the answer and nothing is built. Every status an ask reads
  is classified by `delegate_host.reading`, where only a start that failed for
  another reason and `RecoveryBlocked` are final. On the laptop a spawn answered
  `NotYetOpen` is `peer_mail.NotOpen` (`remote_spawner.spawn_answer`), and
  `remote_drain.attempt_spawn` does not mark the orchestrator silent for it, so
  the pass still sends the join that collects a finished child and frees its
  executor scope. Model: `protocol/models/placement-claims/Admission.tla`.
  `remote_release_test` and the shipped remote subagents test cover the sender
  and the box restart.
- Observation (phase 4, slice S12, protocol-change/090). `Stub.glance_seen_ms`
  (`glanceSeenMs`, absent reads 0) is the parent's clock when
  `remote_child.progressed` kept the glance; every stub write publishes
  `bus.RemoteChildrenChanged` (`remote_child.changed`). `remote_child.agents`
  projects the stubs into `session_view/remote_agent` rows, placing a refused
  stub's bounded reason in summary ahead of an older glance. The sender and
  receiver log fixed refusal classes with call-site coordinates through the
  supplied logger; free-form reasons and requests are not logged, and
  `NotYetOpen` is not a final-refusal diagnostic. The gateway pushes
  them as `protocol.RemoteChildrenSnapshot` on subscribe (`push_remote_children`)
  and on the bus event. `orchestrator_port.Message.ChildHistory` (`ask_history`),
  `SpawnHost.history`, `DelegateEndpoint.history` and `Reach.history` read a
  page of a child's branch; `main.spawn_host` takes a fourth resolver,
  `delegate_host.existing_endpoint` (resident sessions only, creates nothing),
  refuses `remote_spawn.TranscriptHidden` unless `spawners.Spawner.transcript`
  is `Visible` (`[spawners.<name>] transcript`), and `agency.delegate_history`
  checks descent from `^{parent.strand}` and reads `storage.scan_branch` from
  the child's leaf into `remote_transcript.page_of`. The session endpoint's
  `child_history` (`protocol.ChildHistoryGet`) is a read run as an observation
  (`HistoryObservation`, `gateway.with_child_history`, wired by
  `serve.with_child_history` to `remote_child.history_reader`). Tests:
  `remote/orchestrator_port_test` (relay, hidden, no session created),
  `agency_test` (paging through the port, a non-descendant refused),
  `daemon_spawn_host_test`, `domain_observation_test` (the observation and the
  pushes), `remote_child_test` (`agents`), `spawners_test`.
- Depth across machines (phase 4, slice S13; protocol-change/084 addendum of
  2026-10-17). `main.depth_cap_of` sets a delegate session's Agency `depth_cap`
  to its spawner's `max_depth` (`serve.Settings.depth_cap`), so the
  `int.min(max_depth, depth_cap)` clamp in `agency.depth_limit` never binds in a
  daemon. `spawners.default_tools(max_depth)` holds `agent_spawn` exactly when
  `max_depth` is above 1, and `agency.child_tools` keeps the spawn tool for a
  delegated child that asks for no narrowing (a local child's default drops it).
  `[spawners.<name>] spawn_on` (`Spawner.spawn_on`, a list of
  `[orchestrators.<name>]` keys, refused when nonempty under a depth of 1) is
  applied by `main.reach_of`, which builds a delegate session's reach with
  `remote_reach.restricted(spawn_on)`: only those names are offered or spawned on,
  and `offered` is the list being nonempty rather than the unshared-session test.
  A grandchild on a third orchestrator is an ordinary `spawn_elsewhere` with the
  delegate session as the parent session; `admit_remote` reads the released
  fence before it writes a stub, and `agency.within_parent` and
  `no_later_than_parent` keep any child's deadline inside its parent's.
  The release cascades at the deletion, not at the release: `manager.delete_delegate`
  (the drained release's `finish_release` and the sweep) reads the closed file's
  stubs in that registry turn (`descendant_holders`, `remote_release.stubs_at`
  in a deadline-bounded task) and writes their `catalogue_remote_releases` rows
  (parent session = the delegate session) before the registration goes, so the
  daemon's release drainer tells them. Writing them when the release begins
  would let the still-running session resend a `Requested` spawn past the third
  orchestrator's `Release`. A deadline over a spawner's cap is refused with both
  figures (`remote_spawn.over_cap`). Metering is per hop.
  Tests: `spawners_test`, `agency_test` (two fake orchestrators: allowed and
  refused placement, depth on both sides, the deadline clamp, the fence before a
  stub), `delegate_host_test` (a closed session's rows from its file, a resident
  session's row only with its deletion, and the drainer's release of the third
  orchestrator), `support/fake_orchestrators` (`Report.asked`), the shipped
  `daemon_shipped_remote_depth_test` (three ledger orchestrators; deleting the
  laptop session stops the grandchild), and the P model's `tcDepth`.

Tests: `spawners_test` (a valid table, defaults, every refusal, the catalogue
parser, `standing`), `orchestrators_test` (the `@` and `#` refusal),
`remote/orchestrator_port_test` (each message reaches the host with its origin,
refusals, a slow answer not delaying `Owns`, a crashing host),
`remote_spawn_test` (the pure half), `daemon_spawn_host_test` (the production
host's answers and what the Agency is told), `delegate_host_test` (the creation
for each placement, the cap, an invalid parent, a session that cannot open, the
boot sweep over a restarted registry, a resident session kept, and which session
gets a tick),
`daemon_manager_test` (the registry's half and `not_movable`) and `agency_test`
(a remote parent against a live Agency: adoption, the fence, run end, join with
usage, the cap on a join's window, the ceiling, the caps, and the whole path
through a real port, and the tick reaping an unwatched overdue child, with the
control that it does not without one). For the laptop's side, `agency_test` runs the parent against
`support/fake_orchestrators` (a table from call site to child, with `Up`, `Down`,
`LosesReplies`, `Refuses` and counted modes, and a record of the spawn and join
windows it was given): the stub written ahead, resends that leave one child, the
window clip, a refusal that keeps the stub `Refused` and a later answer that moves
it, the drainer adopting after a restart, a pass asking a silent orchestrator
once, a run end that sends nothing, an un-waited child settled by a pass, a stub
past its deadline freeing its slot while the box is down, the caps, mixed waits,
the roster and the refusals. `remote_child_test` is the codec and `is_live`,
`remote_reach_test` the empty reach, and `peer_outbox_drain_test` has an instance
over another pass.

## Explicit browser result reads

Protocol change 079 adds keyed result-page and result-download GETs. Each request
uses `server.page_grant` before and after its bounded read and resolves the entry
through the authorized resident's `result_reader`. `serve.Resident` holds only
that storage reader and its existing handles, never the runtime effect graph.
`ui_result` reads one fragment per viewer page or a complete bounded byte tree
under a shared five-second download deadline. No component callback or result
ledger is registered in `ui_sessions`.

## Offline LSP readiness and diagnostics scope

Automatic code-mode selection admits a workspace seed only after `seed.verify`
accepts it; an incomplete snapshot therefore falls through to the bundled
seed. An explicit seed flag remains authoritative and receives its own failure.
`lsp/manager.connect_jailed` resolves host Git before composing the downloader
and offline-server environments. `host_git.tool_path` changes subprocess lookup
without granting filesystem reads or network authority.

The manager owns one package server at a time. `diagnostics(None)` always returns
a partial `Unsettled` snapshot, while explicit file queries retain their own
server acquisition and settlement. A healthy control cannot certify unavailable
owners elsewhere in the workspace. Protocol 078 records that scope contract.

## Switching a session's profile (protocol 082)

`profile_get` and `profile_set` are session commands
([protocol 082](../../protocol-change/082-session-profile-switch.md)), answered
by a `profile` snapshot (`protocol.ProfileSnapshot`: `current`, `available`, and
`switched` only in the reply to a switch). The decoder reads an absent `profile`
as the default roles and refuses null, the empty string and a malformed name
(`optional_profile`). `ProfileSet` is owner-only (`gateway.owner_only` now
answers the refusal words) and is not a read.

The hub reaches the daemon through `profile_switch.Desk`, which
`serve.Settings.profile_desk` carries from the daemon's builder
(`daemon/main.profile_desk`) to `gateway.with_profile_desk`. A hub with no desk
answers `unsupported`. `gateway.set_profile` refuses while `State.live` is
non-empty, answers the listing for the profile the session already has, loads
the entering catalogue (`desk.load` → `daemon/profiles.load`), computes the
strands to move with `catalog.retargets` against `State.catalog`, saves the name
(`desk.save` → `manager.set_profile` → `catalogue.set_profile`), rewrites the
moved strands' models in one commit through `apply_changes` (the half of
`apply_config` after validation), replies, and calls `desk.restart`
(`daemon/restart.begin`: a `spawn_unlinked` stop and open that outlives the
session, because every weft start is linked to its caller). A strand follows a
role while its model is that role's head; a model chosen with `/model` heads no
role and stays. `default` is reserved: `catalog.default_profile`, refused as a
profile table name at load.

`Settings` gained `profile_desk`, so every `serve.Settings` literal in the tests
carries `profile_desk: None`.

## The session directory in Khepri (protocol-change/083)

A deployment may add a `[directory]` table, which makes the listed orchestrators
and executors the members of one Khepri cluster. Khepri then holds the single
authoritative record of which orchestrator owns each remote session (one created
with an executor or a pool), and every change of owner is one compare-and-set on
that record. Local sessions are recorded too, as lookup hints that never decide
anything. The catalogue rows stay as each daemon's local write-ahead memory.
A daemon without `[directory]` runs phases 3 and 5 exactly as the two sections
above describe. `docs/architecture/directory.md` is the design,
ADR-020 the choice of Khepri and its measurements, and
`protocol/models/session-move/KhepriMove.tla` the model.

- `internal/ffi_khepri` and `client_khepri_ffi.erl` are the only calls into
  Khepri 0.19.3 and Ra 3.2.0. The shim starts Loom's own Ra system
  (`loom_directory_ra`) and store (`loom_directory`) under
  `<state root>/directory`, normalizes every return to `{ok, _}`,
  `{error, {mismatch, Found}}`, `{error, no_quorum}`, `{error, not_running}`
  or `{error, {unexpected, Term}}` (an answer it does not recognise, printed),
  and catches exceptions at the boundary. The non-voter join is one primitive
  per Ra call (`join_start`, `join_remove`, `join_add`, `join_promoted`,
  `join_finish`), each answering `Done`, `Again` or `Failed(reason)`;
  `store.join` sequences them over `weft/poll` under one deadline.
- `directory/record` is `Record(owner, state)` with `OwnerState` `Serving |
  Local | Moving(op, to)`, stored as `{loom_owner, 1, Owner, State}` at
  `[loom, sessions, Id]`, and the marker `{loom_migrated, 1}` at
  `[loom, migrated, Node]`. Its decoder is total: node names go through
  `distribution.check_node_name` and the op through `catalogue.is_move_op`, and a
  payload that does not decode is an error, never an absent record. The payload
  types are opaque, so no `@external` leaves `internal/`.
- `directory/store` wraps the shim: `start_system`, `boot` (one member, creating
  the store when Ra knows no server: only bootstrap uses it), `restart` (the
  start of a member that has joined; it refuses when Ra has no record of the
  member's server, because `boot` would create a second one-member cluster),
  `join(node, within_ms, seat)` (`Seat` is `Voter | Learner`), `remove_member(name)`,
  `read` (local, `favor => low_latency`),
  `read_consistent` (`khepri:fence/2`, then a local read), `create`, `swap`,
  `delete_if`, `mark_migrated`, `membership`, `running_on(node)` and the `joined`
  marker file (`mark_joined` writes Ra's `names.dets` to disk first, since Ra
  flushes it on a 500 ms timer and the marker is what selects `restart`). Every
  call that can wait on a quorum runs in a weft run under a
  deadline (`write_ms` 3000, `activation_ms` 5000, `read_ms` 3000), because the
  consistent path ignores its own timeout without a majority. `WriteRefusal` is
  `NoQuorum(reason) | Mismatch(found)`.
- `directory/settings` reads `[directory] members` (refused beside a ledger,
  where `from_ledger` derives the members): three to seven distinct
  nodes, this node among them, every other one a pinned peer, and on a member
  every `[orchestrators.<name>]` node a member. An even count is accepted with a
  warning. `catalog` knows the key and `scripts/config_keys.sh` and
  `docs/configuration.md` document it.
- `distribution` takes `Cluster` (`NotMember | Member(members)`). A member
  starts with `hidden => false` and is refused unless the VM booted with
  `-kernel connect_all false` (`BootRefusal` `ConnectAllEnabled`); the launchers
  pass it with the TLS flags. `Peer.link` is `visible | hidden`, and
  `distribution.connect` uses `net_kernel:connect_node/1` only when both ends
  are members, so a link between members is visible whoever dials first.
- `directory/member` is the member's actor (`weft/actor`, a 2 s tick). It keeps a
  link to every configured member missing from `nodes()`, backing off by
  doubling to 30 s, and joins a member with no joined store through the first
  member whose store runs (`store.running_on`, then `store.join` under a 60 s
  deadline, then the marker). With a ledger its members are `Followed`, read
  from the ledger on every tick, and it also reconciles on the Ra leader (see
  "The membership ledger, the session directory" below). A store with the marker starts at `member.start`
  through `store.restart` and a refusal is a failed start whose message names
  the remedy (remove the marker and the member rejoins; for a one-member
  cluster, remove the directory and bootstrap again). `member.status`
  answers `directory.status`.
- `directory/ownership` is the record of write functions bound to this node:
  `create`, `begin_move`, `activate`, `abandon`, `release`, `record_local`,
  `release_local`, `mark_migrated`, `seed_moving`, the two reads and
  `migrated`. Only an orchestrator builds one (`main.ownership_of`: a daemon
  with a ledger is one when the ledger says its node is an orchestrator, because its
  rows change while it runs and the value is built once; a daemon without one decides
  from the executors, pools or orchestrators in its file), so an executor member never
  writes. `create` and `begin_move` answer a record already holding their
  value as committed. Tests bind two names over one shared book
  (`test/support/record_book`), because two registries in one VM share a node.
- `session_directory.khepri` is the lookup over the local copy, after the daemon's
  own catalogue: a tombstone there (`Moved(to)`) is `Elsewhere` its receiver
  without a read, as `peers` answers it, so a restarted member whose copy lags or
  is not joined still says where a session it handed away went. Otherwise
  absent is `Unknown`, this node `Here`, another node `Elsewhere` (the configured
  row, or a row carrying the node name), and an unreadable store `Unavailable(reason)`,
  which the server refuses `no_quorum` and peer mail treats as `Unreachable`.
  `as_member` adds the `ownership` and the `standing` (`Member(status)`) the
  server reads.
- `daemon/main` builds it all when `Config.directory` is set: `start_directory`
  starts the Ra system and the member actor (`Config.member`),
  `session_directory_of` chooses the Khepri lookup, and `start_movers` gives the
  movers `Recorded(ownership)` authority and a `session_movers.Upkeep`:
  `directory/migrate.seed` and `directory/deletion.finish_pending` on every
  tick, `migrate.cover_local` when local records are wanted, and
  `ownership.release_local` for a deleted local session.
- `daemon/manager` gains `reserve` (a registration reserved without opening it),
  `begin_delete`, `unmark_deleting`, `finish_delete`, `deleting_sessions`,
  `remote_registrations` and `local_sessions`. `prepare_slot` reads the deletion mark in the turn
  that reserves a slot and refuses `SessionDeleting` (code `busy`).
  `local_sessions` refuses an incomplete census with `Unavailable` while an
  unconfirmed local registration still has an active assembly slot. This
  keeps the movers' coverage request pending until confirmation. Reserved
  remote sessions and failed or inactive local reservations do not block it.
- `daemon/server`: a remote `sessions.create` on a member reserves, then
  `ownership.create`, then creates (`recorded`); `no_quorum` keeps the
  reservation. A remote `sessions.delete` goes through `directory/deletion.finish`:
  mark, conditional record delete, then the registration; `not_owner`, `moving`
  and `no_quorum` are its refusals. `directory.status` and `sessions.move` with
  `abandon: true` (`protocol.AbandonMove`) are member-only. `inbound_settled` is
  skipped on members. A local creation asks the movers for the local records
  (`Control.cover`) and does not wait; a local delete asks them to forget the
  record (`Control.forget`).
- `session_mover` takes `Authority` (`Rows | Recorded(ownership)`). Under
  `Recorded` it waits for this node's migration marker (`migrated`), writes the
  intent (`intended`: a record naming another owner carries on, an absent one is
  `Gone`, deleted elsewhere after the seed, and `gone` sets the copy aside as a
  retirement does, never reverting), retires only after a consistent read names another
  owner (`retire_recorded`), and abandons by the record first
  (`abandon_recorded`). An abandon carries its `Cause`: one that followed an
  answer and finds the record naming another owner retires; one that followed
  silence (`give_up`) returns `Deferred` and the next run asks the receiver
  again, because a receiver that crashed between its CAS and its import
  finishes only when asked (`taken_elsewhere`). `give_up` passes the same
  `migrated` check as a run. A stall a give-up could not cure (no quorum, not
  seeded, receiver already owns it) is `Deferred`, not `Stalled`.
  `session_movers` gives up a move after `give_up_after_ms` (30 min) of
  `Stalled` runs, and only once the receiver's marker exists;
  `Control.abandon` is the owner's hand-abandon.
- `session_importer.recorded` makes the activation compare-and-set before the
  import. A mismatch naming this node imports (a catalogue `Conflict` there is
  answered `Accepted`); any other owner or no record is `Refused(MoveEnded)` and
  drops only the incoming copy; `NoQuorum` is `Failed`.
- `directory/migrate.cover_local` writes `{self, local}` for every confirmed
  local session missing from this member's copy. The movers run it at boot and
  after `Control.cover`, and keep it wanted until a pass succeeds: a request
  count and the count the last successful pass covered, so a creation during a
  pass is covered by the next.
- `directory/migrate.seed` copies a version 13 catalogue's remote registrations
  into the store once: resident and imported become `serving` (or the activation
  for an imported session whose sender already wrote `moving`), moving becomes
  `moving` unless the receiver already owns it, moved writes nothing. A record
  naming another daemon is logged `directory.migration_conflict` and left. The
  marker is written last, once per node name, and nothing checks afterwards that
  every remote session has a record: a seeded member must not drop and re-add
  `[directory]` or change its node name, since sessions created in between have
  no record and a move of one would set it aside as deleted. To leave, move or
  delete its remote sessions first; to rename, decommission it and bootstrap or
  join it as a new member.
- `daemon/directory_cli` is `loomd directory bootstrap`: it refuses without
  `[directory]`, with a store on disk (the `joined` marker or a Ra server
  directory; the Ra system's own files do not count), while the daemon runs
  (it takes the endpoint reservation), and when a reachable member already
  runs a store. Each refusal names its remedy.

Invariants that break things when violated:

- A local transition that stops this daemon serving (`moving`, the deletion
  mark) is written in the registry turn before the record changes, and one that
  lets it serve (`imported`, the revert to `resident`) only after the record
  write that grants it committed. `KhepriMutantIntendBeforeStop` and
  `KhepriMutantImportBeforeCAS` are the model's checks.
- The receiver refuses a session its own row holds in any other state, `moving`
  included, before it writes the record (`activated` asks the catalogue first).
  Writing first can hand the record to a node that then cannot import, and the
  copy holding the newest version is dropped (`KhepriMutantImportOverMoving`).
- Every write expects a literal value; the activation and the abandon expect the
  same `moving` record, so exactly one commits. A blind write of either gives two
  owners.
- The source sets its file aside only on a consistent read naming another owner.
  A local read can be from before this daemon owned the session.
- A receiver never removes a session the record says it owns, and refuses only
  when the record names someone else: once it owns the record, an import that
  cannot finish is `Failed` and the copy stays (`owned_import`,
  `kept_if_owned`).
- No Khepri call runs inside a registry turn, and every one is bounded by a weft
  deadline. Opening a session makes no Khepri call.
- A local session's record is `Local`, never `Serving`, so no move or remote
  delete can use it as a compare-and-set base, and writing it never gates a
  creation. A stale one (a lost `forget`, or a delete from the web page, which
  does not ask) names the right owner, which answers `not_found`.
- A given-up move retires only on the receiver's answer
  (`KhepriMutantRetireOnSilence`).
- A missing record after the seed never grants serving: it means the owner
  deleted the session, and the source sets its copy aside
  (`KhepriMutantGoneReverts`).

Tests: `directory/record_test`, `directory/store_test`, `directory/ownership_test`,
`directory/settings_test`, `directory/migrate_test`, `directory/bootstrap_cli_test`
and `directory/daemon_record_test` (the store tests are serial: the store is a
VM-wide singleton); the `Recorded` cases of `session_mover_test`,
`session_importer_test` and `session_directory_test`; the
`members_visible`, `members_not_transitive`, `member_needs_connect_all_off` and
`directory_rejoin` scenarios of `distribution_test`; the directory cases of
`distribution_provision_test`; and the shipped member variants of
`daemon_shipped_remote_move_test`, `daemon_shipped_directory_test` and
`daemon_shipped_peer_mail_test`, with `daemon_shipped_directory_quorum_test`.

## Reading the deployment (protocol-change/085)

`deployment.status` is an owner-only control command that says which of the
nodes the daemon is configured with answer its own connection attempts, what each
says of itself, and what the deployment looks like from here, before any session
is placed on one. `docs/architecture/distributed.md` ("Reading the deployment") is
the account and `docs/client-protocol.md` §3.29 the wire. Slice 4 part b added the
reports; the 2026-10-16 addendum of 085 records the spellings it chose.

- `client/deployment` is the whole read. `targets` lists the daemon's
  `[orchestrators]` rows and then its `[executors]` rows (a `Target` with its
  `Kind` and, for an executor, its `declared` row), `only` narrows them to a
  configuration key, and `fan_out` runs one weft run (`deadline_ms` 4000) holding
  the asking daemon's own report (`Reach.own`, only for a whole-deployment or
  one-node read) and, for each target, `dial` (`connect_ms` 1000) then `ask`
  (`report_ms` 2600, over `node_facts.read_ms`), each task in a slot of its own
  (`weft.limit`) so black-holed targets cannot starve the rest. `orchestrator_port.ask_report`
  returns a typed `Silence`: `PortGone` (its monitor fired at once: nothing
  registered there, or the port ended) is `Down(Silent)`, and `AskTimedOut` is
  `Down(TimedOut)`. `Reach(self, footing, host, dial, ask, own)` is how it reaches:
  `over(membership, self)` (`footing: Distributed`) is `distribution.peer`,
  `distribution.connect`, then `orchestrator_port.ask_report` at the connected
  node's port, `alone(self)` (`footing: Standalone`, no `[distribution]`) connects
  to nobody, and `reporting(reach, own)` gives either
  the closure that reads the daemon itself, which `main.node_reads` builds once
  and hands to both the port and `listen_moving`. A task that returns `Error(why)`
  is a `Failed` outcome carrying `why`, a connected node whose report did not
  arrive is `Down(TimedOut)`, a task the deadline cut off is `Down(TimedOut)`, and
  a crash is `Down(Unavailable)`: a node nothing was heard from is never assumed
  up.
- The only names ever dialled are `Target.node` values from the daemon's own
  tables. The request's `node` is a key: `status` resolves it with `only` before
  `survey` runs, so a key the configuration lacks returns `Error(Nil)` and nothing
  was dialled. `protocol.node_field` holds it to the shape of a key first
  (`bad_request` otherwise). `daemon_deployment_test` and `deployment_test` assert
  the dial record is empty in both cases. A directory member the daemon does not
  configure as an orchestrator or an executor is named, never dialled.
- `Health` is `Reachable | Impaired(reasons) | Down(why)`. `Why` = `TimedOut |
  Unreachable | Unavailable` (wire `timeout`, `unreachable`, `unavailable`), and
  `Reason` is the eight fixed words (`unclean_scope`, `full`,
  `declaration_contradicted`, `build_differs`, `protocol_differs`,
  `directory_no_leader`, `directory_copy_unconfirmed`, `directory_quorum_lost`).
  `classify(asker, node)` is pure over the two reports and the executor row: it
  filters the seven words that hold of one node (`applies`), and `quorum(asker,
  nodes)` states the eighth of the asking daemon from its cluster view and the
  health of the nodes it asked (the daemon counts itself, and a voter it did not
  ask is counted as reached, so the reason is never stated on a guess). `judged`
  gives each answering node its reasons. `free_scopes` is the limit less the open,
  closing and closed-unknown scopes, never below zero, and `full` is zero free.
- `verdict` counts a node by `Reachable`, `Impaired` and `Down` over the
  configured nodes, not the asking daemon: `Whole` when none is impaired or down,
  `Lost` only when nothing answered, and `Degraded` otherwise, so an impaired node
  is reachable and not `ok`. `reasons` gives a `down` node's word and each reason
  of an impaired one.
- `Snapshot` is `Overview` (the asking daemon as a `Node`, `others`, `edges`,
  `placements`) or `Selected` (only the named nodes), so a reply with a `node`
  filter cannot carry edges or placements, and `to_json` renders the long lists
  (`Detail` is `Brief | Long`) only for `Selected`. `to_json` measures what it
  renders and keeps it at or under `max_reply_bytes` (60,000): it re-renders at
  `Level` `Trimmed`, `Skeleton` and `Bare`, dropping the moves, then the per-node
  facts, declarations and pools, then edges, placements and `serves`, and names
  what it dropped in `omitted` (a `Selected` reply cuts its lists and names them in
  `more`). The asking daemon's own impairment is folded into the verdict. Edges are `Serves(sessions)`
  (executors, from the asking daemon's own placements, and from each answering
  orchestrator's `executor_nodes` with no link), `Peers` (orchestrators) and
  `Member(voter, leader)` (the asking daemon to each directory member it lists;
  what another orchestrator serves is only its `serves` list),
  each with the asking daemon's own `Option(Link)`. Placements are `ready`,
  `degraded`, `full` or `down`; a pool lists `pools.candidates` in its listed order
  with `eligible` the executors neither down nor full, and the pool is never
  reordered by health. The `directory` block is `directory_json`
  (`directory_status_json`, moved here from `server`, plus `copy`) and `moves`
  names each destination as the asking daemon names it.
- A whole-deployment reply carries `distribution` (`footing_word`: `configured`
  or `none`) and, when the daemon could read it, `host`, both added by
  `server.with_footing`, so the Admin page titles a daemon with no distribution
  by its host name under "This machine" and never by its made-up node name
  (protocol-change/085, the addendum of 2026-10-19). `Reach.host` is read once by
  `main.deployment_reach` through `ffi_os.host_name` (`inet:gethostname/0`,
  decoded by `host_name_of`); `alone` and `over` leave it `None`.
- A whole-deployment reply also carries `spawning`, added by `server.with_spawning`
  (issue #1137, protocol-change/085, the addendum of 2026-11-04): for each peer
  orchestrator, whether this daemon can spawn on it (an `[orchestrators.<name>]`
  row), whether it can spawn here (a `[spawners.<name>]` table, with its `seed`),
  and, when only one direction exists, the table to add here for the other.
  `client/spawn_pairing.pairings` joins the rows and tables by node, rows first,
  at most `limit` (32), and `missing` and `to_json` are its other two functions.
  The tables come from `Reach.spawners`, set by `main.deployment_reach` from
  `Config.spawners`; `alone` and `over` leave it empty. Pairing semantics are
  unchanged and nothing is written.
- `server.Config.deployment` is the `Reach`; `main.deployment_reach` builds it
  from `Config.membership` and the node's own name and `listen_moving` gives it
  `reads.report`. `server.deployment_status` adds `MemberRole` to the asking
  daemon when `directory.standing` is `Member`, and the owner check comes before
  any connection, so a member cannot make the daemon dial. The orchestrators come
  from `Control.orchestrators` (the movers' list, which is the `[orchestrators]`
  table on a daemon with distribution).

- The home page's creation panel reads the same placements without the rest of
  the deployment (protocol-change/085, `docs/architecture/web-view.md`,
  "Executors and pools"). `deployment.placed` connects to and asks the executors
  alone (`WithoutSelf`, so a slow directory read never delays the cards), and
  `deployment.for_page` reduces the result to `web_view/placements` (a state, the
  free scope count, any contradiction, the operator's declaration, a pool's trial
  order and the members that can take a session, and the workspace names the
  new-session form offers: each executor's own, and for a pool those every reached
  executor registered; no node name or address). `server.HomeAttachment.machine`
  is `Reach.self`, which the form words as "this machine".
  `server.HomeAttachment` gains `pools` (the startup capture of the `[pools]`
  names, like `executors`) and `placements`, the blocking read, which
  `ui_socket.upgrade_home` hands the page as `read_task(deliver,
  attachment.placements)` only where the page holds the creation capability.
  `ui_socket.create_for` accepts `creations.Pooled`: the pool and no executor reach
  `manager.Creation` (`pool_of`), the scope is session-only, and the daemon's
  `pool_unknown` is `creations.UnknownPool`.

Tests: `deployment_test` (the pure read and the weft fan-out with a scripted
`dial`, `ask` and `own`, including a stuck connection or ask cut by the deadline,
a crash, one pure case for each of the eight reason words, the three-way verdict
with a degraded node, the edges, the reply's members and the long lists, `placed`
and `for_page`), `daemon_deployment_test` (the control socket: the owner's reply, a
member's `forbidden`, a key narrowing the read and returning the long lists, an
unconfigured key and a malformed one dialling nobody, a degraded node, and a report
that arrives late reading `down`), the `deployment.status` cases of
`daemon_protocol_test`, and `daemon_shipped_deployment_test` (two real daemons:
the executor's process ends and the next read says `down`; a session attaches, the
executor is restarted under it, the next read says `degraded` with `unclean_scope`
and the session id, and `loomd executor release` clears it). For the creation
panel: `ui_route_test` (a pooled creation and `pool_unknown`) and `ui_socket_test`
(a card needs no new event class).

## The membership ledger, pure part (protocol-change/086, slice 1a)

`client/membership_entry`, `client/membership_ledger` and
`client/membership_signing` are the format and the fold of the signed membership
ledger that will replace the fixed `[[distribution.peers]]` list.
`docs/design-notes/membership-ledger.md` is the argument and
`protocol-change/086-membership-ledger.md` the normative format. This slice has
no file, no process, no `loom.toml` key and no wire message: nothing reads these
modules yet except their tests and the provisioning code below, and static pins
are unchanged.

- `membership_entry` is the bytes. An `Entry` is `seq`, `prev` (an `EntryId`),
  `time` and a `Kind`: `Genesis(deployment, authority)`, `Upsert(Member)` (wire
  word `member`) or `Revoke(name, pin, reason)`. `encode_body` writes the JSON with
  the keys of the format in order; `read` is steps 1 through 3 of the acceptance
  procedure (`parse_line`, then the injected verifier over `signing_input`, then
  `decode_body`) and never parses a body whose signature failed. A reader does not
  re-serialize: a `SignedEntry` keeps the exact `body` bytes, and its `id` is the
  SHA-256 of them. `parse_line` also refuses a base64 half that is not the
  canonical encoding of its bytes, which 086 states: without it a flipped last
  character would still decode to the same bytes. `seal` is the
  signer's side and does not validate the fields; `membership_ledger.check` does.
- `Signer` and `Verifier` are function values, so the module has no `@external`
  and a test needs no key. `Verdict` is `Authentic | Forged`. `membership_signing`
  builds the real pair from the authority PEMs through two functions added to
  `client/internal/ffi_pki` (`sign`, `verify`), and `authority_pin` is the value a
  genesis names.
- `membership_ledger` is the fold. A `Ledger` is opaque and immutable: the active
  members by name, `ever` (every name enrolled), the head, and the identity applied
  at each sequence number. `begin` and `start` take the genesis, `accept` runs the
  whole procedure for one line, `apply` runs steps 4 through 7 for an entry already
  read, and `replay` is `begin` followed by `accept` over a file. A refusal returns
  `Error(Refusal)` and the caller keeps the ledger it had, which is how a fork
  leaves a node unchanged. A duplicate and a gap are `Outcome`s and not refusals.
  `Refusal` is `Unreadable(ReadError)`, `Fork(seq, ours, theirs)`, `Chain` or
  `Invalid(Rule)`, and `step` gives the control protocol's word for each.
- The fold's rules are `Rule`: no node or pin shared with another active member,
  links only to other active members, at most 64 active and 256 names ever, at
  most 10,000 entries (`max_entries`), a revoke only of an active member, and a
  genesis only first. A revoke also removes the revoked name from every remaining
  member's `links`, which 086's fold states: a name enrolled again later must not
  get its old edges back.
- `pin_table(ledger, name)` is the table for one node: each active member other
  than `name` that is linked to it (either lists the other, or both have a
  directory standing other than `none`). `lookup_pin` is what the verify callback
  will read and `lookup_node` its inverse. A name that is not active has an empty
  table and `enrollment` says whether it is `Revoked` or `NotEnrolled`. The caller
  does the effects of steps 8 through 10 (append, publish, disconnect), in that
  order.
- `check(ledger, entry)` is the signer's pre-flight: the entry must decode to
  itself, follow the head and satisfy the fold.
- Tests: `membership_entry_test` (golden body strings, every malformed shape),
  `membership_ledger_test` (each refusal, the bounds, the pin table),
  `membership_ledger_property_test` (a `statem` test: commands enroll, amend,
  renew and revoke members by index into the model's active or inactive names,
  offer entries the fold must refuse by a named rule, and probe it with
  duplicates, gaps, forks, flipped bits, swapped, removed and truncated lines and
  mutated bodies; after every command the ledger is held to the model, to a model
  that reads only the entries, to the pin table against a model, to symmetric
  links and to no pin of a revoked name, and a history ends with replay equal to
  stepwise apply, every prefix, a split anywhere, three routes to one state and
  the encoding round trip; totality over arbitrary bytes stays plain `qcheck`)
  over `support/membership_fixture` (an HMAC stand-in for the signature, so the
  laws need no key) and `support/membership_log` (a log builder, the name pool
  and the model of the fold), and `membership_signing_test` (the real ECDSA
  pair).

## The membership ledger, file and process (protocol-change/086, slice 1b)

`client/membership_store`, `client/ledger_service` and `client/ledger_boot` run
the pure ledger above on one node and replicate it between nodes. Nothing here
changes who may connect by itself: slice 1c below makes the ledger the trust list
through an observer.

- `membership_store` is the file: one signed line per entry, each followed by
  `\n`. `open(path, verifier)` reads it (at most 64 MiB), drops a final line with
  no `\n` (a write that did not finish, valid-looking or not) and cuts it from the
  file, then replays the rest through `membership_ledger.replay`. A line the fold
  refuses stops the open with `Corrupt(line, refusal)`, one-based; a missing or
  non-text file is `Unreadable`, an empty one `NoGenesis`. `append` rewrites the
  file beside the old one, fsyncs and renames it (`bootstrap.atomic_write_private`,
  mode 0600), so a crash leaves the old file or the new one. That is O(file) per
  entry, at most 10,000 entries, and it needs no new Erlang. `lines_after` serves
  a pull within 64 lines and 256 KiB.
- `ledger_service` is the `loom_ledger` process, a `weft/state_machine` with the
  phases `Quiet` and `Pulling(source, via)`. Its fixed registered name is
  `ledger_service.default_name()`. Wire messages (closed, no catch-all):
  `Head(seq, id, from: Subject(Message))` and `Pull(after, limit, reply:
  Subject(Entries))`, answered by `Entries(lines, head_seq)`. `Head` carries the
  sender's inbox because a message to a registered name does not say who sent
  it; 086 now says so. Local calls: `offer(service, line, within)` returns
  `Accepted(head) | AlreadyHeld | Behind(head) | Refused(refusal) |
  NotDurable(reason)`, `head`, `entries(after, limit)` (the local twin of `Pull`),
  `status` (ledger, last refusal, reported heads with `ms_since`), `announce`
  (send heads now) and `meet(reach)` (a peer just connected).
- Order, per line: `membership_entry.read`, `membership_ledger.apply`, then
  `membership_store.append`, and only then the observers and the in-memory
  ledger move. A file that cannot take a valid line leaves the node unchanged
  (`NotDurable`). `Observer`s are called inside the process, synchronously,
  with `Loaded(ledger)` before `start` returns, `Extended(previous, ledger, entry)`
  after each durable append and `Connected(node, ledger)` on a node-up; slice 1c
  publishes the pin table and disconnects from them.
- Anti-entropy: `Start` sends a head to every connected peer and arms the one
  periodic `Tick` (60 s, `tick_ms`); each tick and each node-up sends a head. A
  head ahead of ours is pulled from in batches of at most 64 under a 5 s state
  timeout; a head at our sequence number with another identity is pulled for that
  one entry so the fork becomes a recorded refusal; a head that would start a
  second pull is postponed until `Quiet`. Entries are applied whoever sent them.
  The next batch is asked for only if the head moved, which ends a peer that
  answers with old or invalid lines. After applying, a node sends its head to
  every peer but the source. A refusal is recorded as the last one (replaced by
  the next) and never sticks. Peers are `Distributed` (the VM's connected nodes
  and `net_kernel:monitor_nodes`, through `internal/ffi_nodes`, stock OTP
  bindings with no Erlang source) or `Supplied(reach)` for tests. Dialing is
  slice 1c.
- `ledger_boot` is the daemon's glue; slice 1c changed it, see below.
- Tests: `membership_store_test`; `ledger_service_test` (two to three services in
  one VM over real files with `support/ledger_rig`: outcomes, refusals,
  durability, tick, batches, relay, garbage, deadline, postponed heads, fork,
  observers); `ledger_boot_test` (real ECDSA, serial because it registers
  `loom_ledger`); `ledger_distribution_test`, a three-emulator chain over the
  production TLS flags (`client_distribution_fixture_ffi` scenario
  `ledger_relay`, node side in `support/ledger_nodes`) where a revoke reaches a
  node the origin never connects to.

## The membership ledger, provisioning (protocol-change/086, slice 1d-i)

`provision` signs a ledger for the plan and keeps the authority key, unless
`--static`. Static mode, `[[distribution.peers]]` and `/1` bundles are unchanged.

- `client/authority_key` is custody of the key. `keep` writes
  `<home>/.loom/authority/<deployment id>` (directory 0700) holding `key.enc`,
  `ca.pem` and the operator's `ledger.log` (files 0600), key last, and refuses
  before writing anything when `key.enc` exists: a key is never replaced.
  `key.enc` is one JSON line, format `loom-authority-key/1`, keys exactly
  `deployment`, `iterations`, `salt`, `nonce`, `ciphertext`, `tag` (unpadded
  URL-safe base64, canonical encodings only). The key is PBKDF2-HMAC-SHA256 at
  600,000 iterations (the floor a reader enforces; a ceiling of ten million
  bounds a hostile file) over a random 16-byte salt, the cipher AES-256-GCM with
  a random 12-byte nonce, and the associated data is the format and the
  deployment id. A fresh salt per file means one message per key, so a random
  nonce cannot repeat. An open that fails is `Rejected`: GCM cannot tell a wrong
  passphrase from a changed file, and the module does not claim to.
  `signer(directory, deployment, passphrase)` is the one-function seam; a
  keychain or token replaces it and nothing that holds a `Signer` changes.
- A passphrase is 12 to 1024 bytes, from `passphrase_from_terminal` (the VM's
  raw `noshell` mode, which echoes nothing; `NoTerminal` when stdin is not a
  terminal or `TERM` is unusable) or `passphrase_from_file`, which goes through
  `bootstrap.read_private_bounded` and so refuses a file others can read. Never
  an argument. Nothing in the tests calls the terminal reader, because a test
  run from a terminal would block on it; it was driven under a pty by hand.
- `client/membership_provision.build` writes the genesis and one `member` entry
  per plan node in plan order. `links` are the plan peers already enrolled
  (the fold accepts a link only to an active member), one end per edge, which the
  pin table treats as symmetric; plan directory members are `voter`, everyone
  else `none`. Each entry passes `membership_ledger.check` before it is signed,
  and the finished file is replayed with the authority certificate's verifier.
  `distribution_provision.peer_pins` is the static peer list, and
  `ledger_provision_test` holds every node's ledger pin table equal to it.
- Bundle `/2` replaces `peers` with `ledger` (the lines, in order). `Trust` is
  `StaticPeers | SignedLedger`, so a bundle with both cannot be built, and a
  document with `peers` under `/2` or `ledger` under `/1` is refused for the
  unknown key. `decode` replays the ledger with a verifier from the bundle's `ca`
  and requires the genesis to name that CA and the node's own entry to be active
  with the bundle's role, node name and the pin of its certificate. The peers
  that `executors` rows and `directory` are checked against are the node's pin
  table. `config_tables` writes `ledger = "<dir of ca>/ledger.log"` and no peer
  row (`ledger_path`, `ledger_file`).
- `install` takes a `/2` bundle (slice 1d-ii, below).
- `provision` writes a ledger by default and `--static` is the opt-in for the
  `/1` bundles. It checks the output directory and reads the passphrase before it
  mints, seals the key before it writes the bundles, and writes `OUT/ledger.log`
  beside them. `Provisioned` carries the ledger text as a `String` for
  `keep_authority`; `Deployment.ledger` stays an `Option` because `write` is
  shared with static mode. A plan with a session directory is provisioned in
  ledger mode too (phase 3: its members are voters). `--static` is refused beside `--drop-authority`,
  `--passphrase-file` and `--home`, which only a ledger reads.
- The terminal prompt works only under `loomd distribution`. `loom
  distribution …` runs `loomd` through a port whose stdin is a pipe, so the
  prompt would answer `NoTerminal`; the launcher (`tui.forward_distribution`)
  refuses `provision` with none of `--passphrase-file`, `--drop-authority` and
  `--static`, and `enroll`, `revoke` and `renew` without `--passphrase-file`,
  before it spawns, and the usage text says so.

- `Role` has a third variant, `Tool` (protocol-change/096): an inspection tool
  (pickglass, Observer, `erl -remsh`) enrolled as a ledger member. `role_from_word`
  (plans, bundles) refuses `tool`; `member_role_from_word` (the entry decoder)
  accepts it, so only a ledger can hold one. `ledger_operator.check_enrollment`
  requires a tool to list at least one daemon and stay out of the directory,
  `enroll` refuses a link that names a tool, `renew` refuses a tool (no bundle
  holds its key), and `strandings` is empty for it. `ledger_cli.attach_file`
  enrolls one and writes five files (`ca.pem`, `tool.pem`, `tool.key`,
  `.erlang.cookie`, `ssl_dist.conf`) with `client/distribution_attach`, which
  renders the plain `ssl_dist_optfile` (no Loom `verify_fun`: the tool's VM has
  none) and the recipe. The verify callback is unchanged.

- The kept directory has a fourth file, `cookie` (`Kept.cookie`,
  `authority_key.cookie`, 0600, unsealed): `enroll` and `renew` write bundles and
  a bundle carries the cookie. `provision_ledger`'s `Authority` carries it.

Tests: `authority_key_test` (round trip, wrong passphrase, each changed field,
the deployment binding, the shape and weak-parameter refusals, permissions,
overwrite refusal, the signer) and `ledger_provision_test` (the equivalence with
static pins for a plain and a directory plan, standing defaults, the `/2` bundle
refusals, the config tables, the install refusal, the 65-member plan, and the
commands).

## The membership ledger, TLS and dialing (protocol-change/086, slice 1c)

Ledger mode makes the ledger the only source of trust: `[distribution] ledger`
replaces `[[distribution.peers]]`, and a document with both is refused by
`distribution.from_document`.

- `distribution.Config` holds a private `Trust`, `Pinned(peers)` or
  `Ledgered(path)`. `configure_ledger` builds the second; `tls_options` renders
  the pin-less file (`ffi_distribution.live_options`) and `start` calls
  `ffi_distribution.start_live` (the same Erlang functions as the static ones,
  which accept the atom `live` in place of a peer list). `peer_nodes` is empty in
  ledger mode, which only `client/ledger_reference.peers` reads: it answers
  `Ledgered`, so the tables that name a peer check shape only (slice 1d-ii);
  `[directory]` is refused beside a ledger (the members are the ledger's, see the
  phase 3 section). `distribution` and `distribution_plan` must never import a `membership_*` or `ledger_*`
  module (`membership_entry` imports both), which is why the mode is a type in
  `distribution` and the ledger side starts it.
- `ledger_trust` is the observer that applies the ledger. It runs inside the
  ledger process, which therefore owns the protected table `loom_dist_pins`:
  `publish` (FFI `publish_pins`) creates it on the first call and replaces the
  `pins` row with one insert, after the durable append. Order per `Extended`:
  publish, `net_kernel:allow/1` (grows, never shrinks, `ffi_nodes.allow` is the
  one place a ledger name becomes an atom), then disconnect `stale` nodes, which
  are the connected nodes the new table does not list or whose pin the entry
  replaced. `Connected(node, ledger)` disconnects a node that is not in the table
  of the ledger the process holds at that moment. A self-revoke leaves the empty
  table (every handshake refused, every connection dropped) and keeps
  `net_kernel` up.
- Bounds: the table never holds more than `membership_ledger.max_active - 1`
  pins, and the allow list never grows past `max_names` (256) names, both
  enforced by the fold. `ledger_trust.max_peers` states the first, and `publish`
  never publishes more.
- `ledger_boot.start(config, cluster, logger)` returns `Booted(membership,
  ledger)`. With a ledger it runs `open_service` (verify the file, require this
  node to be an active member, start the process with the observers), then
  `distribution.start`, then `begin_trust` (allow list, `enable_dialing`). The
  ledger starts first so the table exists before the listener does. `start_with`
  takes the observers, for the test that holds the process. A `Member` cluster is
  refused. `daemon/main.Config.ledger` keeps the process handle.
- Dialing (`ledger_service.enable_dialing`, `redial`): a periodic pass attempts
  each wanted node that is not connected and has not reported the current head,
  with waits of 5 s doubling to 5 min kept per node; a node that stops being
  pending loses its backoff. `wanted` is `ledger_trust.executors_to_dial` (an
  orchestrator's linked executors) and the attempt is a spawned
  `distribution.peer` and `distribution.connect`, so the process never waits on
  a handshake. In live mode `peer` resolves a name only if the table lists it.
- Tests: `ledger_trust_test` (stale and dial decisions), `ledger_service_test`
  (fake-clock backoff, observer arguments), `ledger_boot_test`, and
  `ledger_live_test` over `client_ledger_live_fixture_ffi` and
  `support/ledger_live` (emulators, production PKI): links-only connections and
  dialing, enrollment without a restart, revoke dropping connections, and the
  node-up check alone ending a handshake that read the old row (a hook holds the
  ledger process before the publish; removing the check times the test out).

## The membership ledger, install and the operator commands (protocol-change/086, slice 1d-ii)

`install` takes a `/2` bundle, `provision` writes one by default, and
`enroll`, `revoke`, `renew`, `log` and `import` extend and read the ledger.

- `distribution_install` writes the ledger beside the credentials
  (`distribution_bundle.ledger_path`), merges a `[distribution]` table with a
  `ledger` key and no peer rows, and renders the live options file. The ledger
  file is planned as a chain (`plan_ledger`): a file the bundle extends is
  replaced, a file that extends the bundle is kept, two that diverge are refused
  unless `--force`. A `/2` bundle lists no directory (`decode` refuses one). The bundle's executor rows are not read against the ledger at install
  (it is not on disk yet); `decode` already required each to name a peer in the
  node's pin table. `Installed.snapshot` is the entry the bundle ends at.
- `client/ledger_reference` opens a node's ledger from its `[distribution]` table
  (`load`, with the checks `ledger_boot.open_service` used to make). It answers
  `peers(config)`: `Pinned(nodes)` in static mode and `Ledgered` in ledger mode,
  and `executors`, `orchestrators`, `spawners` and `directory/settings` test their
  `node` with `accepts`. So parsing a table never reads the ledger; a session
  parses them on every create and open, and a `revoke` cannot fail one. The check
  against the ledger is `audit(ledger, local, path, rows)`, which `daemon/main`
  calls once at start (`audit_references`, over the ledger process's own state,
  rows from `reference_rows`): a node no member entry ever named
  (`membership_ledger.ever_named`) is an `Error`; a node that was a member and is
  not an active linked member is an `Inert` row, logged as
  `daemon.ledger_row_inert`. A call through an inert row fails because
  `distribution.peer` resolves only names in the pin table.
- `client/ledger_control` is both halves of `ledger.append`, `ledger.entries` and
  `ledger.status`. The daemon half takes a `Handle` (the `loom_ledger` process,
  the node's name and its plan name from the ledger it started with, since a
  revoked node cannot find itself by node name) and answers JSON; a refused
  line is `Invalid(step)`, which `daemon/server` serves as `ledger_invalid`
  with the step as the message (`gap` for a line past the head). The operator half
  is total decoders (`decode_status`, `decode_entries`, `decode_applied`) and
  `pages`/`fit_page`, which bound a frame to 48,000 bytes of lines. `daemon/main`
  builds the handle after `start_distribution` and `server.Config.ledger` carries
  it; a daemon without one answers `not_found`. `host/access` carries the
  `ledger_invalid` message to the caller (`refusal_code`) and has
  `raw_remote_request`; `daemon/admin.ledger_request` takes a `Where`
  (`ThisHost` or `OverNetwork`) and validates with the daemon's decoder.
- `client/ledger_operator` is the pure part of the commands: `enroll`, `renew`
  and `revoke` build the entry from the fold (a renewal copies the member's
  current fields from the fold, not its last entry) and run
  `membership_ledger.check`, `describe` turns a refusal into a sentence,
  `concerns(before, after)` lists what a revoke newly breaks (`Orphaned` executor,
  `Cut` members), and `confirmations(status, seq)` says who holds an entry.
  `client/ledger_sync` keeps the operator's copy and a daemon in step: `catch_up`
  pulls what the daemon has that the copy lacks, verified through the fold, and
  refuses a fork, `hand_over` sends the daemon every line after its head, and
  `await` polls `ledger.status` (weft poll) for at most `--wait`, not waiting for
  the member just enrolled or renewed.
- `daemon/ledger_cli` runs the commands. A signing command unlocks the kept key,
  locks `<authority dir>/ledger.lock` (`bootstrap.try_launch_lock`), asks the
  daemon for its status (an unreachable daemon is a reason and the entry stays in
  the copy), catches up, decides, seals, applies, appends to the copy, writes the
  bundle (`enroll`, `renew`) after checking it decodes, hands over, and prints the
  confirmations. `run_with` takes the way to reach a daemon (`Connect`) so a test
  uses a ledger process in its VM; `run` uses the socket. `revoke` does not check
  that the member owns sessions on its own: it asks the daemon (phase 2, below),
  and it counts the directory's voters (phase 3). `enroll` takes
  `--directory voter|learner|none` (phase 3), and refuses an executor with no
  `--links` (`ledger_operator.check_enrollment`: it would be linked to no
  orchestrator, and links cannot be added to a member without a revoke). `renew`
  takes `--bundle-dir` like `enroll`, since the ledger does not record where a
  node was installed. A bundle that cannot be written leaves the entry in the
  copy, and the error says to run `renew NAME` (`or_bundle_not_written`).
- `ledger_service` sends the puller's head to the peer it pulled from, so the
  source's `status` reports it within seconds (without it, at the next tick).
- Tests: `ledger_install_test` (install, idempotence, fork refusal, boot from
  the install, the remedy for a node that applied its own revoke),
  `ledger_reference_test`, `ledger_control_test`, `daemon_ledger_test` (the
  socket, bounds, `not_found`), `ledger_operator_test` (pure),
  `ledger_cli_test` (each command with a ledger process as the daemon: offline,
  online, refusals, catch-up, fork, import, log), `ledger_operator_live_test`
  (provision, install, three emulators over TLS, enroll while they run, revoke,
  log; the operator's requests are relayed to the node's `ledger_control`), over
  `support/ledger_deployment`, `client_ledger_operator_fixture_ffi.erl` and the
  `control` command of `client_ledger_live_fixture_ffi.erl`.

## The membership ledger, configuration and status (protocol-change/086, phase 2)

An orchestrator in ledger mode gets its `[executors.<name>]` and
`[orchestrators.<name>]` rows from the ledger as well as from its file, `revoke`
checks what it would strand, and `deployment.status` shows the ledger. The design
note's "Phase 2: configuration and status, what was decided in the build" is the
argument.

- `client/roster` is `Roster(row)`, an opaque function that returns rows when it is
  read (`fixed`, `reading`, `rows`). `session_importer.Context`,
  `session_mover.Environment`, `session_movers.Control`, `server.Config.executors`,
  `session_directory.peers`, `khepri` and `settle_over` and
  `remote_spawner.over_distribution` hold a `Roster` where they held a list, and call
  `roster.rows` at the moment they decide. A holder never keeps the list it read
  across requests. `daemon/main` builds the two rosters from `Config.executors` and
  `Config.orchestrators` (the written rows) and `Config.ledger`
  (`executor_roster`, `orchestrator_roster`): a daemon with no ledger wraps the
  written lists in `roster.fixed`. A per-session assembly (`workspace.fixed` and
  `pooled`) reads the roster once for each open. `Config.executors` and
  `Config.orchestrators` stay lists of the written rows.
- `client/ledger_rows` derives the rows. `executors_of` and `orchestrators_of` take a
  ledger, the node's own node name and the written rows. Only an active orchestrator
  derives anything: the rows are the members of its pin table by role, named as the
  ledger names them, `executors.plain` and `orchestrators.plain` (no declaration, no
  address). An orchestrator with a directory standing derives only orchestrators that
  have one. A written row claims its name and its node, a derived row it claims is
  dropped, and the result is sorted by name (`combine`). `executor_roster` and
  `orchestrator_roster` read `ledger_service.status` each time and fall back to the
  written rows when the process does not answer in two seconds. Never call a roster
  from an observer: observers run inside the ledger process.
- `ledger_reference` gains `NameRow`, `InertName` and `audit_names` for the executor
  names that pools and spawners list. `pools.from_document` and the spawner's
  placement check a name's grammar only, in ledger mode (`ledger_reference.Ledgered`),
  and `daemon/main.audit_started` calls `audit_executor_names` after the node audit
  with the names of the written executor rows: a name nobody gave or an orchestrator's
  name is an `Error`, a revoked or unlinked executor is `daemon.ledger_name_inert`.
  `reference_names` lists the references with their keys.
- `Holds` is the orchestrator port's new constructor: `Holds(reply: Subject(Result(Held,
  Nil)))`, answered by a `Holder` that `start_with` takes as its last parameter and
  runs through `detached`. `Held(sessions, placed)` counts the active registrations
  whose custody is not `Moved`, and `Placed(executor_node, sessions)` the ones placed on
  each executor the asker lists (at most `max_placed`, 64). `ask_holds` flattens silence
  and a catalogue that could not be read into `Error(Nil)`. `unheld` is the holder of a
  port with no catalogue. `client/ledger_holdings` holds the daemon side: `targets`
  (the node itself if it is an active orchestrator, and the orchestrators in its pin
  table), `collect` (one weft run under `deadline_ms`, 4 s, inside the 5 s the control client
  waits for any reply; each ask is silence or a `Held`), `over_distribution` (its own port for the local node, `session_directory.reached`
  for a peer, then `ask_holds`), `silent`, and `from_catalogue` (`from_pages` takes the bound), which walks
  `manager.page` for at most `max_pages` pages and answers unknown, not partial, when
  the next page is not empty or when more than `max_placed` executors hold sessions,
  drops `Moved` custody (one
  `manager.custodies` call a page) and maps the executor names in the catalogue to nodes
  through the executor roster. `ledger_control.Handle` has an `asker` (`handle` gives
  `ledger_holdings.silent`, `asking` replaces it; `daemon/main.ledger_handle` gives it
  `over_distribution`), and `ledger_control.holdings` is `ledger.holdings`
  (`protocol.LedgerHoldings`, served by `server.ledger_command`).
  `ledger_control.decode_holdings` is the operator's total decoder
  (`AnswerView`, `HeldView`, `PlacedView`), bounded to 64 orchestrators and 64 placements
  and refusing a negative count.
- `ledger_operator.strandings(ledger, name, answers)` is the decision, with `Stranding`
  = `Owns(n)` | `Placed(n, by)` | `Silent(names)` | `Unasked(reason)`.
  An orchestrator is `Owns` when its own answer reports sessions and `Silent` when it
  has none. An executor is `Placed` by the orchestrators linked to it that put
  sessions on its node, and `Silent` for each of those that did not answer.
  `describe_stranding` and `describe_clear` are the sentences. `ledger_sync.Daemon` gained
  `holdings`. `daemon/ledger_cli.revoke` runs `checked_revoke` before it signs (unless
  `--force`): the link graph, the strandings and (phase 3) `ledger_operator.check_voters`
  together, one refusal listing all that fail. A
  daemon that cannot be asked is `Unasked`, so an offline `revoke` now needs `--force`.
  `sign` returns the decision's extra value beside the `Signed`, which is how the
  sentence about what was checked reaches the output.
- `server.deployment_status` adds `ledger` (the body of `ledger_control.status`) to a
  whole-deployment read on a daemon with a ledger handle; a read naming a node, a daemon
  with none and a ledger that does not answer add nothing. The terminal reads it in
  `tui/deployment_view`.
- Tests: `ledger_rows_test` (derivation, combination, a roster that follows a running
  ledger process, fail-closed), `ledger_reference_test` (the name audit and the
  ledger-mode pool and spawner parse), `ledger_holdings_test` (targets, the fan-out, a
  real registry for `from_catalogue`: counts, placements, two names for one node, moved
  and moving custody, a page boundary, an unreadable registry), `orchestrator_port_test`
  (`Holds`), `ledger_control_test` and `daemon_ledger_test` (the command and its
  decoder over the socket, `deployment.status` with and without a ledger),
  `ledger_operator_test` (`strandings`), `ledger_cli_test` (owns, silent, placed,
  unasked, both refusals together) and `ledger_operator_live_test` (three emulators:
  enroll and revoke while they run, and the rows follow). The live fixture nodes run no
  catalogue, so their `ledger.holdings` answers that every orchestrator holds nothing,
  unless a scenario sends `serve_holdings N EXECUTOR_NODE`, which starts a port over a
  real catalogue (`support/held_catalogue`) and makes that node ask over distribution
  (`ledger_live.Holdings`): `ledger_operator_live_test`'s holdings scenario is the
  whole path across two emulators. `daemon_ledger_test` runs the revoke of a silent
  orchestrator over the real control socket, and `test.rows` is a fixture-only command
  that lists the derived rows.

## The membership ledger, the session directory (protocol-change/086, phase 3)

With a ledger the session directory's members are the ledger's, and the Khepri
cluster follows them. `docs/architecture/directory.md` ("Following the membership
ledger") is the account and the design note's "Phase 3: what was decided in the
build" the rulings.

- `directory/seats` is the pure part (not `client/roster`, which is phase 2's rows read
  when used). `places(ledger)` reads the active members
  whose `directory` standing is `voter` or `learner` as `Place(node, seat)`, ordered
  by node, and `read(ledger)` gives `Seats`, which add `named`, whether any entry has named a node.
  `plan(seats, ra, local)` returns a `Verdict`: `NotLeader` (this member is not
  the Ra leader), `NotSeated` (it leads and the ledger gives it no seat),
  `Remove(node, Why)` (`Unseated` or `OtherSeat`), `Held(node, Why)` (a voter whose
  removal could not commit, because a majority of the voters that remain is not in
  `ra.up`, the members the leader's `members_info` reports with status `normal`), or
  `Settled(missing, foreign)`. `rejoin(seats, local, answer)` is the other decision:
  `Rejoin` only when the ledger seats the node and a leader's membership, asked
  through a peer, answers without it; `Stay` for a timeout, no leader and an
  unseated node. Learners are removed before voters. A Ra
  member the ledger has never named is `foreign` and stays; a seat nobody has taken
  is `missing` and the node joins by itself. The plan never adds: only the joining
  node can start the Ra server with the UId it is recorded under.
- `store.Seat` is `Voter | Learner`. `store.join(node, within_ms, seat)` is the four
  steps with the seat's membership: `promotable` and a wait for the promotion for a
  voter, `non_voter` and `join_caught_up` for a learner (the server has heard from
  the leader, lists itself in its configuration, and has applied what the cluster
  had applied). `ffi_khepri.Voting` gains `Promoting` so a voter that is catching up
  is not read as a learner. `store.remove_member(name)` is `ra:remove_member` through
  this node's own server; `client_khepri_ffi:remove_member/2` looks the name up as an
  existing atom and makes none. `store.membership_through(node)` is the same
  `ra:members_info` addressed to a peer's server, which forwards it to the leader;
  `store.Membership` carries `up`. `store.reset(directory)` removes the joined marker
  first and then deletes the local server, so a stop between them leaves a node that
  has not joined and not a marker over no server. `store.settling` is the text of the
  refusal for a change Ra will not take until the last commits.
- `member.Members` is `Listed(nodes)` (every node a voter, no reconciliation) or
  `Followed(read)` (the ledger's `Seats`, read each tick; an unreadable ledger seats
  no one, and seats that seat no one removes no one because `named` is false).
  A tick keeps links and tries the join for the seats' places, and with `Followed`
  and a joined store runs `reconcile_once` in a task. A seated node whose own
  `store.membership()` fails or does not list it asks the seated peers that are
  connected (`first_answer`), and resets (`Reset`, then `Joining` is `Rejoining` and
  the next tick joins in the ledger's seat) only on a leader's answer without it;
  otherwise the pass is `seats.plan` and a `Remove` is applied through
  `store.remove_member`. A refusal because a change is settling is logged once as
  `daemon.directory_remove_held` and not as a failure every tick. The decision is
  logged when it changes: `daemon.directory_member_removed`,
  `daemon.directory_remove_held`, `daemon.directory_remove_failed`,
  `daemon.directory_reconciled`, `daemon.directory_not_a_member`,
  `daemon.directory_reset_failed`. `directory.status` reports `joined: false` and
  `unavailable` while a member rejoins.
- `directory/settings`: a `[directory]` table beside a ledger is refused;
  `from_ledger(ledger, local)` is `Some(Settings(members))` when the ledger seats the
  node; `require_orchestrators` is the `[orchestrators]` rule, called with the
  ledger's members. `daemon/main.ledger_directory` derives the daemon's settings from
  the ledger process at start and logs `daemon.directory_voters` for a voter count
  outside three to seven or an even one. `main.members_of` gives the member actor
  `Followed` when `Config.ledger` is set.
- `ledger_boot` reads the node's standing from the ledger and starts distribution as
  `Member([])` when it is seated (visible, `connect_all` off) and `NotMember`
  otherwise; it refuses a `Member` cluster passed with a ledger.
  `ledger_trust.publish` publishes `directory_nodes` (the linked members whose
  standing is not `none`, empty on a node outside the directory) as the `directory`
  row of `loom_dist_pins` (`ffi_distribution.publish_directory`), and
  `client_distribution_ffi:link/2` reads it in live mode on every connect.
- `daemon/directory_cli`: `bootstrap` takes the members from the ledger when
  `[distribution]` names one (`start_ledgered`: `ledger_boot.start`, then requires a
  voter seat) and from `[directory]` otherwise (`listed_members`, read before
  anything is reserved).
- Operator: `Enrollment.directory` carries `--directory`; `ledger_operator.check_voters`
  refuses an `enroll` that makes the eighth voter and a `revoke` that leaves fewer than
  three (`revoke --force` skips it). Provisioning writes a ledger bundle's `directory`
  as `[]` and `decode` refuses a ledger bundle that lists one; `install` no longer
  refuses a directory plan.
- Invariants: the leader never adds, never removes itself, and removes a voter only
  while a majority of the remaining voters is replicating its log (Ra status
  `normal`); a Ra member the ledger has not named is never removed; a learner that has
  just joined learns the leader from the leader's next append (the fixture writes
  before it reads the learner's view); a removed member resets only on a leader's
  explicit answer, only when the ledger seats it, and never creates a store (the
  marker goes before the server, and a join is the way back).
- Tests: `directory/seats_test` (the plan as values), `ledger_spike_non_voter_test`
  (the production learner join and `remove_member` over two scenarios in
  `client_ledger_spike_ra_fixture_ffi`), `ledger_operator_directory_test` and the
  directory cases of `ledger_cli_test` (the voter bounds), `settings_test`,
  `ledger_trust_test` and `bootstrap_cli_test`, `daemon_ledger_directory_test`
  (`main.ledger_directory`), `ledger_provision_test` (a directory plan with a
  ledger), and `ledger_directory_test`, which provisions, installs and boots three
  voters over TLS with the production member actor, enrolls a learner while they run,
  sees a revoke refused, ends the leader and watches the new leader remove the revoked
  learner (the store runs in emulators of its own, so the test VM needs no serial
  entry; it takes about 35 s), plus a scenario that revokes a learner, enrolls the
  same name again on the same disk and sees the members list it again with nobody
  touching the marker (about 12 s). `daemon_ledger_ownership_test` covers
  `main.ownership_of`.


## Returning from web history

`daemon/ui_socket.observer_path` admits a read-only click at
`web_view/component.latest_path`, beside the existing older-history control.
The handler retires the page's frozen ancestry endpoint and restores the
latest authoritative capture; it sends no session mutation. Admission remains
exact in path and event name, covered by `client/ui_socket_test`. The page's
actual handler table is pinned on both roles by web_view's `page_events_test`.
Protocol-change/051's history browsing addendum records this event admission.

## Model and profile completion

The operator page captures configured model keys and profile names once at
socket admission (`ui_socket.admit`, `component.Start.completion_models` and
`completion_profiles`); observer pages receive empty lists. These are suggestions,
not authority: the existing model and profile commands validate at execution.
The composer keeps the full JSON table as escaped text in its `commands` slot.
`CommandsChanged` and connection setup read that child through existing DOM
bindings; `Configured` replaces the table and resets its selection without
changing the draft. Prefix matching, keyboard selection and click selection
use `composer_rule` as before. Reopen the page to refresh configuration names.

## Held-input withdrawal (protocol 088)

`protocol.RemoveQueuedInput` is a mutation permitted only for a live mutable
author of the exact held input. `gateway.remove_queued_input` compares its
revision, removes that identity and calls `put_held`, preserving the remaining
queue and its drain intent while broadcasting `InputQueueChanged`. A prior
drain or edit conflicts. Owner authority does not override authorship, and
withdrawal cannot abort runtime work. The acknowledgement is the memory-only
`MutationOutcome` status `removed`; it commits no entry and returns no draft.
## Notes socket admission

The observer's session socket admits clicks beneath the appended read-only
Notes pane (`component.notes_path`) and `input` only at the exact notes search
field (`component.notes_search_path`). Owner and member operator sockets admit
that same exact input event. No other input event gains admission, and the
existing owner-only Session controls keep their paths. `ui_socket_test` checks
the search path, its siblings and descendants, the pane prefix separator and
all three page roles.

## Side queries (protocol 087)

`client/btw` is a session-lived `weft/state_machine` with four latest effective
request snapshots, eight private attachment conversations, and two managed
requests at once. `serve.side_and_summary_tap` composes its observer with the
existing block-summary observer. `wiring.request_builder` captures only provider
configuration and rendered definitions, never tool executors. The request
contains request-local context transforms, not the terminal's retained history.
A settled response pins its actual fallback identity before its text can extend
the latest base. Unknown identities retire that candidate.

`gateway.with_btw` supplies the service address. Operator-only `protocol.Btw`
actions immediately return a private `BtwSnapshot`; polling does not wait for
inference. Gateway start sends `Reset` before serving a new connection-number
namespace, and detach sends `Forget`. A service restart loses only ephemeral
state. Read boards never broadcast to other attachments.

Each answer has a managed collector and provider owner. The collector prepares
the provider itself because event subjects belong to their creating process.
It begins only after ledger adoption, retains at most 32 KiB of answer text,
counts at most 8192 events, and emits at most 32 text previews. The 60-second
state timeout and 90-second weft backstop do not renew on deltas. Cancellation
keeps a slot until the relay's last word and a proven drain outcome. Lost or
unconfirmed drain, including a lost run without an outcome, consumes a slot for
the service lifetime. Clear, forget and reset retire history without reclaiming
that uncertain capacity. Settled flights drop their relay so usage records once.
Final usage commits once through
`auxiliary.record_request` with phase `btw`; lost terminals retain unknown usage
evidence. No transcript entry, operation, executor, Agency, advisor feed, or
main context hook runs for a side question.

The first ask freezes a base; up to eight exchanges and 128 KiB of side text
append after it. Refresh replaces it; clear and detach release it. Base snapshots
are bounded to 8 MiB serialized apiece. The provider's original output-token
setting remains intact so its inherited thinking budget stays valid. The
collector's byte ceiling remains effective for subscription inference.

`client/btw_test` drives real provider encoding through scripted HTTP: frozen
follow-ups across newer captures, explicit refresh, private history, independent
usage, tool-call rejection, bounds, reset, cancellation and disconnect. The
gateway regression refuses all five actions to an authenticated observer.
Anthropic live cache measurements remain pending operator credits.

## The node report (protocol-change/085, slice 4 part a)

A daemon says what it knows about itself when a peer asks. `deployment.status`
asks it of every reachable node and builds the asking daemon's own through the same
closure (`Reads.report`), and classifies the answers ("Reading the deployment"
above).

- `client/node_report` is the vocabulary and has no process: `NodeReport(node,
  build_version, build_commit, epoch, started_ms, now_ms, peers, orchestrator,
  executor, directory)`, with `ExecutorFacts`, `ScopeCounts`, `UncleanScope`
  (`Closing | UnknownCleanup(count)`), `OrchestratorFacts`, `Imports`
  (`Receiving | NotReceiving`), `Placement`, `MoveFacts`, `MovePhase`
  (`Running | Waiting`), `DirectoryFacts` and `Copy` (`Current | Unconfirmed`). It
  is its own module because `session_movers` imports `orchestrator_port`, so the
  port cannot import the movers' types. `to_json` leaves out the facts a node does
  not have, and `decode` is a total decoder with bounds (`max_peers` 64,
  `max_workspaces` 64, `max_placements` 64, `max_moves` 64, `max_unclean` 64,
  `max_reason_bytes` 200, `max_text_bytes` 512); a missing field, a negative count, an
  unknown word or an oversized list is an `Error` naming the field. `cut_reason`
  cuts at a grapheme boundary. `bare` builds a report that says only who the node is.
- `orchestrator_port.Message` gains `Report(reply: Subject(NodeReport))`.
  `start_with` takes `Reads(report: fn() -> NodeReport)` as its last parameter and
  `answer` serves it through `detached`; `unreported()` is the reads of a port with
  nothing to report (`start`, `start_serving` and `start_importing` pass it). The
  asking end is `ask_report(at, within_ms)`, where `Error(Nil)` is silence and never
  a node with nothing to say. An older port has no clause for the new constructor and
  stops, as for `Holds`.
- `daemon/node_facts` assembles the answer. `report(Sources(..))` runs the three
  fact sources (orchestrator, executor, directory) in one weft run under
  `read_ms` (2.5 s); a source that crashes or runs late leaves its own facts out.
  `executor_facts(snapshot, limits, platform, workspaces)` renames the host's ledger
  counts into the report's words and cuts the workspace names to the bound.
  `daemon/main.node_reads` supplies the sources: `orchestrator_facts` (present only
  where `ownership_of` says the daemon is an orchestrator; `manager.summary` for
  capacity, occupied and resident, `ledger_holdings.placements`, `Control.moves`),
  `node_facts.directory_facts` (`member.status_within` with a 500 ms wait for Ra and
  `store.confirm_current` of this node's own migration marker with an 800 ms fence,
  `Current` on `Ok` and `Unconfirmed` otherwise, so a member with no leader still
  reports inside `read_ms`) and the executor host's `facts`. The weft deadline is the
  real bound on a report; the waits inside each source are secondary. `peers` are the nodes of the orchestrators and executors the daemon
  lists, once each, which in ledger mode are the nodes the ledger links it to.
- `remote/host` gains a private `Summarize(reply)` event and `start_reporting`,
  which returns `Reporting(address, summarize)`. `summarize(within_ms)` sends on the
  actor's own subject, which only that closure holds, so `HostMessage` and the wire
  are unchanged. The answer is `Snapshot(ledger: exec_ledger.Summary, census:
  Option(census))`: the census is the one the latest attach carried, and `None` until
  a session attaches in this VM. `start` keeps its contract and returns the address.
  `remote_census.observed` is the reduction of a census to the three facts a
  declaration makes claims about, shared by the attach check and the report.
- `daemon/main.start_executor` returns `Option(ExecutorHost)`: the monitor `wait`
  watches and `facts`, the executor facts read within `executor_summary_ms` (2 s), or
  `None` when the host did not answer. `run` starts the movers before the port,
  because the report reads both the movers and the host.
- `session_movers.Control` gains `moves: fn() -> List(MoveFacts)`, a `process.call`
  to a new `Moves(reply)` message answered in the actor's turn from its entries. An
  `Entry` keeps `reason` from `Stalled(reason)` and `Deferred(reason)`, cut to 200
  bytes, through the retry; `stalled_ms` is `now - stalled_since` on the monotonic
  clock, a duration and never a timestamp. A destination this daemon no longer lists is
  named by its configured name.
- `ledger_holdings.placements(registry, executors)` is the catalogue walk of
  `from_catalogue` answering how many sessions on each executor node are resident and
  how many are saved. More executors than `orchestrator_port.max_placed` (64) is `Error(Nil)`, and the
  daemon then leaves the orchestrator facts out instead of listing a partial count.
- `directory/store.confirm_current(node, within_ms)` is a fence (at most `within_ms`)
  and a read of the node's own migration marker, cut off at one and a half times
  `within_ms`; `Unavailable` says why it could not confirm. `member.status_within` and
  `store.membership_within` are `status` and `membership` with the wait given. The
  report's `unavailable` text comes from `store.describe_for_report`, which leaves out
  the term of an unrecognised answer (the daemon's log keeps it through `describe`),
  and the movers' `show` of a registry error is fixed words, so a stall reason names
  no path or process identifier.
- A fact missing from a report means either that the node has none of that kind or
  that its source did not answer in time, and the report does not say which. The asking
  daemon compares what it expected of the node with what the report holds.
- Tests: `node_report_test` (round trip, every bound and word refused, the reason
  cut), `daemon_node_facts_test` (the three sources at once, a crash, a late source,
  the executor mapping), `remote/host_test` (an empty ledger, an attach and a result,
  an unclean close, a host that is gone), `remote/orchestrator_port_test` (`Report`,
  an executor-only node, a port with nothing to report, a report that fails),
  `session_mover_test` (a stalled reason kept and listed, a finished move gone),
  `ledger_holdings_test` (`placements`), `directory/store_test` (`confirm_current`),
  `daemon_executor_test` (the host's facts from a started daemon).

## Other orchestrators' sessions (protocol-change/085, `sessions.elsewhere`)

`sessions.elsewhere` is an owner-only control command that asks each other
orchestrator the daemon is configured with for a page of its sessions.
`docs/client-protocol.md` §3.31 is the wire and the 2026-10-16 addendum of 085
(slice 5) records the spellings.

- `client/listed_sessions` is the pure vocabulary: `Row` (the members of a
  `sessions.list` record, plus the optional `executor_node`), `ListedStatus`,
  `Page(rows, more)` with `More` (`Last | Further`), `clamp_limit` (1 to
  `max_limit`, 100), `row_json`, and `Listing`, the closure type a daemon asks a
  peer for a page with (`unlisted` is the one that is silent).
- `remote/orchestrator_port` gains `Sessions(after, limit, reply)`, answered
  through `detached` from `Reads.sessions`, and `ask_sessions`. The reply is
  `Result(Page, Nil)`: a catalogue that cannot be read is `Error(Nil)`, which the
  asker reads as silence and never as an empty page. `unreported()` answers an
  empty page, since it has no catalogue. The module is past a thousand lines and
  has a Flow spine.
- `client/catalogue_page` is the daemon's side. `from_catalogue(registry,
  executors)` walks `manager.page`, drops sessions whose custody is `moving` or
  `moved`, and stops at one row more than asked, which decides `more`. The next
  page begins after the last row returned. `ledger_holdings.max_pages` bounds the
  walk, and a walk that holds no row at the bound is `Error(Nil)`.
- `client/elsewhere` is the asking side. `heard` resolves the request's key with
  `choose` against the configured orchestrators (so an unknown key dials nobody),
  and `ask_all` runs one weft run (`deadline_ms` 3000): `Reach.dial`
  (`deployment.connect_ms`), then `Reach.sessions` (`ask_ms` 1000), 20 rows per
  group. A task the deadline cut off, one that crashed and one that never started
  are `Silent`. `fit` removes the last row of the fullest group until the body is
  within `max_body_bytes` (59,700) and marks the group `more`. `to_json` renders
  the reply, and `for_page` the groups for the owner's home (`web_view/elsewhere`:
  key, address, fixed state, no node).
- `deployment.Reach` gains `sessions: Listing`, beside `dial` and `ask`; `over`
  asks the port of the pinned peer, `alone` is silent. Every test that builds a
  `Reach` names `listed_sessions.unlisted` or its own script.
- `daemon/protocol.SessionsElsewhere(orchestrator, after)`: both optional, `after`
  needs `orchestrator` (`elsewhere_request`), `after` is a canonical identity or
  the empty text. `server.dispatch_class` serves it after `owner(principal)`, a
  `ControlRead`, and answers `not_found` for an unknown key.
- The owner's home: `server.HomeAttachment.elsewhere` is the read over the daemon's
  own configuration, `ui_socket.home_elsewhere_capability` gives
  `home.Start.elsewhere` to the owner's operating page, and
  `ui_socket.elsewhere_for` repeats the owner check inside the weft task
  (`read_task`) before the daemon dials. "Where" and "Show more" are clicks beneath
  `home.table_path`, so `home_accepts` admits them and no admission was added.
  The placement revamp (S1) adds to the web sockets only an `input` event for the
  owner's home beneath `home.table_path` (the composer's code-picker search;
  `home_event` admits it for `Submitting` and `Administering`, never `Browsing`) and
  a click beneath `admin.sidebar_path` for the admin socket (the sidebar's pills).
  `Attachment` and `AdminAttachment` carry `machine` (`server.page_machine`), and
  `AdminAttachment` carries `activity`, the home's own read, for the admin sidebar's
  dots.
- Tests: `remote/orchestrator_port_test` (paging over a real registry, `moving` and
  `moved` absent, a whole catalogue page of moved sessions skipped, the clamp, an
  unreadable catalogue), `daemon_elsewhere_test` (the owner's read, the key and
  cursor, `not_found` and `bad_request` dial nobody, a member `forbidden`, the byte
  bound), `daemon_protocol_test`, `ui_socket_test` and `ui_route_test` (the
  capability, admission, near misses, `elsewhere_for`), and the shipped
  `daemon_shipped_directory_test` (two orchestrators, one stopped: `silent` with no
  rows).

## The Admin page's deployment read (protocol-change/085, addendum 2026-10-16)

- `server.AdminAttachment` gains `deployment: fn(Option(String)) -> machines.Reading`
  and `elsewhere: fn() -> page_elsewhere.Read`. `admin_deployment` makes the control
  command's own `deployment_status` read (so the ledger's members ride with the whole
  deployment) and decodes it with `web_view/machines`; a key that names nothing, a
  document the decoder refuses and a failed read are `Unread`. `heard_elsewhere` is the
  read the home shares.
- `ui_socket.admin_deployment_task` and `admin_elsewhere_task` run the reads in weft
  tasks of their own (`read_task`), apart from `admin_read_task`, so a fan-out of up to
  four seconds never delays the people read. `admin_deployment_for` and
  `admin_elsewhere_for` repeat the owner check (`authorized_owner`) before the daemon
  dials. `admin_accepts` is unchanged: the rows and tabs are clicks beneath
  `admin.body_path`.
- `ledger.status` members gain `links` and `pin` (hex SHA-256 of the leaf);
  `ledger_control.MemberView` carries `links` and `pin: Option(String)`, and an older
  daemon's missing members read as none.
- `elsewhere.for_page` carries each row's `executor_node` to the page.
- Tests: `ui_route_test` (the owner check for both reads, two reads in flight),
  `ui_socket_test` (the admission of a row, a tab and Close and of nothing beyond),
  `ledger_control_test`, and the shipped `daemon_shipped_directory_test` (the machines
  list over three real daemons).


## Moving from a page and from the terminal (protocol-change/085)

- `server.move_session(config, registry, digest, epoch, id, to)` and
  `server.abandon_move(config, registry, id)` are the bodies of the `sessions.move`
  arms; the caller has already checked the owner and the epoch. They return
  `MoveBegun(op, to)` or a `MoveRefusal` (`UnknownDestination | Declined(AdminError) |
  Unanswered | NotAMember | NotMoving | Unreadable(Error)`), which `move_refusal_code`
  words as the control codes always were.
- `server.Moves` is what the home is handed (`HomeAttachment.moves`): `candidates(id)`
  reads the deployment and applies `deployment.candidates` to the session's executor
  node, and `begin(epoch, id, to)` is `move_session`. `server.no_moves()` refuses
  everything, for the session page's sidebar. `AdminAttachment.abandon` is
  `abandon_move`.
- `deployment.candidates(others, asker, executor_node)` is pure and uses
  `session_view/move_candidates`. `ui_socket.manage_for` gained a `moves` argument and
  runs `Destinations` and `Move(to)` under its `fresh_home` and `owner_operating`
  checks; `admin_for` gained an `abandon` argument for `grants.AbandonMove`, refused with
  `NotMember` off a directory member.

## Stateful property tests (statem)

`statem` is a dev dependency of this package. Five test modules drive a pure
state machine over generated command lists and shrink a failure to the shortest
list that breaks the same rule; each campaign has a fixed seed, and a
coverage test replays `statem.commands` to fail if a case the rules name is
never reached.

- `blocksummarybook_property_test` and `glancepace_property_test` run the two
  pacing books under the shipped pace and a tight one. The oracle sits in the
  system under test, beside the book, because it must see the launches; the
  model is empty, since every event is admissible. A request that ends is named
  by position among those the oracle holds out. Each rule of the two
  `client/CLAUDE.md` entries above is a violation tag.
- `advisorguard_test` keeps the scripted bounds run and adds generated sessions
  against a reference of the four `decide` rules, under three policies, with a
  codec round trip after every step.
- `peer_outbox_property_test` composes `claim`, `room`, `settle` and `expire`
  over a dictionary of encoded rows the way `peer_outbox_store` does, against a
  reference of the module's Flow, in three campaigns (a few ids claimed again
  and again, the 64-row bound with eviction, a strand that only fills).
- `membership_ledger_property_test` is described with the ledger above.

`blocksummarybook_property_test` found one defect, now fixed. `landed` passed
the book as it stood before the landing stream was marked idle to `consider`,
whose `asking_live` therefore still counted the ended request's slot: while
`live_concurrency` live requests were out, the stream whose request had just
ended never relaunched for the growth that arrived meanwhile and waited for its
next fragment. The bound held; the coalescing rule did not. The shortest
sequence was four commands: a stream grows to its first request, a second
stream grows to its first request, the first grows by `every_bytes`, and the
first request ends. `landed` now writes the idle stream into the book before
`consider` weighs the relaunch, and the `coalesce` tag holds it there.

## Configuration reload and edits (protocol-change/092)

A daemon session takes an edit to the `loom.toml` it loaded without a daemon
restart. `client/config_watch` is a weft actor in the session's restartable
service tier, started by `serve.with_config_watch` when the profile desk carries
a `watch` (`profile_switch.Desk.watch`, a `config_watch.Source`: the effective
path, the fingerprint the builder read before the open, and
`serve.check_config` under the registration's profile and model). It reads the
file once a `poll_ms` tick, bounded to `max_file_bytes` of regular text, acts on
a changed text only when two reads agree, checks it, and calls
`gateway.configuration_changed`; a text that fails is logged once as
`config.refused` by path, never with the parser's reason. The hub's `Reload`
(`Current | Owed | Reopening`) is paid in `reopen_if_owed`, after a pull and the
held-queue drain, by `desk.restart()` once `live` is empty, the profile switch's
own path. A session with no file, or no daemon, runs no watcher. A reopen ends
attachments (the terminal reattaches, a web page needs a reload) and the
session's background jobs.

The fingerprint is of `config_watch.session_view`, not of the bytes: the parsed
document, keys ordered, without `[executors.*]`, `[distribution]`,
`[executor_link]` and `[executor_listener]`, plus the key paths those last two
name (`untrusted_config.secret_files`, the reader `serve.link_secrets` uses to
mask them in the session's jail). A session open validates the daemon tables
(`catalog.parse_with_document`, which `Source.check` also runs) and reads a value
from none of them, so `loom vm up`, `rm` and `--vm` rewriting `[executors.NAME]`
rows do not reopen open sessions; the first `[executor_link]` (a new key to mask)
still does, once. Text that does not parse is its own view. Do not drop a table
from `daemon_tables` without finding its session-open reader first: the key mask
was the one read found in these.

`serve.check_config(path, text, profile, model)` is `load_config`'s parse over a
text, with no secret resolved: `load_config` is the read and `parse_config`, and
the eleven-field result is the alias `Loaded`.

A proposal of kind `proposals.Config` edits that file through the 086 queue.
`Wiring.config` is `Some(ConfigFile(path, check))` from the same desk; `propose`
with `target: "config"` stores the absolute path as `target`, and the decoder
holds a config row to an absolute path. `loadable` runs `edited` and then the
check, at submission and at approval; `writable` refuses an approval from a
session whose own configuration is another file; `write_target` writes through
`write_file` (staged, renamed), keeps the permission bits and refuses a symbolic
link. Config edits carry no fence check and no header, and are bounded by
`config_watch.max_file_bytes`. `config_proposals_test` is the statem spec of
that lifecycle and `config_watch_test` of the watcher.

## Memory overview (protocol 087)

`client/memory_overview` reads the inject mode, the two file sizes, the
newest notes and rules and the pending count into one bounded board for
`memory_get`. It is owner-only and wired through `gateway.with_memory_overview`
in `serve`. The notes come from `memory.read_note_entries`, which takes no
lease, so the read never waits on `remember`. A section that
fails is `unavailable`, never an empty list, and every cut is counted in
`omitted`. Lint R13 reads backticked names in a Flow section as function names.

## Registry linearizability (`test/client/daemon/manager_parallel_test`)

`statem_parallel` runs concurrent `Open`, `Stop`, `Probe` and stale-token
requests (`resolve_incarnation`, `operation`, `stop_if_incarnation` with a
retired or never-issued token) against two sessions of the real registry over
an in-memory catalogue. The model is the set of sessions with a live slot; a
stale token must be `StaleOperation` whatever the model says. `Stop` is the
compare-and-set in use: it re-reads and retries when a concurrent
stop-and-reopen overtakes its token, and a ledger actor records which tokens
`open` handed out and which a stop saw retire. `finish` fails an incarnation
that was handed out and neither retired nor stands (a second claimer that won),
and a quiet registry that still reports a stopping or blocked slot. A stop that
read a token and acted on it unconditionally later is found only when its window
spans a retire-and-reopen, so the defect is probabilistic per run; the sequential
mutations (admitting a second slot over a building one, dropping the token
comparison) fail every run. Three branches race; the census test fails if
generation stops pairing an `Open`, a `Stop` and a stale request across
branches.

## Isolated Mermaid assets (protocol-change/091)

The fixed `ui_http.Asset` table includes the Mermaid frame document and its
bundled classic script. `ui_assets.load` reads them once at startup like the
other assets. The HTML response uses its separate renderer content policy
after ordinary security headers have been applied; appending that policy to
the session page policy would leave `frame-ancestors 'none'` active and block
the frame. Only the fixed renderer document route receives this exception.
The HTTP sandbox is also effective on a direct visit. No session input enters
these routes, and source travels between the parent and its opaque child only
as revisioned JSON string messages. See
[protocol-change/091](../../protocol-change/091-isolated-mermaid-diagrams.md).

## Sessions another orchestrator's page starts (protocol-change/094)

A `[spawners.<name>.top_level]` table on the box lets the spawning orchestrator's
page start top-level sessions there and drive them. The relay is pull-only: every
message goes laptop to box over the pinned link, dialled on demand, and the box
sends nothing on its own. Tests: `remote_top_test`, `relayed_session_test`,
`top_host_test`, `top_relay_test`, the relayed cases of `remote_decision_test`
and `gateway_test`, and `orchestrator_port_test`.

- **The table** is `spawners.TopLevel` (`Spawner.top_level`, `None` means the
  spawner may create none): `executors`, `pools`, `folders` (`NoFolders` or
  `RecentFolders`, default recent), `profiles` (`None` is every profile),
  `max_sessions` (1 to 64, default 8), `max_per_hour` (default 10) and
  `approval_ceiling`. The decoder refuses an executor, pool or profile this file
  does not configure, a `folders` word other than the two, and any key it does
  not know, so the dropped `list = "owner"` and typed folders fail the file.
- **The vocabulary** is `client/remote_top`, with no process in it. `Placement`
  is `Folder`, `Workspace` or `Pooled`; `Refusal` is `UnknownSpawner`,
  `TopLevelOff`, `NotOffered`, `CapReached`, `NotRelayed`, `InvalidArgument`,
  `NotYetOpen` and `StoreFailure`, and `retryable` is true only for the last two.
  The offers, a page of sessions and a row cross as JSON so the box can measure
  them, and the laptop reads them with total decoders (`decode_offers`,
  `decode_page`, `decode_row`, `decode_placement`) that check every bound and
  refuse a page whole. A page is at most 64 rows and 64 KiB, offers at most 256
  entries, a row at most `max_row_bytes` and eight requests. `fit_requests` keeps
  a row's oldest pending requests by seq that fit under the row bound and counts
  the rest, so a row is always whole or absent and always small enough to be a
  page.
- **The legacy port** retains eight constructors (`Placements`, `TopCreate`,
  `TopSessions`, `TopHistory`, `TopSend`, `TopStop`, `TopArchive`, `TopResolve`)
  served by a `TopHost` of eight functions with the reply owner's node attribution,
  each in a task of its own. `refusing_top` answers `UnknownSpawner(node)` and is what
  `start_with` uses; `start_with_top` takes the host. The `ask_top_*` functions
  answer `Result(Result(a, Refusal), Silence)`, so the laptop can tell a port that
  is gone from one that is slow.
- **The versioned peer service** is `remote/peer_service`, registered as
  `loom_peer_v1` alongside the legacy port with the same ready epoch and TopHost.
  Its permanent `Exchange(String, Subject(String))` carries `peer_codec`'s total
  bounded JSON. `peer_client.call` requires a correlated positive feature reply,
  then sends only through this service; `peer_top.dispatch` decodes the exact
  operation body after the service checks epoch and revision. Features and
  dispatch share the original deadline. Discovery uses 4 KiB requests, 16 KiB
  replies and at most 64 revisions; operation envelopes are at most 1 MiB.
  Oversized output becomes a bounded error, not a partial successful page.
  Existing host policy still judges every call. Reply ownership supplies the
  existing trusted-VM attribution, not a new transport authentication proof.
  See protocol-change/105 and `peer_compat_test`.
- **The box's host** is `client/top_host`. `judged` resolves the node to its
  spawner and table. `create` judges the placement against the table (a folder
  must be listed, remembered and pass `new_folder.check`), the profile against
  the table and the model against the catalogue, all before anything is reserved;
  `manager.reserve_relayed` then reserves in one registry turn and one catalogue
  transaction (the request id's row, or both caps counted and the registration,
  its mapping and the row together); and `manager.create_scoped` makes the store
  by the path that turns any reservation into a session, under the same request
  key (`catalogue.relayed_key`). A resent create finds the row and finishes a
  reservation whose store was never made. Nothing sweeps a `Reserved`
  registration: it stays listed and counted until the owner deletes it, which
  removes the row with it. Every other message names a session that must be in
  `catalogue_relayed_sessions` for the sender's spawner (`NotRelayed`
  otherwise). A message about a saved session opens it first (`reached`, bounded
  by `open_budget_ms`); a listing never opens one. A relayed session is
  session-only (`domain.SessionOnly`), like a delegate session.
- **A session's answers** are `relayed_session.Endpoint`, published in
  `Resident.relay` beside `spawns` and `inbox`: `overview(ceiling)` (what it is
  doing from `peer_mail.standing`, when its main branch last grew, its pending
  requests with their seq and the part the ceiling admits, its remote children),
  `send` (a receipt under `client/relay/receipt/<id>` written in the delivering
  commit, a steer onto an open run or a started run), `history` (the main
  strand's branch under the child transcript bound), and the hub's `stop` and
  `resolve`.
- **The hub's doors** are `gateway.decide_relayed` and `gateway.stop_relayed`.
  `remote_decision.admit_relayed` is `admit` without the descent test, over one
  `judge`, so the ceiling, the echoed action, the wanted subset, the canonical
  paths and the compare-and-set are shared; the hub's turn is what makes the
  first of two decisions at one seq win. `abort_run` is the body of the
  operator's abort, shared with the stop. Stop's internal reply now reports an
  unreadable strand as an error, and the host resolves only the observed resident
  incarnation. A transition or failed lookup cannot become successful idle Stop.
  StoreFailure after a dispatched action is uncertain; Archive's NotYetOpen can
  follow an admitted stop. Stop/Resolve pre-send NotYetOpen remains conclusive.
- **The registry** gained `reserve_relayed`, `relayed_of`, `relayed_sessions`
  (a page with each row's live status) and `archive_relayed` (the slot check and
  the archive in one turn; the host stops the session and retries until it has
  drained). `new_registration` is the minting both `reserve_creation` and the
  relayed reservation use.
- **The laptop's relay** is `client/remote/top_relay`: `over` (the production
  dial through the membership and the roster) or `through` (an injected stable
  peer address and `Timing`, for tests). Both use the versioned service, never a
  probe followed by a legacy named send. Missing endpoint or revision is
  Unsupported; a stale epoch is PeerChanged and invalid features are InvalidPeer.
  Those facts precede dispatch on this attempt; none retracts an earlier
  unanswered mutation. `placements`, `sessions`, `history`, `stop`, `archive` and
  `resolve` are asked once; `create` and `send` are resent with the same request
  or message id for `retry_window_ms` (30 s, pausing 500 ms doubling to 4 s) when
  the answer was lost or the box said `NotYetOpen` or `StoreFailure`. A first try
  that cannot connect fails at once as `Unreachable`; one that was sent and then
  lost the link ends `Silent`, and `session_for_request` finds the session in the
  next page by its request id. A connected node whose port is gone is
  `Silent`: port death neither identifies the build nor retracts an admitted
  request. After an uncertain attempt, a later dial failure or refusal keeps
  that uncertainty; a successful answer resolves it. An unreadable send landing
  also leaves delivery unknown. `all_sessions` reads up to `max_pages` pages.
  `client/remote/top_view` keeps the last good rows and when they were read,
  marks them stale through a failure and keeps the time the failures began.
- **Invariants.** Policy refusals before reservation charge no cap; a retryable
  creation refusal can follow a durable reservation. A create is
  idempotent by request id and a send by message id. No sweep drops a reserved
  relayed registration. A listing opens nothing. `TopHistory`, `TopSend` and
  `TopResolve` open a saved relayed session; `TopStop` does not. The box never
  dials the laptop for this. The page's browser never reaches the box.


## The live session feed, the box half (protocol-change/108, slice 2)

A relayed session's page on another orchestrator can be the full session page.
The box attaches to the session's gateway the way a page socket does, queues the
frames the gateway writes, and the laptop pulls them with a long poll through the
stable peer exchange and sends its lane's frames back in pieces. The box sends
nothing on its own. Tests: `remote_feed_test` (the codec), `feed_queue_test`,
`feed_pieces_test` (fixed-seed `statem` properties), `feed_directory_test`,
`feed_host_test` (one VM: real gateway, real `TopHost`, real stable endpoint) and
`gateway_peer_door_test`. The model is `protocol/models/live-relay`.

- **The vocabulary** is `client/remote_feed`, with no process in it, as
  `remote_top` has none: the bodies of `108.attach.1`, `108.feed.1`, `108.send.1`,
  `108.detach.1` and `108.worktree.1`, the answers, the bounds both ends hold and a
  total decoder for each. `peer_codec.revisions` advertises the five and
  `peer_top.dispatch` decodes a body with `remote_feed.decode_request` and calls
  `TopHost.feeds`, a `remote_feed.Host` of five closures. `remote_top` gained
  `FeedEnded(lapsed | stopped | revoked)`, `CapReached(MaxFeeds, _)` and
  `NotOffered(OfferedPage, "live")`.
- **The workspace observation** (`108.worktree.1`, the last addendum of
  protocol-change/108) is a read-only request that touches no queue, cursor, piece
  or lease. The box's feed carries `feed_host.Settings.observe`, built in
  `top_host.started_feed` over the feed's own check and the session's own
  `relayed_session.Endpoint.worktree` (`serve.observe_worktree`). `feed_host.observation`
  hands the closure to the request task, which runs it
  (`top_host.worktree_observation`: the check again, capped by
  `ui_relay.may_read_workspace`, then `remote_feed.observed` for the bound).
  The laptop's `top_relay.worktree` asks once, and `ui_socket.relayed_worktree_answer`
  turns the answer into a `worktrees.Read` through `worktree_view.decode`; an
  `Unsupported` box is `Withheld`, which the component never asks about again.
  Tests: `remote_feed_test`, `peer_feed_test`, `feed_host_test`, `top_host_test`,
  `worktree_page_test` and `relayed_changes_test` (a real repository through the
  relay).
- **The pure parts** are `remote/feed_queue` (the numbered queue: unacknowledged
  frames bounded at 512 and 1,048,576 bytes, a poll's `after` acknowledges, a
  bound passed lapses the whole feed and never one frame; the lease is not here,
  it is `feed_host`'s timer), `remote/feed_pieces` (the lane's frames put back together: pieces in
  order, a piece admitted before is answered again and changes nothing, so the
  gateway receives each frame once and whole) and `remote/feed_filter` (the closed
  command table: forward, `forbidden`, a decision through the relayed door, a
  forget of one grant, or a refusal). None holds a process or reads a clock.
- **The processes** are `remote/feed_host`, one `weft/state_machine` per feed
  (`Live` and `Ended`) whose timers (the held poll, the lease, the forget) are named
  timeouts, and `remote/feed_directory`, the one place a token is found among the
  feeds of the sender's spawner and the one place the cap of eight per spawner is
  counted, from reservation until the feed's process exits, an ended feed
  included. A feed attaches with `gateway.attach_authenticated_flushing` giving its
  own pid as the socket, so the gateway drops the attachment when the feed exits.
  The permit, of class `root.Feed` and charged `remote_feed.feed_charge_bytes`
  (28,049,408, so eight feeds take about 42 percent of the default budget), is
  reserved by the process that answers the attach and transferred by the feed's
  own process (`top_host.Context.admit`). A feed watches the attach's process until
  `feed_host.registered`, so a cancelled attach leaves no uncounted feed. The
  feed's gateway connection id is its own random id, never its token. A piece that
  does not end its frame carries at least `remote_feed.min_piece_bytes`.
- **The door** is `gateway.PeerDoor(spawner, Decides | Watches)`. `gateway.attached`
  does not count a feed that `Watches`, so a refused call in a session whose
  spawner has no `approval_ceiling` settles in band, and one whose spawner has a
  ceiling parks, as under a local page.
- **Invariants.** A decision never reaches the gateway's own `approve`: the feed
  turns `approve`, `approve_for_session`, `deny` and a forget of one grant into
  `gateway.decide_relayed` with the spawner's name and ceiling, so the hub's
  `admit_relayed` judges it. The queue's bound ends a feed and never drops a
  frame. A poll that supersedes a held poll releases it at once. A token is looked
  up only among the sender's spawner's feeds. The feed host blocks on a gateway
  call, for at most the gateway's six seconds, and never on the laptop. The attach's
  label names the session with `registration.name`, as the box's own page heads itself
  (`top_host.heading_of`), and not with the first prompt a listing row shows, so the
  relayed page's title reads as the box's page's does.

## The live session feed, the laptop half (protocol-change/108, slice 3)

The laptop's page for a session on another orchestrator is the session component
with `daemon/ui_feed` as its transport. `ui_feed` plays the part `ui_relay` plays
for a local session: it keeps one long poll open on the feed the socket attached,
hands each frame to the component's inbox as `connection_event.Incoming`, sends the
lane's frames to the box in pieces and ends with one of `web_view/ending`'s fixed
reasons. Tests: `feed_cursor_test` and `feed_outbox_test` (fixed-seed `statem`
properties, seeds 1084 to 1086), `ui_feed_test` (the process against a scripted box
and a hostile one), `ui_feed_box_test` (the process against the box's real feed host
and gateway in one VM, with a link a test cuts and restores) and `top_relay_test`.
The model is `protocol/models/live-relay` (`UiFeed.p`, `Lane.p`), whose README lists
the rules the code follows and the specs, mutants and probes that guard them.

- **The pure parts** are `remote/feed_cursor` (the laptop's place in the feed: `after`
  is the last frame handed on and moves one frame at a time; only the reply to the
  poll in flight is read; a frame numbered `after` or less is dropped; a skipped
  frame ends the feed; an answer that reports an ending hands on no frame; a poll
  with no answer is asked again after 250 ms doubling to 2 s) and `remote/feed_outbox`
  (the lane's frames queued and cut into pieces of at most `piece_bytes` ending on a
  character boundary, one piece in flight, a piece with no answer sent again
  unchanged; at most 32 frames and 25,165,824 bytes). Neither holds a process or reads
  a clock.
- **The process** is `daemon/ui_feed`, one `weft/state_machine` with a single phase.
  Each poll and each piece is a weft run of its own that reports to a sink the
  process selects, so an answer that arrives after its task is gone reaches a dead
  process, and the mailbox holds the lane's messages and at most two replies. The
  pauses are named timeouts. `top_relay` gained `attach`, `poll`, `send_piece` and
  `detach`, and `peer_client.call_at` dispatches against the epoch the attach observed
  with no discovery.
- **The socket's choice** is `ui_socket.chosen`, made in `upgrade_home` before any
  component starts, over the attach's outcome (`ui_choice_test` covers every arm): an
  attach that succeeds starts the session component with `Standing.route = Relayed(page)`
  and `ui_feed`; a box that cannot be reached, or asked for another try
  (`remote_top.retryable`), starts the same component with a transport that answers
  `PeerUnreachable`, which the browser retries; a box at its feed cap answers
  `PeerCrowded`; a box without the revisions, with `page = "paged"`, or whose answer does
  not read starts the 094 home page with a sentence that says why (`relayed.Fallback`).
  No answer is cached. A relayed route holds a `root.PageOperator` permit. Its images are
  served at the relayed document's `.../sessions/<id>/image/<ref>/<position>`
  (`ui_http.RelayedImage`, with the reader kept per tab: `ui_sessions.register_images_for`), and its tool-result links are not drawn (`lane.Unlinked`).
- **What the page shows** when the link drops: the component decides it, in the same
  update that ends its lane (`component.lane_failure`), because it ignores a close that
  arrives after. A lane that fails on a relayed route ends as `PeerUnreachable`, a waiting
  page the browser reconnects, and on a local route as `ConnectionFailed`. `ui_feed` ends
  with `ConnectionFailed` on a shut, which only picks the socket's retry close code. A box
  that says the feed is gone ends it with the ending it gave, and a lapse is
  `ConnectionFailed`, since the page redraws from a fresh attach. A box at its feed cap is
  `PeerCrowded`, its own waiting words.
- **Invariants.** The feed's token is a secret of the `ui_feed` process and is never
  logged or drawn. A frame from the box is decoded by `remote_feed`'s total decoders,
  bounded by the stable exchange's envelope, and reaches the page only as a frame a
  local gateway would have written. The page draws no control for a command the box
  refuses (`component.route`), and its Forget is offered only on grants the box's
  spawner approved (`session_view/remembered.Spawner`).

## The relayed session page's daemon side (protocol-change/094, slice S2b)

`ui_http.route` has `RelayedPage(key, orchestrator, session_id)` and
`RelayedSocket(.., nonce)` for `/ui/p/<key>/orchestrators/<name>/sessions/<id>[/ws]`.
`ui_http.relayed_target` is the grammar: the name satisfies `catalogue.is_profile_name`
and the id round-trips through `ids.parse_session_id`; anything else is `Unknown`.

- `server.Visit(orchestrator, session)` is what a home socket is opened for.
  `home_socket` takes `Option(Visit)`; `admitted_visit` refuses a page that is not the
  owner's at the Operator ceiling (403) and an orchestrator not in
  `config.movers.orchestrators` (404), for the page document and the socket alike.
  `Ui.home` takes the visit as its last argument and `main.web_view` builds the relay
  (`top_relay.over(membership, orchestrator_roster)`, or one that names nothing without
  distribution) and passes it to `ui_socket.upgrade_home`.
- `ui_socket.visiting_for` builds the page's `home.Visit` from the relay: each function
  runs in a `read_task`, a press first passes `owner_operating` again, and a reply gets a
  fresh `hex_entropy(16)` message id that the relay resends with.
- `daemon/ui_top` is the plain-function layer over `remote/top_relay`: `read` (the row
  from `all_sessions` plus the newest 50-entry transcript page), `row_of`/`need_of` (a
  request becomes an `approval.Review` and is worded by `approval.presentation`, with
  `outside_lines` for grants beyond the ceiling), `send`/`stop`/`archive`, `decide` (re-reads
  the box's list, finds the request by identity and `seq`, builds `Approve(admitted, action,
  scope)` from the box's own record, and refuses a moved, missing, nothing-admitted or
  non-rememberable request before sending), and `judge`/`create` (a create is checked
  against a fresh `Placements`; a page that chose no profile gets the first the box lists,
  and a box listing none is `NoProfile`). `offers`/`offers_of` read the box's offers as
  `web_view/orchestrators.Offers` (an executor's report, a pool's ready count as that many
  placeholder names), `listing`/`listed_of` read the first page of its sessions for the
  sidebar (an archived row and a row whose identity is not canonical are dropped), and
  `found` creates and then delivers the first message (`Founded`, `Unsent` when the
  message did not arrive, `Refused` in words, and a typed folder is refused here).
  Read failures use read-specific words; failed creation or decision preflight
  sends no action. Failed resident overviews and transitional sessions refuse
  the listing with `StoreFailure`; saved and unfinished creation records remain
  listable without opening a runtime. Resident resolution uses the observed
  incarnation, so a replacement is not read as the earlier instance.
- `ui_socket.orchestrating_for` builds the page's `home.Orchestrators`: the reads need
  `open()`, a create passes `owner_operating` again, spends the credential's creation
  allowance (`ui_sessions.reserve_creation`, shared with a local creation) and draws a
  request id and a message id. `home_orchestrators_capability` hands it to the owner's
  operating page of a daemon with an orchestrator and to no other. `server.PageGrant`
  gained `key`, which the relayed address is built under, and `HomeAttachment`
  `orchestrators` (the names).
- Tests: `ui_http_test` (routes, grammar, a seeded property), `ui_route_test` (page and
  socket admission, the visit reaching the upgrade, the create allowance and the
  capability) and `ui_top_test` (real ports on this node, including the offers
  conversion, the listing and `found`).

## Project mode (slice 1, protocol-change/106)

The daemon runs projects: a catalogue row, a `router` role session and one
ordinary top-level worker session per ticket assignment
([design note](../../docs/design-notes/project-mode.md)).

- `client/project_standing.Standing` is `Ordinary | Router(project) |
  Worker(project, ticket, seq) | Member(project)`, lifted from `catalogue.project_standing`. The
  deciding sites match it with no catch-all: `manager.project_free` (move and
  archive, and the delegate sweeps) goes through `mobility`, `serve.project_shaped`
  through the standing, and the gateway ceiling through `tool_ceiling`. It is
  separate from `spawners.Standing` and `session_directory.Standing`, and delegates
  are not on it. `Seat` pairs a standing with the tool seam built for the session
  and, for a worker, its `client/project_jail.Jail`. A `Member`
  (protocol-change/138) is an ordinary session the owner put in a project: it has no
  seat, it may move and be archived, and it is listed with `project` and never with
  `standing`, which clients read as "not a conversation to pick".
- `client/project_conversation` is `projects.conversation` (protocol-change/139): the
  owner's posts, the router's replies to them and the changes of tickets, in ledger
  order. A line's entries are added in `project_host.moved` (engine events) and
  `keep_line` (records), which live commits and replay share, and `Host.said` goes in
  the snapshot document because a compaction deletes the lines. An answer
  (`project_records.answer_purpose`) is kept there and never among the board's drafts.
- `client/project_reactions` (protocol-change/152) is the pure table of emoji on a
  project's messages, folded from `Reacted` ledger records, which no engine event
  accompanies: a reaction is never a trigger. A target is a ledger line (post, answer,
  router message) or a worker's session record. The owner's arrives by
  `projects.react`, an agent's by the `react` tool through `projectseam`, which names
  the router or the worker from the calling session. Compaction drops the lines and
  writes the table's marks back as records, keeping only those whose message survives.
- `client/daemon/project_places` answers `projects.list`, `get`, `update`, `archive`,
  `restore`, `add_session` and `remove_session` over a `Reach` of closures, so
  `project_places_test` runs it with a real catalogue and no daemon. An archive ends
  the actor first (`project_host.retire` refuses while a ticket is worked), drops it
  from the table, marks the row and stops the router; a mark that fails starts the
  project again. `create`, `restore`, `archive` and `reopen` each run whole inside
  `project_book.holding`, which gives a project to one request at a time and lets go
  when the holder dies; `ensure_running` relies on it. An archive of a project with no
  actor asks `project_host.working_at_rest`, a replay that performs nothing. The record lists at most `listed_members` (200) members, which keeps
  it under the 60,000-byte reply frame at every other bound.
  `project_start.instructions` reads the project's instructions from the catalogue for
  each build of a member, a worker or the router, and `serve.Settings.project_instructions`
  carries them into the prompt. `server.create_session_in` reserves, joins and then opens
  a session created with a `project`, so its first prompt has them. `project_start.create`
  over an archived project answers it with its state and starts nothing.
- `client/project_store` keeps a project's shared files (protocol-change/151): contents by
  digest under `<state>/projects/<id>/shared/blobs`, versions in `files.db`
  (`storage/project_files`). It has no process. An upload is staged with `begin`, `add`
  and `finish`, and `finish` renames it into place inside the transaction that records it, so
  the immediate transaction is the only lock and a save and a sweep can't race. Two
  modules stand over it and decide who may do what: `client/daemon/project_shelf` for the
  owner (command bodies, and the HTTP `receive` and `send`), and
  `client/daemon/project_desk` for a session, which fills `tools/project_files`. The desk
  asks for the session's standing on every call and takes the author from it, so never cache
  one there. `serve.Settings.project_files` carries the seam, and `serve.file_tools` adds
  the tools after `project_shaped`, whose router shape drops what it doesn't name.
  `project_start.shared_directory` makes the directory before a session opens, because
  `workspace_policy` masks only what exists.
- `client/project_jail` maps `project/policy.WorkerPolicy` and the owner's session
  policy onto what a worker runs under: `sandbox` (the owner's policy for an
  explicit Mandate, `NetworkOff` for an inferred one, because nothing enforces a
  registry allowlist), `approvals` (`escalate.none` when refused, so no record is
  written and no person is asked) and `tools` (the peer and `agent_*` tools are
  above it). `project_start.seat` derives it on every build of a worker's
  session from the Mandate the actor told `project_book`, never from stored
  session configuration, and `serve.seat_project` applies it.
- `client/daemon/project_host` is the actor, on `weft/actor`, one per active project
  and the sole writer of its ledger. `commit` asks `engine.apply`, appends the
  event with its effect rows in one `append_with_effects`, and keeps the new
  state only after the append; `perform_due` then runs the queued rows, bounded to
  eight rounds a message. Effects are idempotent by key: `StartJob` by the engine's
  `request_key` (never randomise it), `DeliverJob` by the receipt of
  `peer_mail.Trigger` keyed on `trigger:session`. Triggers, questions and replies
  are host records (`client/project_records`, a `host` field no engine event has)
  in the same ordered history. Times are `Ports.now_ms`, system time.
  Comparing tickets is not a job (protocol-change/140): `tick` ends in
  `compare_when_due`, which runs `Ports.compare_heads` (`project_repo.compare_heads`
  over `host.git`: a diff per commit, a `merge-tree` per pair that shares a path) in a
  weft task and keeps the answer in `Host.overlaps`. It writes nothing to the ledger and
  reaches only the board's `overlaps`, so it changes with no new `revision`.
  `worktrees.git_output` is `run_git` for a command whose exit code is its answer.
  Finishing work is three jobs in order. `ObserveJob` reads an idle worker's head
  through `Ports.observe_head` and commits `HeadObserved`, with `project/protect`
  deciding the protected paths from the diff, so a touched head never gets a
  `RequestCheck`. `observe_head` answers `Intake`: `Taken` when the host repository
  holds the commit and the diff was read there, `NotTaken` when it refused the
  commit (`intake_refused`: the actor records the commit as a head with its paths
  counted as protected, then a `ReviewRequested` with `model.IntakeRefused` and
  the host's words, so no check or publish runs for it). `CheckJob` runs
  `Ports.run_check` in a witnessed `weft` task (`in_task`, deadline = wall plus
  margin) and the answer returns as a `CheckSettled` message; the row is deferred
  past the deadline and settled by the answer, and a task that dies leaves it to
  run again (three attempts, then `ReviewRequested`). `host.passed` is called only
  in `check_passed`, after the run is written as a `CheckRecorded` record whose
  ledger position is the proof's entry. A failure is told to the live worker as a
  `check` trigger with the output inside a fence (`tell_worker`). `PublishJob`
  runs `Ports.publish` the same way, only when `Policy.publish` is on and the
  commit is the one a pass or a person vouched for; `Policy.publish` off, no
  remote and no `gh` become `ReviewRequested` with the reason. `projects.publish`
  is `project_host.publish`, refused while publish is off. `Ports.run_check` and
  `observe_head` are built in `project_start` (`run_check`, `observe`) over
  `client/project_repo` and `worktrees.check_runner` (a second sandboxed Git so a
  check does not hold the attach pool's one slot); `publish` is
  `client/project_publish` (`git push` from the host repository to the pinned URL,
  without force or hooks, REST through `gh api`, lookup before create).
- `client/project_repo` is where a worker's Git stops. A worker's workspace is a
  clone the host makes (`git clone --no-hardlinks`, `origin` removed, branch
  `loom/<ticket>-<seq>`) under `<state>/projects/<id>/tickets/`, with a real `.git`
  directory, so `workspace_policy` adds no writable root for it. A ticket with a
  recorded head starts its next clone there instead (`project_repo.clone` and
  `clone_from` take a `Start`: `FromOwner`, or `FromCommit`, a template-less repository that fetches
  the commit from `host.git` by path, so it has no remote at all, with hooks and
  `core.fsmonitor` off on the command line), unless the owner's `HEAD` already
  contains the head, as for a merged ticket the owner pulled. The host
  repository `<state>/projects/<id>/host.git` is bare, made by `ensure_host` when
  the project's actor starts, written only by host code, and masked in every
  session (`workspace_policy.protecting_projects`: the host repository, the
  ledger and its side files, the check trees; a clone is not masked because it is
  removed with its ticket and a mask over a removed path refuses every call of a
  session that still holds it). `ensure_host` also pins the owner's
  `origin` push URL in `host.git/loom-origin-url`, once; `publish` pushes to that
  URL literally and never by remote name. `intake` reads the clone's `HEAD`,
  fetches exactly that commit into the host repository under
  `refs/tickets/<ticket>/<commit>` (jailed: clone read-only, host repository
  writable, `transfer.fsckObjects`), requires the id the host repository holds to
  be the one the clone named, and reads `base...commit` there against the owner's
  `HEAD` fetched into `refs/base/head`. `check_tree` cuts the check's repository
  from the host repository. `release` keeps a clone with working-tree changes or
  with any ref or `HEAD` naming an object the host repository lacks, comparing every
  ref rather than the branch the clone says it is on. `sound_clone` is checked by
  `project_start.seat`: a worker whose `.git` was turned into a file is refused its
  session, because the session policy widens to the Git directory such a file
  names. Every host Git command here runs in the sandbox with
  `GIT_NO_REPLACE_OBJECTS` and `GIT_CONFIG_GLOBAL=/dev/null`
  (`worktree_git.environment`); the push runs unjailed with the redirecting
  variables removed and the owner's global configuration kept
  (`project_publish.run_git`). Ordinary linked-worktree sessions keep
  `widening_linked_worktree` unchanged. An answer is a `DeliverJob` for `model.answer_id`, source
  `owner`; with no live session it waits in the ticket's inbox. The `started`
  pair is finished by `mark_live` when a retry finds the session bound.
- `client/daemon/project_start` fills the actor's `Ports` from the registry:
  `create` (project id is `p-` and twelve hex of the workspace's SHA-256),
  `ensure_running`, `start_worker` (clone named from `<ticket>-<seq>`, then
  `manager.reserve`, `catalogue.bind_worker`, `manager.create_scoped`, in that order
  so the session's builder reads its standing), and `reopen` at boot. `create` takes the
  model profile the router is registered on and checks it first (`NotCreated.ProfileRefused`).
  The project's profile is its router's registration and is stored nowhere else:
  `worker_roles` starts a worker on it unless the agent names one, and `open_router` repeats
  the registration's profile, because a repeat that differs is refused as a conflict. `reopen`
  also installs the registry's end bell (`manager.on_session_ended`, rung when a
  running slot faults, with the fault's text, and again when any slot drains, but
  never while the registry shuts down); the bell casts to `project_book`, which
  casts `project_host.session_gone` to every actor, and the actor ends the
  holding assignment as `WorkerFailed` only if it still holds its slot, so a stop
  the host ordered or a worker at rest reads as nothing. `reopen` makes the same
  call for a live assignment whose session has no registration.
  `client/daemon/project_book` is the table of handles, and of each ticket's
  Mandate (`Ports.remember_mandate`, called for every ticket when the actor starts
  and before each worker start; a builder cannot ask the actor, which waits for the
  build), that the builder reads, and the
  `factory_supervisor` (temporary children) every actor is started under
  (`launch`), so a control handler that ends abnormally cannot take a project's
  only ledger writer with it. The table also monitors each launched actor: a
  crash starts a new one from the same `Config` in a weft task (boot replays the
  ledger, so nothing is lost), the stale handle stays until the new one replaces
  it, and more than `Restarts.budget` (3) crashes in `window_ms` (5 minutes), or
  a restart that fails, gives the project up with a `project.actor_given_up`
  error and no handle; `shutdown` is not a crash and `project_book.stop` ends
  the table. The seat a session is built with holds a `projectseam.Finder`
  (a table lookup per call), not a handle, and `Ports.router_pin` is applied by
  boot. A worker's
  memory domain stays its own clone's: `domain.Scope` has only `WorkspacePrivate`
  and `SessionOnly`, and the id derives from the canonical workspace path.
- `client/projectseam` fills `tools/project`'s closures over the actor. `serve.Settings`
  gains `project`; a router's registry is `route`, `project_read`, `reply`, `ticket`, `say`,
  `note`, `propose_setting`, `remind`, `routine` and `run_program` with the
  built-in `fs_read`, `grep`, `agent_spawn`, `agent_wait` and `history_search`
  (`project_standing.router_builtins`, protocol-change/142) and nothing else (no `bash`,
  no `code_mode`, no extension), a worker's loses the peer and
  `agent_*` tools, and `gateway.Options.tool_ceiling` makes `set_config` refuse a
  name above the router's list. `client/project_packs` derives both packs
  from `prompt/default`: the worker's replaces the `delegation` section, and the
  router's also shortens `identity`, `tool_discipline` and `conduct` and empties
  `environment` and `sandbox`. `serve.render_prompt` leaves the operator's and the
  workspace's instruction files out of a router's prompt.
- A router's seat (protocol-change/142): `serve.router_sandbox` narrows its base policy
  to the workspace with no network, `project_approvals` settles its refusals in band, and
  `seat_project` allows four helpers, one deep, on this orchestrator alone. A helper holds
  `fs_read` and `grep`, because `agency.Config.withheld` keeps the rest from every child.
  `project_run_end` signals the project only for the router's own run
  (`agency.runs_for`) and only when no inner hook answered the end with a message, or a
  helper finishing would end the turn under the router. `renew_router` runs before the
  pinned prompt is read and reseats a router whose pinned pack is not
  `project_packs.router_version`, so **a change to the router's pack must change that
  version**. It reseats one too whose pinned prompt lacks the project's current
  instructions (`system_prompt.carries_project`), and `project_host.current_router` stops
  the session before a batch under changed ones, so that the delivery opens it again.
  A prompt an operator fixed has no version and is left alone.
- `project_repo.land` puts a ticket's commit on `project/<ticket>` of the owner's own
  repository (protocol-change/143). **It is the only code that writes that
  repository**: unforced, unhooked, and refused by Git for a checked-out branch. The
  actor runs it in a weft task that carries the caller's reply subject
  (`LandTicket`, then `LandSettled`), so the caller waits past the actor's usual ten
  seconds. A `Landed` record is all that is kept, and the action word `land` is the
  host's, not `project/action`'s. Tests: `project_repo_test`, `project_land_host_test`.
- `project_read`'s `conversation`, `diff` and `files` (protocol-change/144) are not the
  actor's to answer. `serve_resource` finds the session or the commit and replies with a
  `Fetched` closure, and `project_host.read` runs it in the tool call's process, so **no
  file or Git read of the router's runs in the actor**. A conversation is
  `sqlite.scan_strand_at` over the session's file through `project_transcript.of_records`,
  which leaves out reasoning, tool output and harness frames; a diff is
  `project_repo.change_of` over the host repository; names are `project_repo.names_in`.
  Every page of the first two carries `evidence_note`. Tests: `project_transcript_test`,
  `project_land_host_test`, `project_repo_test`.
- The router's `ticket` tool (protocol-change/145) reaches `act_now`. It tries the event
  on the engine first, then writes the note's `TriggerText` and commits, so **a refused
  act leaves no text and an accepted one is never without it**. `with_post` copies the
  owner's post under the router's words, last, so nothing the router wrote reads as the
  owner's. The note id is `note-<ledger line>`. Tests: `project_direct_host_test`.
- The router is woken when a ticket comes to rest (protocol-change/146). `project/news`
  decides; `start_news` writes `RouterHears` once at boot, `wake_when_due` runs on the
  tick alone, and `tell_router` writes the text at delivery with `project_news.notice`.
  A wake is a `tell` outbox row sent at most once, and **while one is queued or being
  sent the turn is not settled**, or an act of the router's in the middle would end it.
  `say_now` writes the `told` record with `RouterSaid`, and an open question is counted
  by `needing_now`. A test that offers the router something after a ticket came to rest
  must end the wake's turn first (`router_run_ended`). Tests: `project_news_host_test`.
- The router's notes and proposed settings are `project_notebook.Notebook`, folded from the
  records `note`, `note_heard`, `note_dropped`, `proposed` and `proposal_settled`
  (protocol-change/147, 175). **An owner's note needs a post of the owner's, to keep and to
  drop** (`direct.cited`). A note of what a listed sender said through a relay
  (`asking.heard_from`) is stored apart as `FromOther`, bounded by `max_heard`, and never
  drops an owner's. **A proposal changes nothing until `settle_proposal`**, which takes the path of the owner's own
  change. `proposable_keys` holds the three settings that may be proposed. `compacted` drops
  the five records from the lines it keeps and writes `project_notebook.records` instead. A
  router's `history_search` is narrowed to its own session by `serve.project_history`. Tests:
  `project_notebook_test`, `project_news_host_test`.
- A reminder (protocol-change/154) lives in the notebook beside the notes.
  `remind_when_due` runs on the tick and records `reminder_fired` **before** it delivers,
  so a restart loses one reminder and never repeats one. `[project] max_reminders` bounds
  them. The owner's `projects.set_reminder` and `drop_reminder` (protocol-change/159) go
  through `owners_reminder` and `remind_as`; the router's go through `remind_now`, which
  asks `asking.may_begin` first. `Host.heard` is whose messages the router's **run** has
  read: it outlives the turn, which settles with its batch, and `router_ran_out` clears it.
  `projects.reminders` is paged and the control board has none; `ui_projects.with_reminders`
  puts them on the page's own board. `propose_setting` of
  `instructions` stores the text it was written over, and approval is refused when the
  project's instructions moved. `ticket open` with `runs: here` records `kept_here`,
  which `place_for` reads ahead of the project's `workers_on`. Tests:
  `project_notebook_test`, `project_news_host_test`.
- A code routine (protocol-change/161) is a program the owner approved, run on a schedule
  with no model. `client/project_routines` is the list and its rules, held as
  `Host.routines` and folded from `routine`, `routine_approved`, `routine_dropped`,
  `routine_started`, `routine_ended` and `routine_told`. **`Program` is opaque and has no
  update**, so an edit is another routine with an approval of its own. `run_routines`
  runs on the tick and records the start **before** a task opens the session, and
  `routine_told` is recorded **before** the router is woken. An end counts only for the
  newest run (`awaits`), so a session that comes back late changes nothing. `lost` is a run
  that a restart or a full daemon cut short, and does not count towards the five failures.
  `client/routine_script.over` wraps the provider of a session whose `Seat.script` is set. It
  answers only `routine_script.identity`, with one `code_mode` call and then an end, and
  starts only for a message whose trigger origin is `routine_script.source`: a new way into a
  session must not be able to forge that origin. Everything else about the session follows
  from the standing `Routine`: `project_standing.routine_tools` (the ceiling),
  `serve.routine_sandbox` and `routine_network` (the jail), and `serve.session_side_work`,
  which turns off work that would ask a model. Under refused local work it runs at
  `workers_on` instead (protocol-change/172): `project_host.routine_place` and `routine_fits`
  decide, `project_start.run_routine_elsewhere` keeps **one session and one worktree** for
  the routine's life (request key suffix `:elsewhere`, binding `seq` 1),
  `project_remote.renew` brings the tree to the project's commit on `KeptGround`, and
  `routine_script.Write` saves `run.json` before `Call`, from the run's message. The commit
  last sent is noted in `<routine>.sent`; `serve.confinement_of` gives it no network. The
  router's `run_program` uses the same session kind under the routine id `project_program.id`
  (protocol-change/173). `project_program.Desk` is the one seat, held by the actor in memory:
  the next program starts only once the session of the one before has stopped, because a
  session runs the program it was **built** with. **Never give a router a tool named
  `code_mode`**: `tool_placement` sends that name to the session's own workspace, whatever is
  registered under it. Tests: `project_program_test`,
  `project_remote_test`, `project_routines_test`,
  `routine_script_test`, `project_routine_host_test`, `project_jail_test` and
  `project_daemon_test`.
- A lookup (protocol-change/165) is a read-only tool of an MCP server that the owner lets one
  project's router call. `client/project_lookup` holds the rules and does nothing: `read_form` refuses a
  tool with an open argument, `standing` compares a form's digest with the one the project knows, `arguments`
  checks a call and `answer` marks and cuts a reply. `client/project_lookup_tools.offered` makes the
  tools from the servers' listings (`mcp.Server.listed`) and a `Desk`. **A call asks
  `project_host.admit_lookup` before it asks the server**: the actor counts eight in a run and sets
  `Host.heard`, so the run has read somebody else's words whatever comes back. The pins are the
  records `lookup_seen` and `lookup_accepted`, which a compaction keeps, since a form that was forgotten
  would pass for a first one. The actor tells the project table its pins at every start and change
  (`Ports.remember_lookups`), and `project_book.recall_lookups` **is an error for a project that has not
  said**, never an empty list. `serve.refit_lookups` brings the strand's stored tools in line at each open. An actor
  that starts again takes it that the router's run had asked (`rearm_router_clock`), since no record says. Helpers
  have the lookups withheld. Tests: `project_lookup_test`, `project_lookup_host_test`, `project_book_test` and
  `project_daemon_test`, whose server is `test/support/lookup_fixture.escript`.
- A handover (protocol-change/170) publishes one project's tickets through an MCP server's tool, for a
  daemon that holds no key that can push. `project_start.published` picks it by the project's workspace
  and **never falls back to `project_publish.publish`**. `project_publish.take_apart` reads the commit as its
  base, its tree's id and a diff that no setting of the owner's shapes. `client/project_handover.publish` sends
  them, `ask` holds one client for the one call, and `read_answer` refuses a link to another
  repository. Tests: `project_handover_test`.
- The live lane of a verdict asks a scratch judgement session, not the router.
  `client/project_judge_session` opens one in-memory `harness` session per trial with
  the router's pack and resolved model (`serve.routed_identity`) and the one tool
  `tools/project.judge_tools` gives, `route`, whose executor records its items and
  applies nothing. The session is opened and held by a custodian actor that
  `client/project_judge` adopts as a weft managed task's owner, so the wall limit, a
  failed sibling or the project actor stopping all close it. `project_judge.measure`
  runs the trials at a concurrency limit under a wall deadline and cancels the rest
  on the first failure. `project_host` starts a live run in a witnessed weft task,
  answers `projects.verdict` at once, keeps the run in memory (`Host.runs`, the rule
  row's `run` object) and concludes it with `project_verdict.conclude`; a second run
  on a rule that is going is refused, and a run that fails or is cut off records
  nothing. `project_start.Control.judge` builds the judge from the router
  registration's settings. `test/support/scripted_router` scripts the model.
- `peer_mail.Trigger` admits a stored trigger with the trigger origin. The daemon is
  the caller, so no grant is checked; `orchestrator_port.served` answers `False` for
  it, which is what keeps it off the relay (tested in `peer_remote_test`).
- Control: `projects.create|list|board|post|stop|ticket|answer|retry|requeue|publish|set_mode` in
  `daemon/protocol` and `daemon/server` (`project_command`), classified in
  `control_use`. `projects.ticket` is a read. `projects.answer` echoes the
  question's `seq`; `project_host.answer` checks it against the open question
  before it writes the text, and a stale one is `StaleQuestion`, which the control
  command answers `conflict` and the page words as "the question changed". The
  answer's text is stored in the ledger and delivered to the worker (see above).
  The board record gains `opened_ms` (the opening message's arrival time, or null),
  the only source of an age, `check` and `review`, and the board gains `unrouted`.
- `client/daemon/ui_projects` is the owner's home page's feed over the same actors
  (`boards`, `ticket`, `answer`, and `propose` and `create` for making a project
  from the page, judged first by `ui_socket.project_folder`), returning the daemon's JSON for
  `session_view/project_board` to decode; `board_body` is shared with
  `projects.board`. The socket hands it to the owner's operating page alone
  (`ui_socket.home_projects_capability`, repeated by `projects_for`,
  `ticket_read_for` and `answer_for`), and admits a click beneath
  `home.projects_path` for that page only (`ui_socket.home_event`).
  `[project]` is `client/project_settings` (`max_workers`, `token_ceiling`,
  `check`, `setup`, `protected_paths`, `publish`, `queue_limit`, `attention_limit`, and the
  tables `source` and `rule`, read by `client/project_sources`, and `router`,
  `jev_min_probability` and the `agent` catalogue). `[jev]` is not part of it: `client/jev_settings`
  reads it as the daemon's table into `main.Config.jev` (`main.Jev`, the settings and the shared
  client).
- Jev is a shared client (protocol-change/106, "Jev is the daemon's, and it is counted").
  `client/jev` is the one transport to a decision service: Jev's own, or with `[jev] service =
  "local"` one at `127.0.0.1` (`local_with`), whose client holds a port and has no place for a
  key. `jev.service` names it, and the pin, the board and a project's record read it there. The
  transport (`key_from`, `client`, `keyed_by`, `bounded`,
  `evaluate`, `pass`) and knows nothing of routing: its failure type is `jev.Failure` (`NoKey`,
  `Unavailable`, `Invalid`), and `project_jev_judge.why_of` converts it to the ledger's
  `project/jev.Why`. `jev.bounded` is the same client with another per-request bound, clamped to
  `[jev] timeout_ms`'s range, keeping the key, meter and clock. `jev_boot.boot` runs once from
  `main.prepare_startup` and sends nothing: it starts the `client/jev_meter` actor and the
  `client/jev_key` holder and builds the metered client, which asks the holder for the key at each
  use (`broker/internal/call.try_call`, so a dead holder answers no key at once). The holder runs
  the resolver once, at the first ask, in a weft task under a deadline so a crashing resolver is
  "no key" and cannot end the holder, which is linked to the daemon, and the answer is kept until
  restart: the `[secrets]` entry named by
  `[jev] api_key_env`, then the environment, with a command that fails, prints nothing or prints
  only whitespace a warned failed secret (`secrets.store` likewise falls back to the environment
  for a failure, and unlike it Jev refuses whitespace). `jev_boot.demand_of` says whether a feature
  uses Jev (`Idle` or `Wanted([ProjectRouting])`); only `Wanted` asks for the key at startup, so a
  daemon with `router = "model"` runs no `[secrets]` command and sends nothing, and a later
  `projects.verdict` with router `jev` resolves it then. A `[secrets]` table that does not parse
  reaches `boot` as `Error` and is a warned line, never a refusal to start (only a session open
  read it before). No model-list request exists. `jev_meter` counts requests, latency, tokens and
  outcomes from `jev.evaluate` (a request in flight when its task is killed is not counted) and the
  triggers `project_host.fell_back` leaves to the router by reason; `jev.totals` reads it through
  `broker/internal/call.try_call`, so a dead meter ends a read at once, and `Board.jev` carries it
  on page zero of `projects.board` (`null` when unmetered or unanswered). Counts include every
  feature until a `by_feature` field exists.
- The Jev pass (protocol-change/106, "the Jev pass in the daemon") is a section of
  `project_host` over `client/jev`. `jev.evaluate` adds the bearer key at the boundary and
  reports every failure as a `jev.Failure`; `jev.pass` runs a batch one request at a time under a
  45 s bound and stops asking at the first `Unavailable`. With `Policy.router` `JevRouter`, `project_host.offer`
  builds each first-offer candidate's request, runs the pass in a task with `offered_at_ms` set to
  0, commits `AgentChosen` then the routing (or `RoutedIgnore`) per candidate, writes
  `JevFallback` records for what it leaves, and makes the offer row due so its next run hands
  the router what is still offered. `StartRequest.agent` carries the catalogue entry chosen for
  the ticket's origin trigger to `project_start.start_worker`.
- A verdict over Jev (`projects.verdict` with `router` `jev`) is `client/project_jev_judge`: a
  `project_judge.Judge` whose trial asks Jev under one rotation of the ticket order and hands the
  trial to the router's decider when Jev abstains or fails. `project_judge.Decision.trial` carries
  what the trial kept, `Measured.trials` gathers them, and `project_verdict.jev_report` reads them
  through `project/jev_verdict`. `project_host.jev_resolved` announces the Jev pin with the
  reported model before the verdict is concluded. `Board.decisions` is the board's newest routing
  decisions, with who decided.
- The template (protocol-change/106, "The template") is two modules and a section of
  `project_host`. `client/project_template` builds it: `base_commit` from the owner's `HEAD`,
  `cut_template_tree` under `.template.making`, `run_setup` through `worktrees.setup_runner`
  (the check's jail with the network on and the CPU, wall and file-size limits lifted; both
  runners get a `TMPDIR` under `HOME`, made first by `worktrees.prepare_home`), `run_check`
  on the clean base with the network off, `sound_template`, `exclude_untracked` and the
  `swap_template` renames. `client/template_state` is the pure `Standing`
  (`Unmanaged`, `Preparing`, `Ready` with an `Upkeep`, `Broken`) and its moves, with the
  words the board shows. `project_host` holds one `Standing`, rebuilds it on replay from the
  records `TemplateBuilt` and `TemplateFailed`, runs one `template` effect row (key `build`) in a
  weft task, and leaves a `start` row for a new session untouched while `admits` is false, so
  attempts do not count. Compaction keeps the latest of each record
  (`project_retention.select_records`). `projects.retry` with the ticket `setup` is the person's
  retry. `project_host` keeps the latest `CheckRecorded` of each ticket (`checks`, rebuilt on
  replay, with the time) for the ticket's `check` object. `check_failed` classifies the cause
  (`failure_cause`: status 126 or 127, or `command not found` in the output) and tells the worker
  only when the engine's `Rejection.handling` is `WorkerTold`; `failure_note` states whether the same
  check passed on the clean base (`BaseProof`). `start_check` leaves its row untouched while
  `template_state.admits` is false. `projects.recheck` is `project_host.recheck`. `Ports.build_template` is `project_start`'s closure over `project_template.build`,
  and `project_start.seed_for` makes the `Seed` (`Cold` without `setup`, `Warm` with it) that
  `project_repo.clone_from`, `check_tree_from` and `project_start.run_check_from` take. Both
  `project_repo.copy_template` runs (`git-cow copy`, else `cp -RPp`) go through
  `worktrees.run_program` in the sandbox, writable only in the destination's parent, and exit 2 from
  `git-cow` is an error and not a fallback. `install.git_cow` is the lookup ladder.
  `workspace_policy.private_masks` masks `<project>/template` for sessions and checks.
  The test pair is `project_template_test` (real sandbox, a loopback server for the network,
  `git-cow` when installed) and `project_template_host_test` (fake build port).
- Workers on another machine (protocol-change/149): `workers_on` parses to
  `project_place.Place` (`Here | OnExecutor | InPool`). `project_start.start_worker` still cuts the
  assignment's clone here (always `Cold`), creates the session with `project_place.target`, opens it
  and calls `project_remote.put` before any message. `observe_from` calls `project_remote.bring` and
  then the usual intake. The clone's branch stays at the start and `HEAD` is detached at what came
  back, so never move that branch. `project_host` runs both ports in `in_task` for such a session
  (`start_elsewhere`, `observe_elsewhere`; messages `StartSettled`, `HeadSettled`) and asks
  `Ports.place_of` and not the setting. `Env.states` is the daemon's `StateNode`; `start_states`
  makes a real one when the daemon has an executor, and it reads `Config.executors` too, because the
  link registry has no untrusted row until the links start. A session elsewhere is registered
  `SessionOnly` (`project_start.domain_scope`). Tests: `project_remote_test` (real executor
  host) and `project_elsewhere_test` (the actor).
- No project work here (protocol-change/167): `[project] local_work = "refused"` is
  `project_settings.LocalWork` in `Policy`. `project_start.seat` refuses a worker or a routine here,
  `may_run` refuses `runs: here`, `local_refusal` refuses a held check, setup or `here`, `in_force`
  masks held ones, and `new_session` fails such a worker at once. A new way to run a program for a
  project on this machine must ask `Policy.local_work`.
- Settings held per project (protocol-change/106, "settings held per project"): `[project]` is the
  daemon's default and `check`, `setup`, `publish`, `max_workers` and `protected_paths` (and, with no key
  in the file, `github_replies` and `workers_on`) are also
  held in each project's ledger. `client/project_overrides` is pure: `Key`, `Override` (only
  `parse` builds one, through `project_settings.command_text`, `path_patterns`, `publish_word` and
  `worker_count`, the functions the file is checked with), `Overrides`, `Values`, `effective` and
  `source_of`. `project_host` keeps `file_values`, `held`, `changed` and `revision`;
  `keep_record(SettingChanged)` goes through `hold_setting` and `in_force`, which rewrite
  `config.policy`, `config.max_workers` and the engine's `max_workers`, so replay and a write take
  one path. `ChangeSettings` checks the revision, then `publish_refusal` (off to `pull_request`
  needs `publish_to` equal to `ports.remote_url`), then writes one record per key that moves,
  then `retemplate`: a moved `template_digest` makes the template `Preparing` and asks for a build,
  unless one runs (`Host.building`), whose `TemplateSettled(outcome, digest)` is dropped when its digest is
  not the current one. The three wire commands are `project_settings_wire` bodies served by
  `server.project_settings_read`, `project_settings_write` and `project_propose` through
  `project_command_in_words`. `client/project_proposal` is the fixed table: `read` takes regular files
  only (no link, 256 KiB), `propose` is pure, and no proposal is text from a file. `project_template.Request.copier`
  makes the build copy the sealed tree once with `project_repo.probe_copy` before the swap; exit 2 is
  `Failed(Setup)`. A release ships `bin/git-cow` (`scripts/build-git-cow.sh`, pinned commit and hash).
  Tests: `project_settings_host_test` (real actor and ledger, fake build), `project_overrides_test`,
  `project_proposal_test` (fixtures, a symlinked and a huge `Makefile`), `project_template_test`
  (the refused template) and `daemon_server_test` (a member is `forbidden`).
- A relay (protocol-change/156) brings in messages that other people wrote, each under its
  writer's name. `client/project_sources.Relay` is its table, bound to one workspace:
  `project_host.rebuilt` cuts the configuration down with `for_workspace`, so another project's
  relay and rules are never in `config.policy.sources`. `client/project_relay` is pure:
  `authorized` (the owner, or the one member the table names), then `arrival`, which checks the
  names, takes the class from `allow` and `bots` and never makes `Owner`. Ids and threads are
  `r~<source>~<id>`; `is_relayed` is how `delivered_text` knows a body to cut. `relay_now`
  answers a held or retired id as `Repeated` and writes through `take_arrival`.
  With a `checker` in the table (protocol-change/163) `project_host.relay` first gets the check
  from the actor (`RelayCheck`) and runs it in the calling process, never in the actor.
  `client/project_checker.ask` runs the program once (exit 0 `Shown`, 3 `NotShown`, else no
  answer and `Unavailable`). `project_relay.writer` takes only an answer of the table's present
  command, and keeps an unproved writer as `?name`, which `sender_name` refuses everywhere.
  `server.project_relayed` serves `projects.relay` without the owner gate, the only project
  command that does, and answers a member `forbidden` for whatever does not exist.
  The way back (protocol-change/157) is `client/project_relay_outbox`, a pure fold over the
  ledger's lines: `follow` in `moved` makes progress items, `replied` and `settled` in
  `keep_line` make drafts and replies, `confirmed` forgets what a relay stored. `outbox_now`
  serves `projects.relay_outbox` and writes `RelayRead` only when the cursor moved. An id is
  `(line, place)` and a reply gets it when released, never when written, or a cursor passes
  it. A released reply is a `RelayReplySettled` line; `write_relay_reply` appends it with the
  reply when `relay_lets_go`. `held_rows` merges the drafts into the board's `held`.
  The router answers into the room only with a `share` in the table (protocol-change/158).
  `project_relay.answers_to` marks the arrival, and `project/asking` in the engine judges.
  `answer_relayed` writes the words, `RoutedAnswer` and an unread answer's ruling in one
  append, in that order, after `may_be_told` asked the present table again. `settled` makes
  the message's step, `answered` or `declined`, when the ruling is known.
  With `starts` in the table the router's `start` opens threads and hands work over
  (protocol-change/160). `client/project_starts` is the list and its rules, held as
  `Outbox.started`. `start_now` asks `asking.may_begin` and writes `StartWritten`, with the
  ruling in the same append under `allowed`. A held one is ruled on by the key it has in
  `held_rows`, through `RelayReplySettled`, and becomes a `NewThread` item. `outcome_now`
  takes a relay's report (`StartMoved`), which counts only when `moved` goes forward.
  `tell_endings` runs on the tick and records `StartsTold` **before** it wakes the router.
  `expected` marks an answer from the one a start was meant for as addressed, and
  `StartHeard` links the message to the start for its card and first line.
  With `team_size` the router asks for a team in the same way, and `projects.bring_team`
  brings the signed list (protocol-change/166). `client/project_team` is the pure half:
  `asked` judges a list, `next` says the one thing to do, `may_run` whether a member's
  project may have an actor, `sources_for` the one relay it has. `daemon/project_teams` is the
  only writer of `<state>/relay-teams/<id>.json` and does one step per message, so an end is
  read between two of them. `project_start.{make_member, stop_member}` are the steps, and
  **every start of an actor asks `may_run`**: `ensure_running` and `Reach.may_run`. An end of
  an unknown team is written too. A record that can't be read starts nothing.
  Tests: `project_relay_test`, `project_relay_outbox_test`, `project_starts_test` and
  `project_team_test`
  (properties), `project_source_test`
  (real actor and ledger), `project_teams_test` (the process over real files),
  `project_daemon_test` (a member's credential over the socket, and a team from its list to
  its end) and
  the project simulation.
- The GitHub source is four modules and a section of `project_host`.
  `client/project_github` decodes REST answers totally and translates each item
  into the gate's inputs (sender class from the owner's literal lists, an exact
  `@account` token, the first matching rule), drops the agent's own account, and
  derives trigger ids from GitHub's (`gh-i|c|r-<id>`, `gh-ci-<id>`) and threads from
  the issue or pull request number (`model.github_thread`, `gh-<n>`).
  `client/project_poller` is one bounded pass over `gh api` on the REST interface
  (never GraphQL), from a cursor per stream, with `retry-after` and
  `x-ratelimit-*` honoured; `project_watcher` is the schedule and builds the request
  from the engine's tickets. The actor runs the pass in a weft task and takes the
  answer as `PollSettled`: texts and `TriggerArrived` first, cursors (the ledger's
  `scanner_cursor`, keyed `src:<stream>`) only after every trigger was written, then
  conclusions (`Concluded`) and a `SourceNote` record when the words change. A rule
  gets its first mode from the configuration (`configure_rules`, `observe` by
  default), a person's later mode survives restarts, and `projects.set_mode` refuses
  `auto` in words. A reply to a GitHub thread is a `github_reply` effect row held at
  `project_records.never_ms` until the owner rules on it (`project_host.settle_reply`,
  protocol-change/142; the row's time is the whole state; a project whose `github_replies` is
  `allowed` writes it due at once for a person on the allow list, `goes_unread`), then posted by
  `project_poller.post_reply` after a search for its marker comment, one at a time per thread, with `project_github.reply_body` neutering `@`,
  `<`, `>` and `#`. A body is stored whole and delivered cut at
  `project_github.inline_chars` with a pointer (`delivered_text`). The board gains
  `would_have_done` and `sources`.
- Retention. `project/snapshot` writes the engine's state as one document and
  `retire` drops ended tickets and settled triggers older than 30 days
  (`project_retention.retain_ms`) that nothing remaining names. `compact_now` writes a
  `Retention` marker record, builds a `project_retention.Document` (the state, the host
  record lines that still matter, each remaining trigger's arrival entry, and the
  decision kept for each dropped trigger) and calls `project_ledger.compact_before`;
  `boot` starts from the snapshot (`restore_snapshot`) and replays the rest. Daily from
  the tick, or on demand through `project_host.compact`. A dropped trigger's card is
  its decision.
- `client/project_scan` is a worker's commit scanner, modelled on `rulescan`: a
  restartable service subscribed by name through `writer.Routed`, started in
  `serve` only for a session seated as a worker (`Seat.feed`). It pulls the main
  strand with `storage.branch_scan` and sends the project actor each user message
  whose origin is a human principal (`project_host.human_turn`, keyed `h-<entry id>`
  so a repeat records nothing) and the last committed successful `project_report`
  result above its cursor (`replay_report`, dropped when the ticket already holds
  that report). The cursor is `project_ledger.cursor`/`set_cursor`, a checkpoint
  sent after the turns it covers; correctness rests on the entry key and on
  `already_holds`, not on the cursor. The process carries no `telemetry/owner`
  role: a new role is a protocol change.
- Restart and close. `recover_interrupted` runs in `boot`: each assignment that is
  running with a session and has no `Recovered` host record gets one, with a
  `recover` effect row, and `recover_worker` delivers a harness-worded note through
  `admit` under the message id `recovery-<ticket>-<seq>`. The record is what stops a
  second restart from sending another. `stop_worker` ends with `release_tree` for a
  ticket that has an outcome: `Ports.release_worktree` closes the clone with
  `project_repo.release`, which keeps a clone with changes or with refs the host
  repository has not taken in. A kept clone is written as a `TreeKept` host record
  and appears on the ticket card as `kept_worktrees`; a person fetches from the
  ticket's refs in `host.git` and treats the clone as untrusted, because its
  configuration and hooks are the worker's.
- `project_daemon_test` is the daemon-level fixture: a real `root.start` with the
  production session builder, a real catalogue, ledger and Git worktrees, the
  control commands over a socket, and only the model scripted. It found that
  `open_router` re-created the router under a different name than `make_project`
  reserved it with, which the registry refuses as a conflicting request, so no
  project could be created; it now reads the name from the registration. Its
  `a_project_is_described_joined_archived_and_restored_test` drives protocol-change/138
  whole, down to the instructions in a member's first model request.
- Not built in this slice: the host check, pull requests, outbound delivery of
  replies, a Mandate-enforced broker policy.

## Platform JSON byte boundary

Command JSON decoding and existing serialization calls in `protocol` and
`gateway` use `json_codec` (ADR-023). The same ordered core values, exact bytes
and corruption reports reach the existing protocol/budget/authorization paths.
This changes neither frame schemas nor delivery authority.

## Code-mode configuration custody

`async_codemode.seam` captures the base `codemode.Config` once behind
`tools/codemode.CodeMode.submit`. `Run` executes synchronously; `Launch` derives
its custody, deadline and router inside that dispatcher before admission.
`Background` retains only handle interaction and advertises launch support.
The executor's `backgrounded` wrapper forwards `Run` to the existing dispatcher
and sends `Launch` to the owner without retaining another base configuration.
The capture-multiplicity regression lives in `client/codemode_test`.

## Per-session agency limits and shared effects (`protocol-change/113`)

- **Shared per-session provider and hooks holders.** `client/wiring.hold_provider` and `client/wiring.hold_hooks` park the session-invariant provider closure and runtime hook closures in two per-session actors alongside `client/tool_holder`, publishing them under `custody.ToolConfig` in `client/serve`. Steady-state strands no longer retain or copy ~158 KiB of shared `Effects` closures per process.
- **Per-session `AgencyLimits` and raised defaults.** `client/agency.Config` uses `core/agency_limits.DepthCap` (`BoundedDepth` | `UnlimitedDepth`) with shipped defaults `default_fan_out = 100`, `default_session_strands = 256`, `default_depth_cap = 1`, and `max_ancestor_walk = 256`. `client/daemon/protocol`, `client/daemon/domain`, `client/daemon/manager`, `client/daemon/server`, `client/daemon/ui_socket`, and `client/serve.Settings` thread optional `AgencyLimits` through session creation and recovery (persisted in catalogue v21 `catalogue_session_agency`).

## Insight triage slice 0 (offline test)

`client/insight/*` and `dev/insight_slice0.gleam` are the developer script behind
slice 0 of `docs/design-notes/insight-triage.md` (section 8.3): does a cheap
model's order beat newest first at putting the rows the owner would open first
among the top three. It adds no protocol change and no daemon code, and its
only product is a verdict and a recorded run.

- `insight/lane` rebuilds a finished session's lane from the primary strand's
  branch (`transcript.branch_blocks` into `turns.pieces`, with no history
  window bound) and `candidates` keeps the classifier's Insights rows, peer
  messages excluded, each with the lane index of its piece.
- `insight/request` builds the section 3.2 request: eight rows, two-piece
  windows, 600-byte blocks, an 8,192-byte request, the run's last assistant
  message once, no reasoning. Rows are numbered from one; `Request.rows` maps a
  number back to its candidate.
- `insight/answer` parses `<number> <weight> <reason>` lines totally: a bad line,
  weight or control character refuses the whole answer, and a number the request
  did not issue is dropped.
- `insight/score` orders rows by weight with the classifier's order breaking
  ties, scores whether an "open first" row is in the top three, and asks
  `evalstat.paired_verdict` over one task per session. `render` prints the
  minimum detectable effect first.
- `insight/guard` refuses to overwrite a marked sheet and checks, per session,
  that the record, `rows.json` and the sheet's numbers all describe the
  selection's rows in order, so a mark never lands on another row.
- `insight/sheet` writes the label sheet and `rows.json`, and reads the owner's
  checkboxes back; `insight/record` is the replay file for one request and its
  answer.
- The script runs only on copies of the owner's stores
  (`sqlite3 <store> ".backup '<copy>'"`), opens them under a far-future clock so
  a copied writer lease has expired, and never prints a key. Commands: `select`,
  `sheet`, `run <dir> <loom.toml> <role>` and `verdict`, each as
  `gleam run -m insight_slice0 -- <command> <dir>`; `run` replays a session whose
  record already holds the same prompt, so a second run costs nothing.

## Session timeline read (protocol-change/134)

`sessions.timeline` is the brief's sibling: `daemon/timeline_door` takes the same
authority walk and the brief allowance, asks the resident's Agency actor
(`peer_mail.SessionTimeline`), which answers `timeline_read.read`: the newest 2,000
records of main cut by `session_view/timeline`, one page of at most 20 cards, a
cursor, and the open span. The page is `web_view/timeline_feed`.

`sessions.span` (`daemon/timeline_door.read_span`, `peer_mail.SessionSpan`,
`span_read`) scans down from a card's last record for at most the span's length
(under 5,000 records) and answers `span_lines`' lines; it has the timeline read's
authority and the brief's allowance. `timeline_read` offers no card before the
sliding window's first hard boundary.

## Evidence tool names for session insights

`session_view/insight/validate.evidence_tools` lists, as text, the built-in tools
whose results count as evidence for a fact. `session_view` cannot import `tools`,
so `test/insight_evidence_tools_test.gleam` takes each name from the tool's own
value or constant (`job.poll_tool_name` for `job_poll`) and fails when the list
names something that is not a tool, or leaves one out.

`session_view/insight/record.routine_notices` lists, as text, how the notices
that repeat standing configuration begin, and insights leaves them out of what a
model reads. `test/insight_routine_notices_test.gleam` builds a real notice from
`schedule.injection`, `notice.heartbeat_text` and `rules.injection` and fails
when one is not read as an injection, does not begin with a listed opening, or
a listed opening is one no producer writes.

## The feed of tool calls (protocol-change/164)

- `client/tool_feed_settings` reads `[tool_feed]`: `Off`, or `RecordedFor(principal)`. `daemon/main`
  holds it in `Config.tool_feed`. `prepare_startup` opens the journal before the root starts, and a
  daemon that can't open it doesn't start.
- `client/call_feed` is one `weft/actor` for the daemon, over `storage/call_journal` at
  `<state root>/tool-calls.db`. `note` answers once a record is on disk. `read` confirms, deletes
  and pages. It is linked to the startup process and never stops for a fault of the file.
- `client/call_record` is pure and decides what a record holds. `prepared` removes the known
  secrets from the whole text (`session_view/insight/exact`), cuts with `window` at a
  character no key has, and only then uses `field.scrub_text`. The order is the invariant: cut
  first and half a passphrase is left. `fitted` keeps any record within a page.
- `client/call_tap` wraps. `surface` goes around `effects.ToolSurface` in `serve.assemble_in` after
  every hook layer, so a hook added later has to stay inside it. `watch` is
  `codemode.Config.watch`, which `exec_config` puts around the strand's precheck and in
  `SatelliteConfig.settled`. Both record the beginning first and refuse the call if they can't.
- `serve.Settings.tool_feed` is a `call_tap.Source`, set by the daemon's build closure alone. A trial
  session keeps it, with its source's `secret_names`, because it runs with the same credentials.
- `server.tool_calls_read` serves `tools.calls` to the one principal and answers everybody else
  `forbidden`.
- Not recorded: capability calls served on an executor, and calls refused by the router or a
  ceiling.
- Tests: `call_record_test`, `call_feed_test`, `call_tap_test`, `tool_feed_settings_test`, and
  `tool_feed_assembly_test`, which runs an assembled session and a daemon started from a file.
