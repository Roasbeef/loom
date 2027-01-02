# Configuration reference: `loom.toml`

`loom.toml` is the operator's configuration file for Loom. It names the model
endpoints a session may call, routes roles onto them, and sets the limits and
trust decisions an operator owns: which tools may reach the network, which host
paths a jail may read, which credentials the daemon fetches, and how the daemon
admits connections. This page lists every key the file accepts, with its type,
default and allowed values. Where a subsystem needs more than a row to explain,
the row links to the architecture document that does.

Each table's key list is derived from the decoder's own list, and `make
doc-check` fails when a key is missing from this page or documented here without
being accepted (`scripts/config_keys.sh`). A table's section on this page is
therefore complete as far as keys go. Values, defaults and meanings are written
by hand from the decoders, so a mismatch there is a bug in this page to report.

Worked, commented files:

- [`examples/loom.toml`](examples/loom.toml): every table, with the reasoning
  behind each setting.
- [`examples/loom-baseten.toml`](examples/loom-baseten.toml): a single-provider
  catalogue for Baseten-hosted models.
- [`examples/loom-advisor.toml`](examples/loom-advisor.toml): the smallest
  catalogue that pairs a fast main model with an advisor.

## How the file is found

| Launcher | How it picks the file |
| --- | --- |
| `loomd --config <path>` | The path given. The last `--config` wins. With no `--config`, no file is read and the catalogue is one entry built from the `LOOM_*` environment variables (`LOOM_MODEL`, `LOOM_BASE_URL`, `LOOM_CONTEXT_WINDOW`, `LOOM_MAX_OUTPUT_TOKENS`, and the API key variable). |
| `loom --config <path>` | The path given, passed on to the daemon the launcher starts. |
| `loom` with no `--config` | `<state-dir>/loom.toml` when that file exists, where the state directory is `--state-dir` or `~/.loom`. When it does not exist, no file is read. |
| `loom --model-profile <name>` | Selects a `[profiles.<name>]` table of the file for a newly created session. A resumed session keeps the profile it was created with, or the one `/profile` last saved for it. |
| `loom --executor <name> --workspace <registered name>` | Not a file choice: creates new sessions in the workspace registered under that name on that `[executors.<name>]` of the file the daemon loaded. With `--executor`, `--workspace` is a name and not a path. |
| `loom --pool <name> --workspace <registered name>` | The same, but the daemon picks the executor from that `[pools.<name>]` when the session first opens. Exclusive with `--executor`. |
| New-session form on the web home | Offers the file's profiles and its `[models.<name>]` keys (see [Choosing a model for one session](#choosing-a-model-for-one-session)). |

A file given with `--config` replaces the `LOOM_*` environment surface for model
and role configuration entirely. Precedence is command-line flags, then the
file, then the environment, then built-in defaults. The two flags that overlap
with a table are `--read-scope` and `--network`, which override
[`[workspace]`](#workspace) `read_scope` and [`[tools]`](#tools) `network`.

API keys are never written in this file. `api_key_env` names an environment
variable, and the daemon reads it when it dispatches a request. A credential the
host holds without exporting it (a keychain entry, a vault) is fetched by a
[`[secrets]`](#secrets) entry instead.

## How the file is read

**The decoder is strict.** A key it does not know is refused, as is a table it
does not know, a value of the wrong type, a word that is not one of the allowed
values, and a dangling model name in a role chain. The refusal names the file,
the table and the key, and the daemon or session does not start. A typo is an
error instead of a setting that silently does nothing.

**A session reloads by reopening.** A session reads the file when it is built:
when it is created, opened, or resumed, and keeps what it read while it runs. A
daemon session also watches the file it loaded
([protocol-change/092](../protocol-change/092-config-proposals.md)): once an edit
has settled (two reads a second apart agree) and the new text loads under the
session's profile and model, the session reopens as soon as no strand is
running, which rebuilds everything the file configures. A save that does not load
is logged as `config.refused` and changes nothing. The watcher compares what a
session reads, not the bytes: a save that only moves comments or the order of
keys, or that adds, removes or changes an `[executors.<name>]` row or the
`[distribution]` table, does not reopen a session, because a session validates
those tables when it opens and never takes a value from them (the daemon takes
rows through `executors.reload`, or when it starts). `[executor_link]` and
`[executor_listener]` count only by the private key file each names, which a
session masks in its jail, so the first guest `loom vm up` adds, or a table that
names another key, reopens a session once, and a further guest, a moved
certificate or a new listen address does not. A session placed on an executor
keeps what it took from that executor's row when it opened: `trust`,
`attach_within_s`, and the declared platform, enforcement and toolchains. An
`executors.reload` that changes those reaches sessions opened after it, not
sessions already open. A row `loom vm` writes holds only `trust`, which is
always `untrusted`, `address` and `pin`, so rewriting it does not change what a
placed session holds. The reopen closes the session's
attachments (the terminal reattaches, a web page needs a reload) and ends its
background jobs. An agent can suggest an edit with `propose` and `target:
"config"`; the owner approves it in the proposals review, and the approval
writes the file. Eight tables are read once, when the daemon starts, and need a daemon
restart: [`[daemon]`](#daemon), [`[peers]`](#peers) (from protocol-change 077),
[`[distribution]`](#distribution), [`[executors.<name>]`](#executorsname),
[`[pools.<name>]`](#poolsname), [`[workspaces.<name>]`](#workspacesname) and
[`[orchestrators.<name>]`](#orchestratorsname) (from protocol-change 078) and
[`[spawners.<name>]`](#spawnersname) (from protocol-change 084). `[distribution]` also needs the VM booted for it.
The MCP, language-server, rule and schedule tables are trust decisions and
have no flag, no discovery and no reload path; editing the file and reopening the
session is the decision.

**Tables are decoded by separate parsers over one document.** `client/catalog`
checks the top-level table names, so a table that is missing from its list is
refused however well its own parser would have read it. Each table's parser then
checks that table's keys. Failures are worded with the full path of the key, such
as `models.baseten-oss.context_window must be positive`.

**TOML conventions.** Table names that contain a user-chosen part are written
`<name>` below. Durations are in the unit the key's name states. A key that is
documented as optional has the default shown, and omitting the table that holds it
gives every key its default.

## Top-level tables

The top-level keys the decoder accepts are the tables below. A top-level key that
is not in this list is refused.

| Key | Form | Meaning | Reference |
| --- | --- | --- | --- |
| `models` | table of `[models.<name>]` | Provider endpoints. Required. | [`[models.<name>]`](#modelsname) |
| `roles` | table | Which models serve which role. Required, and must route `main`. | [`[roles]`](#roles) |
| `profiles` | table of `[profiles.<name>]` | Named alternatives to `[roles]`. | [`[profiles.<name>]`](#profilesname) |
| `mcp` | table of `[mcp.<name>]` | Stdio and streamable-HTTP MCP servers exposed to code mode. | [`[mcp.<name>]`](#mcpname) |
| `lsp` | table of `[lsp.<name>]` | Language servers behind `cap/lsp` and, when `[tools] lsp_tools = "on"`, the `lsp_*` tools. | [`[lsp.<name>]`](#lspname) |
| `rule` | array of tables, `[[rule]]` | Triggered project rules. | [`[[rule]]`](#rule) |
| `schedule` | array of tables, `[[schedule]]` | Operator-written scheduled heartbeats. | [`[[schedule]]`](#schedule) |
| `schedules` | table | Whether the model may create schedules. | [`[schedules]`](#schedules) |
| `workspace` | table | Read scope, extra mounts and Go caches for jails. | [`[workspace]`](#workspace) |
| `tools` | table | Network and environment of jailed tool shells. | [`[tools]`](#tools) |
| `secrets` | table | Host commands that supply named credentials. | [`[secrets]`](#secrets) |
| `daemon` | table | The listener address, connection limits and the web view. | [`[daemon]`](#daemon) |
| `advisor` | table | What the advisor strand may read and how often it is fed. | [`[advisor]`](#advisor) |
| `memory` | table | What memory each run starts with. | [`[memory]`](#memory) |
| `jobs` | table | Background job wall ceiling and idle heartbeat. | [`[jobs]`](#jobs) |
| `persistent` | table | Optional time and token limits per persistent run. | [`[persistent]`](#persistent) |
| `retry` | table | Provider retry ladder. | [`[retry]`](#retry) |
| `peers` | table | Default peer links (from protocol-change 077). | [`[peers]`](#peers) |
| `project` | table with arrays of `[[project.source]]`, `[[project.rule]]`, `[[project.agent]]`, `[[project.lookup]]` and `[[project.handover]]` | Worker limits, finished-work policy, event sources and who routes a project and what its router may ask (from protocol-change 106). | [`[project]`](#project) |
| `jev` | table | How the daemon reaches the decision service that can route project messages first: Jev's own, or one on this machine (from protocol-changes 106 and 139). | [`[jev]`](#jev) |
| `insights` | table | Whether the daemon is in development mode for the Insights feed (from protocol-change 135). | [`[insights]`](#insights) |
| `tool_feed` | table | Who reads the record of every tool call (from protocol-change 164). | [`[tool_feed]`](#tool_feed) |
| `distribution` | table and array of `[[distribution.peers]]` | Trusted TLS Erlang distribution (from protocol-change 078). | [`[distribution]`](#distribution) |
| `executors` | table of `[executors.<name>]` | Machines a session's workspace may be registered on (from protocol-change 078). | [`[executors.<name>]`](#executorsname) |
| `executor_link` | table | This orchestrator's certificate for the link to untrusted executors (from protocol-change 109). | [`[executor_link]`](#executor_link) |
| `executor_listener` | table | The listener of an untrusted executor (from protocol-change 109). | [`[executor_listener]`](#executor_listener) |
| `pools` | table of `[pools.<name>]` | Named groups of executors a session may be placed on without naming one (from protocol-change 078). | [`[pools.<name>]`](#poolsname) |
| `workspaces` | table of `[workspaces.<name>]` | Checkouts this machine serves to orchestrators (from protocol-change 078). | [`[workspaces.<name>]`](#workspacesname) |
| `orchestrators` | table of `[orchestrators.<name>]` | Other orchestrators this daemon asks who owns a session it does not know (from protocol-change 078). | [`[orchestrators.<name>]`](#orchestratorsname) |
| `directory` | table | Membership of the session directory's Khepri cluster (from protocol-change 083). | [`[directory]`](#directory) |
| `spawners` | table of `[spawners.<name>]` | Other orchestrators that may start subagents on this one, and on what terms (from protocol-change 084). | [`[spawners.<name>]`](#spawnersname) |

## `[models.<name>]`

One table per provider endpoint. `<name>` is any TOML key. It is the handle the
rest of the file and the clients use: roles and profiles name entries by it, the
`/model` picker switches a strand by it, and it becomes the provider half of the
`{provider, model_id}` identity that strands store durably. Choose a name once
and keep it. Entries are sorted by name when read, so file order has no meaning.

A `headers` key is refused with its own message: credentials come from the
selected adapter's authentication boundary. See
[models](architecture/models.md) for the gateway, dialects and fallback.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `dialect` | string | required | `anthropic`, `openai`, `gemini`, `openai-responses`, `codex-subscription`, `claude-agent` | The wire adapter. `openai` is any OpenAI-compatible chat-completions endpoint. `codex-subscription` uses native Sign in with ChatGPT and the public Responses API. `claude-agent` runs a signed-in [Claude agent program](architecture/claude-agent.md) on the daemon's machine. |
| `command` | array of strings | required for `claude-agent`, refused otherwise | non-empty | The agent program and its arguments, as an argv and never a shell string. It runs outside the jail, as the daemon's user. |
| `auth` | string | required for Responses and subscription, refused otherwise | `api-key` for `openai-responses`; `codex` for `codex-subscription` | The authentication mode. Platform API billing and ChatGPT plan usage are separate arrangements. |
| `base_url` | string | the dialect's default; forbidden for `codex-subscription` and `claude-agent` | a URL | The endpoint root. A trailing slash is dropped. Defaults: `https://api.anthropic.com` for `anthropic`, `https://api.openai.com/v1` for `openai` and `openai-responses`, `https://generativelanguage.googleapis.com/v1beta` for `gemini`. |
| `api_key_env` | string | required for API-key dialects; forbidden for `codex-subscription` | an environment variable name | The variable holding the API key, read at dispatch. For `claude-agent` it holds a plan's login token or an API key. A missing key does not stop the daemon; the request fails in-band. |
| `model_id` | string | required | non-empty | The identifier the provider expects in the request body, verbatim. |
| `context_window` | integer | required | positive | Tokens of context the model accepts. Drives overflow detection, so use the provider's figure. |
| `max_output_tokens` | integer | required | positive | The default per-turn output ceiling. |
| `thinking` | string | `off` | `off`, `low`, `medium`, `high`, `xhigh`, `max`, `persistent`, `unsupported` | `persistent` enables [long-running work](architecture/models.md#persistent-effort) on `gpt-6.3-astra` with OpenAI Responses or Codex subscription. `unsupported` is a synonym for `off` for models with no reasoning mode; neither sends a reasoning field. |
| `vision` | boolean | the known model default | `true`, `false` | Whether the endpoint reads image blocks. The default is `false` for `GLM-5.3` (`zai-org/GLM-5.3`) and `true` for every other model id, including `GLM-5.3-Flash`. An image-bearing run on a text-only entry uses the `vision` role or is refused. |
| `max_images` | integer | `8` | positive | The most image blocks in one provider request, history included. The oldest historical images become placeholders to fit; stored images are never deleted. Each fallback entry uses its own limit. |
| `pricing` | table | unpriced | see below | Turns the usage ledger's cost columns from zeros into amounts. |
| `service_tier` | string | omitted, provider default | `fast`, `default`; Responses dialects only | Requests Fast mode or standard processing for this model entry. Fast mode can consume more subscription allowance or incur higher API charges; eligibility and the served tier are provider-controlled. |
| `cyber_access` | string | omitted, provider default | `standard`, `daybreak_blue`, `daybreak_red`; Responses dialects only | Selects `access_programs.cyber` for Responses requests, subscription and API-key alike. Leave it out of a `codex-subscription` entry: the endpoint then applies the account's own program, and has answered an explicit `daybreak_blue` with `standard` (`docs/codex-subscription.md`). Approval remains remote. |
| `profile` | string | required for `codex-subscription`, forbidden otherwise | 1–64 ASCII letters, digits, `_` or `-`, starting with a letter or digit | A native credential profile created by `loomd codex login --profile NAME`. Several entries can share it. This is separate from the named role profiles below. |

## `[models.<name>.pricing]`

Optional. Every rate is US dollars per million tokens, the unit providers
publish. `input` and `output` are required once the table exists. The two cache
rates default to `input`, which can only over-report spend. A model without a
pricing table is unpriced and its usage records keep a zero cost. Pricing is
applied once, in the gateway ([models](architecture/models.md)). For subscription
entries, these are API reference estimates, not ChatGPT plan credits or account
charges. Missing usage or prices retain unknown or partial coverage.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `input` | number | required | zero or more | Dollars per million uncached prompt tokens. |
| `output` | number | required | zero or more | Dollars per million output tokens. |
| `cache_read` | number | `input` | zero or more | Dollars per million prompt tokens read from the provider's cache. |
| `cache_write` | number | `input` | zero or more | Dollars per million prompt tokens written to the provider's cache. |

## `[roles]`

Required. Routes each role to an ordered fallback chain of `[models]` names. Each
value is a non-empty array of model names, best first. A later name is used when
an attempt on the earlier one fails with a retryable error (a rate limit, a
transport failure), never after a settled response. The walk happens inside one
attempt, so it costs no retry from the harness's own retry ladder, and the first
name is always tried first. Every name must be defined in `[models]`.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `main` | array of strings | required | model names | The model a session runs on. The first name is the identity new strands start with. |
| `subagent` | array of strings | unrouted | model names | Strands an agent spawns. A spawned child with no route inherits its parent's model. |
| `plan` | array of strings | unrouted | model names | Reserved. It is parsed and validated and has no caller yet. |
| `summarize` | array of strings | unrouted | model names | Structural summaries, the glance loop and the questions a program asks with `cap/infer`, which uses `main` when it is unrouted. Unrouted, summaries use `main`, and the glance tries `subagent` and then `main`. A cheap entry here controls what those cost. |
| `vision` | array of strings | unrouted | model names, each reading images | Image-bearing requests whose strand model is text-only. An entry that declares `vision = false` is refused. |
| `advisor` | array of strings | unrouted | model names | The advisor strand. With no `advisor` route there is no advisor. See [advisor](architecture/advisor.md). |
| `router` | array of strings | unrouted | model names | A project's router session. Unrouted, it routes on `subagent` and then `main`. See [project mode](design-notes/project-mode.md). |

## `[profiles.<name>]`

Optional. A profile is a named alternative to `[roles]`, so one daemon and one
file serve several model sets. `<name>` is a lowercase letter followed by
lowercase letters, digits, `_` or `-`, at most 32 characters. A session picks one
when it is created (`loom --model-profile <name>`, or the new-session form on the
web) and keeps it when resumed. Every profile is validated when the file is read,
so a typo in a profile nobody has selected still refuses the file.

A profile is also the unit for starting a session narrow and widening it on
purpose: it may carry a [`sandbox`](#profilesnamesandbox) preset, the `tools`
the session may hold and an [`approval_ceiling`](#profilesnameapproval_ceiling).
`default` is reserved: it is the word `/profile default` uses for the `[roles]`
table, so a `[profiles.default]` table is refused.

A live session changes its profile with `/profile <name>`, or `/model-profile
<name>`, in the terminal and on the web page. `/profile default` returns it to
`[roles]`, and `/profile` alone shows the current profile and the names the file
defines. A switch saves the name with the session and restarts the session so
that every role, including the subagent, summarizer and advisor routes, is built
from the new profile; it is refused while any strand is running. A strand that
holds the old profile's model for `main`, `subagent` or `advisor` moves to the
new profile's. A strand whose model was chosen with `/model` keeps it. Only the
session owner may switch
([protocol-change/082](../protocol-change/082-session-profile-switch.md)).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `roles` | table | required | see below | The roles this profile replaces. It must name at least one. |
| `sandbox` | table | none (the file's own values) | a [`[profiles.<name>.sandbox]`](#profilesnamesandbox) table | The sandbox a session on this profile starts in. Each key present replaces the file-level value of the same name; each key absent inherits it. It reaches the sessions composed on this machine. |
| `tools` | array of strings | none (no ceiling) | tool names, no duplicates | The most tools a session on this profile may hold active. It starts with exactly these tools, every later open narrows the strands the session already holds to them, and an `active_tools` change may not name a tool outside the list. A name this host does not offer refuses the session at open, naming the tool. |
| `approval_ceiling` | table | none (no ceiling) | a table with the keys of [`[profiles.<name>.approval_ceiling]`](#profilesnameapproval_ceiling) | What an operator may approve when a call on this session is refused. With no table every approval of a shown request is decided as it always was. |

## `[profiles.<name>.roles]`

Takes the same role keys as `[roles]`, with the same value form. A role the table
names replaces the default chain whole. A role it omits keeps the default chain.
`main` need not appear, since the default routes it.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `main` | array of strings | the `[roles]` chain | model names | Replacement chain for `main`. |
| `subagent` | array of strings | the `[roles]` chain | model names | Replacement chain for `subagent`. |
| `plan` | array of strings | the `[roles]` chain | model names | Replacement chain for `plan`. |
| `summarize` | array of strings | the `[roles]` chain | model names | Replacement chain for `summarize`. |
| `vision` | array of strings | the `[roles]` chain | model names, each reading images | Replacement chain for `vision`. |
| `advisor` | array of strings | the `[roles]` chain | model names | Replacement chain for `advisor`. |
| `router` | array of strings | the `[roles]` chain | model names | Replacement chain for `router`. |

## `[profiles.<name>.sandbox]`

Optional, inside a `[profiles.<name>]` table. A profile is also how an operator
starts a session narrow and widens it one key at a time: the session is created
with the profile, and each key here replaces the file-level value of the same
name for that session. A key that is absent inherits the file's value, so a
profile may change the network and leave reads and mounts alone. A `/profile`
switch restarts the session, so switching to a wider profile is how a session is
widened; an edit to this table reopens it on the new values.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `read_scope` | string | the `[workspace]` value (`host`) | `host`, `workspace` | Replaces `[workspace] read_scope` for a session on this profile. |
| `network` | string | the `[tools]` value (`full`) | `off`, `proxy`, `full` | Replaces `[tools] network`. `proxy`, with its host lists below, lets a profile name a narrower egress than the file's; with neither list it admits nothing, exactly as in `[tools]`. |
| `allow` | array of strings | none | host globs, only with `network = "proxy"` | Hosts the session's proxy-postured shells may reach, in the `[tools] allow` vocabulary. Refused beside `off` or `full`. |
| `deny` | array of strings | none | host globs, only with `network = "proxy"` | Hosts they may not reach, carved out of `allow`, as in `[tools] deny`. |
| `disabled` | array of strings | none | non-empty tool names, no duplicates | Built-in tools deactivated for a session on this profile, in addition to `LOOM_DISABLE_TOOLS` and `[tools] disabled`. |
| `mounts` | array of tables | none | `{ path = "/abs", access = "ro" or "rw" }` | Host regions bound into the session's jails, in addition to `[workspace] mounts`. A path that table also names, or that appears twice here, refuses the session at open. |

A daemon flag outranks the profile for the two values that have one:
`--read-scope` and `--network` replace the profile's key, as they replace the
file's. A `proxy` flag names a posture and no hosts, so over a profile that
already named a proxy it keeps that profile's `allow` and `deny` lists; a
plain `off` or `full` flag drops the profile's `network` whole. The preset is applied where a session is composed on this machine. A
session placed on a registered executor is composed there from the file's
tables, so a profile's `read_scope`, `network`, `disabled` and `mounts` do not
reach it yet; its two ceilings below do, because they are held by the session's
gateway here. A project's router and workers take their sandbox from the
project's mandate, and a profile chosen for them changes their models alone.

## `[profiles.<name>.approval_ceiling]`

Optional, inside a `[profiles.<name>]` table, with the keys of
[`[spawners.<name>.approval_ceiling]`](#spawnersnameapproval_ceiling) and the
same decoder. It bounds what an operator attached to a session on this profile
may approve when a call is refused.

Without the table, a refused call is shown to the operator and any approval of
it is committed, as it always was. With it, the request is still shown and may
be approved or denied. A grant whose path is a symlink, or is not its own
canonical path on the machine, is never inside the ceiling, whatever its text.
An approval naming a grant outside the ceiling is refused with `bad_request` and
a message that names the profile, and the record stays pending; an approval
inside it is committed and honoured for the call or for the session, as the
operator chose. Denying is never bounded.

The record sent on the wire carries the part of the request the ceiling admits,
`admitted`, as a child's record carries the spawner's part. A page deciding a
request filed from another orchestrator reads that field and offers only the
admitted grants. The terminal and the web view draw a local request from the
stored record and do not read it: they offer what the card asked for, a local
approval sends that, and the gateway refuses anything outside the ceiling. A
decision from a spawner's operator, or from the page that started a relayed
session, is held to this ceiling as well as to the spawner's own: a grant has to
be inside both.

The ceiling is read at every open and bounds every approval decided after that. A
session approval remembered under a wider table is not withdrawn when the table is
narrowed; a spawner's ceiling does withdraw those (`withdraw_outside_the_ceiling`),
and the profile's does not yet.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `writable_roots` | array of strings | none | absolute paths with no `..` or `.` segment | A writable root may be granted if it is one of these paths or under one. |
| `readable_roots` | array of strings | none | absolute paths with no `..` or `.` segment | A readable root may be granted under one of these paths, or under a writable one. |
| `network` | string or array of strings | none | `"any"`, or `host:port` entries | `"any"` admits unrestricted network. A list admits a proxy grant whose every entry is in it. |
| `env` | array of strings | none | environment variable names | These variables may be added to the allowlist. |
| `limits` | table | none | any of `cpu_s`, `wall_s`, `mem_bytes`, `pids`, `fsize_bytes`, `output_bytes`, each a positive integer | A limit may be raised up to the value listed. Unlimited (`0`) is never admitted. |
| `scratch` | array of strings | none | `"tmpfs"`, or absolute paths | The scratch choices that may be granted. |

### Choosing a model for one session

The web home's new-session forms and the `sessions.create` control command can
pin a session's `main` role to one `[models.<name>]` entry, with or without a
profile. The `main` chain becomes that one entry, so it has no fallbacks, and
every other role keeps the chain `[roles]` or the chosen profile gives it. A
profile and a model compose: the profile's roles are applied first and `main` is
pinned afterwards. The session stores the key and resolves it again at every
open, so renaming or removing the entry makes the session unopenable until it is
restored. The web form offers a key of at most 64 bytes; a longer `<name>` is
valid in the file and cannot be chosen this way. Only the key is given to the
web page.

## `[mcp.<name>]`

Optional, one table per MCP server (either a locally-spawned stdio server with
`command` or a remote streamable-HTTP server with `url`). `<name>` becomes the
`cap/mcp/<name>` module that code-mode programs import, so it is a single
lowercase-ASCII identifier segment (`[a-z][a-z0-9_]*`), is not `internal`, and
is a name that module-name mangling leaves unchanged. Adding a server is an
operator trust decision. See [mcp](architecture/mcp.md) and
[code mode](architecture/code-mode.md).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `command` | array of strings | required unless `url` is set | non-empty, each element non-empty | The stdio server's argv, executable first. Never a shell string. Exclusive with `url`. |
| `url` | string | required unless `command` is set | absolute `http://` or `https://` URL without userinfo or fragment | The remote streamable-HTTP MCP endpoint (`https://` or loopback `http://` when `auth = "oauth"`). Exclusive with `command`. |
| `auth` | string | `"none"` when `api_key_env` is absent, `"bearer"` when `api_key_env` is set; `url` servers only | `"none"`, `"bearer"`, `"macaroon"`, `"oauth"` | How outbound HTTP requests authenticate: `"none"` sends no header, `"bearer"` sends `Authorization: Bearer <secret>` from `api_key_env`, `"macaroon"` sends `Authorization: Macaroon <secret>` from `api_key_env`, and `"oauth"` uses the OAuth 2.1 grant authorized by `loomd mcp login <name>`. |
| `api_key_env` | string | required for `auth = "bearer"` or `"macaroon"`, forbidden for `"none"` and `"oauth"` | an environment variable name | For `command`, injected into the child's environment under the same name; for `url`, resolved from the session's secret store into the `Authorization` header. |
| `client_id` | string | Dynamic Client Registration (RFC 7591) | 1–256 bytes without control characters; `auth = "oauth"` only | Optional pre-registered OAuth 2.1 client identifier for `loomd mcp login <name>`. |
| `runs_on` | string | `"orchestrator"` | `"orchestrator"`, `"executor"` | Where the server runs for a session whose workspace is on an executor. `"orchestrator"` connects here with the credentials this machine holds, and a program on the executor reaches it through the owner port. `"executor"` names a server the executor connects to from its own `[mcp.<name>]` table; this table is then used only by local sessions. A local session ignores the key and starts every server here. |

A session whose workspace is on an executor reports, at attach, how each
server it expects the executor to run fared: the orchestrator logs `mcp.ready`
or `mcp.unavailable` with `placement: executor`, and an executor with no table
for the name refuses it with a reason that says so. An executor's own
`[mcp.<name>]` table is read the same way, and `runs_on` means nothing there,
since a server in the executor's file can only run on the executor. See
[distributed](architecture/distributed.md#background-code-mode-and-mcp-on-a-remote-session).

## `[lsp.<name>]`

Optional, one table per language server. Language servers are configured, never
discovered: with no `[lsp]` table there are no `lsp_*` tools, whatever
`[tools] lsp_tools` says, and nothing is
spawned. A table is a language profile
([ADR-016](adr/016-language-profiles.md)): an installed extension may ship the
same table, one decoder reads both, and a table in this file with the same name
replaces an installed profile whole. `<name>` follows the `[mcp.<name>]` rule.
Each server runs jailed and rooted at the nearest ancestor of a file that holds
one of its `root_markers`, and the table is the whole of what that jail grants
beyond the project. See [lsp](architecture/lsp.md).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `command` | array of strings | required | non-empty argv | The server's argv. An array, never a shell string. |
| `extensions` | array of strings | required | each with a leading dot | The file extensions the server answers for, compared case-insensitively. One extension has exactly one owning server. |
| `root_markers` | array of strings | required | bare file names | Names that mark a project root. |
| `project` | string | `read-only` | `read-only`, `writable` | Whether the server may write the project. `gleam lsp` writes `manifest.toml` and `build/`, so it needs `writable`. |
| `readable` | array of strings | none | absolute, `~/<path>`, or `<cache>/<path>` | Extra roots the server may read. Relative paths, `..` and a bare `~/` or `<cache>/` are refused. |
| `writable` | array of strings | none | absolute, `~/<path>`, or `<cache>/<path>` | Extra roots the server may write. Same rules as `readable`. |
| `env` | array of strings | none | names matching `[A-Z_][A-Z0-9_]*` | Variable names passed through from the daemon's environment. `PATH`, `HOME`, `TMPDIR`, `LOOM_SCRATCH_DIR`, `GIT_CONFIG_GLOBAL` and the Git author names `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME` and `GIT_COMMITTER_EMAIL` are refused. |
| `cache_env` | table | none | variable name to relative directory | Private caches: each variable is set to `<cache>/loom/lsp/<server>/<dir>`, a directory Loom creates and grants writable. The directory has no `.` or `..` component and is not inside another entry's. A name may not also be in `env`. |
| `language_id` | string | the first extension without its dot | `[a-z0-9][a-z0-9+._-]*`, at most 40 characters | The `languageId` documents are opened with. |
| `qualifier_separators` | array of strings | `["."]` | non-empty strings, never `/` | What a qualified symbol is split on, such as `["::"]` for Rust. The longest listed is tried first. |
| `module_case` | string | `as-written` | `as-written`, `snake` | How a qualifier is compared with file and directory names. `snake` maps CamelCase segments first. |
| `hint` | string | none | one line, at most 200 bytes | Appended to the `lsp_definition` tool description when `[tools] lsp_tools = "on"`, and to the code-mode `cap/lsp` guidance, so the model reads it on every request. |
| `prepare` | string | none | `gleam-dependencies` | The operator approves networking for one finite dependency-preparation call while the server stays offline. Requires a command of the form `[<gleam>, "lsp"]`, `project = "writable"`, and `cache_env.XDG_CACHE_HOME`. |

## `[[rule]]`

Optional, one table per rule. A rule is a paragraph of standing instruction that
costs the model's context nothing until something the model itself says trips a
trigger. Then the harness injects the body once into the run in flight, fenced and
attributed. A rule fires at most once per strand per session, and the record is
durable. At most 64 rules. There is no flag or live reload. See
[automation](architecture/automation.md).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `name` | string | required | at most 64 characters, no `/`, quote or newline, unique | The rule's identity, and a key segment of its durable fired mark. |
| `triggers` | array of strings | required | 1 to 32 entries, each non-empty and at most 256 characters | Literal, case-sensitive substrings, not patterns. Any one fires the rule. Matched against settled assistant text only, not thinking, tool arguments or prompts. |
| `body` | string | required | non-empty, at most 8192 characters | The text injected when the rule fires. |

## `[[schedule]]`

Optional, one table per operator-written heartbeat. A schedule fires on a clock
rather than on something the model said. Each table sets exactly one of `every`,
`cron` or `at`. At most 16 tables. Every time is UTC unless `utc_offset` says
otherwise, and an offset is not a timezone: it does not follow daylight saving. A
recurring schedule always expires, on whichever of `max_fires` and
`expires_after_s` comes first. Fires are durable and exactly-once, and a window
missed while the server was down coalesces to at most one late fire. See
[automation](architecture/automation.md).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `name` | string | required | at most 64 characters, no `/`, quote or newline, unique | The schedule's identity and a key segment of its durable fired mark. |
| `target` | string | `main` | a strand address, at most 64 characters | The strand the text is injected onto. A schedule on a subagent strand ends when that subagent's work does. |
| `every` | string | one timing key required | a whole number of seconds and a literal `s`, from `60s` to `604800s` | A fixed interval on a grid aligned to the epoch. |
| `cron` | string | one timing key required | five fields: minute, hour, day of month, month, day of week | A calendar expression. Fields take `*`, numbers, ranges, steps and lists. No seconds field, no month or day names, no `L`, `W`, `?` or `#`. When both day fields are restricted they are ORed. |
| `at` | string | one timing key required | an RFC 3339 UTC timestamp | A one-shot. Refuses `max_fires`, `expires_after_s` and `utc_offset`. |
| `utc_offset` | string | `+00:00` | `[+-]HH:MM` from `-14:00` to `+14:00`, only beside `cron` | A fixed offset for the cron fields. |
| `max_fires` | integer | `1000` | 1 to 1000, recurring schedules only | The most fires before the schedule ends. |
| `expires_after_s` | integer | `604800` | 1 to 604800, recurring schedules only | Seconds from when a running server first loads the schedule until it ends, whether or not it fired. |
| `wake` | boolean | `false` | `true`, `false` | With `false` the schedule steers a run already open and holds while the strand is idle. With `true` it may start a run on an idle strand. |
| `body` | string | required | non-empty, at most 8192 characters | The text injected on each fire. |

## `[schedules]`

Optional. The policy for schedules the model creates with `schedule_create`,
`schedule_list` and `schedule_cancel`. The tables written under
[`[[schedule]]`](#schedule) are the operator's alone: a model cannot edit, list or
cancel one. A model-created schedule is held to every limit above, can fire only
onto the strand that created it or a strand that strand spawned, and one session
holds at most 16 of them.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `model_created` | string | `steer` | `off`, `steer`, `wake` | `off` registers no schedule tool. `steer` lets the model create schedules that only steer an open run. `wake` additionally lets one start a run on an idle strand, so a model can keep a session alive for as long as the server is up. |

## `[workspace]`

Optional. Selects what a jailed tool or language server may read, which extra host
regions it may mount, and how the workspace's private Go caches are bounded and
seeded. The defaults are a development posture: host files are readable, writes
stay in the workspace and writable mounts, and the daemon's protected paths stay
masked. `loomd --read-scope workspace` overrides `read_scope`. See
[effects](architecture/effects.md) (the jail and the Go caches).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `read_scope` | string | `host` | `host`, `workspace` | `host` makes installed tools and host files readable except protected paths. `workspace` allows only the workspace, the system runtime and explicit mounts. |
| `mounts` | array of tables | none | see [`[workspace] mounts`](#workspace-mounts) | Extra host regions the jails may reach. May be written as inline tables or as `[[workspace.mounts]]`. A path may appear once. |
| `go_cache_limit_mib` | integer | `10240` | positive | The size in MiB above which a starting session retires the workspace's private Go build cache. |
| `go_module_mirror` | string | none | an absolute path without `.` or `..` segments, using letters, digits and `. _ - + @ ~ /`; not the root | The operator's Go module cache (the directory that holds `cache/download`, `go env GOMODCACHE`), offered read-only as a module proxy so modules are not downloaded again. Whether it exists and clears the workspace and masked paths is judged at session boot. |

## `[workspace] mounts`

Each element of `mounts` is a table with these keys. A mount is the escape hatch
for regions that no manifest describes. The toolchain, sibling path dependencies
and per-user caches are derived and need no entry.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `path` | string | required | an absolute path | The host path to bind. A path that overlaps a protected region is refused when the session policy is composed. |
| `access` | string | required | `ro`, `rw` | Read-only or read-write. |

## `[tools]`

Optional. What the session's jailed shell may reach and carry in its environment.
Every name here is a variable name, and values are read from the daemon's own
environment at boot, the same discipline as `api_key_env`. A name the host has not
set is skipped with one warning line, not a boot failure. `PATH`, `HOME`, `TMPDIR`,
`LOOM_SCRATCH_DIR`, `GIT_CONFIG_GLOBAL` and the four Git author names
(`GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME`,
`GIT_COMMITTER_EMAIL`) are server-owned and refused in `env` and in
`[tools.set]`. The author names are set only on an executor whose session owner
sent an identity, and they are refused everywhere so that a table does not start
failing on a machine that has one to pin. A name may be in `env` or `[tools.set]`, not both.
`loomd --network` overrides `network`; a flag's `proxy` keeps the host lists the
file's `[tools]` table set, since a flag carries none. See
[effects](architecture/effects.md#the-shell-tools-the-operators-tools-table).

`[tools.set]` is a subtable whose keys are variable names and whose values are
literal strings, for pointing a tool at configuration outside the workspace, for
example `GH_CONFIG_DIR = "/home/me/.config/gh"`. Its keys are free, so it has no
fixed key list.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `network` | string | `full` | `off`, `proxy`, `full` | `full` gives every jailed shell unrestricted egress, which `gh`, `git fetch` and `curl` need. `off` disables shell egress. `proxy` lets egress out only through the helper's per-execution proxy, to the hosts `allow` names and not the hosts `deny` names, while direct sockets stay blocked; on its own, with neither list, it admits nothing. Native search is always offline. |
| `allow` | array of strings | none | host globs, only with `network = "proxy"` | Hosts a proxy-postured shell may reach: a bare lowercase hostname, `*.domain.tld`, or `*` for any host. Refused with another posture, a scheme, a port, a path, an uppercase letter, or a wildcard over a whole top-level domain. |
| `deny` | array of strings | none | host globs, only with `network = "proxy"` | Hosts a proxy-postured shell may not reach, in the same vocabulary, carved out of `allow`. With `allow = ["*"]` the posture is default-allow with exceptions. |
| `env` | array of strings | none | non-empty variable names, no duplicates | Host variables passed into every jailed tool shell. |
| `set` | table | none | variable name to string | Literal variables set in every jailed tool shell. |
| `path` | array of strings | none | absolute directories, no duplicates | Appended to the shell's `PATH` after the server's own entries, which stay in front. |
| `lsp_tools` | string | `off` | `off`, `on` | `on` registers five top-level language-server tools for a host whose agents call tools directly rather than through code mode: `lsp_definition`, `lsp_references`, `lsp_hover`, `lsp_symbols` (a file's outline) and `lsp_diagnostics`. Each takes `symbol`, optionally narrowed by `path` and the 1-based `line` `fs_read` prints, except `lsp_symbols` (`path`) and `lsp_diagnostics` (optional `path`). They ask the session's one language-server door, so they exist only with a configured `[lsp.<name>]` server, and a file no server owns answers "language server unavailable". Their answers are bounded and say when they cut. `off` leaves the tool array unchanged. See [lsp](architecture/lsp.md#the-opt-in-query-tools). |
| `disabled` | array of strings | none | non-empty tool names, no duplicates, no whitespace | Built-in tools this file deactivates for every session that loads it, so an extension may register a tool of the same name. The names add to those in `LOOM_DISABLE_TOOLS`, which is read first. Naming a tool this host does not build is not an error. `run_program` is a project router's tool for running programs of its own (protocol-change 173). A profile may add more with [`[profiles.<name>.sandbox] disabled`](#profilesnamesandbox). It is not a capability control: dropping `fs_edit` removes the tool, and `code_mode` programs still edit files through `cap/fs`. |

## `[secrets]`

Optional. A `[secrets]` entry says how to obtain a credential the host holds but
does not export. Each key is the variable name that the rest of the file already
mentions (an `api_key_env`, an MCP server's `api_key_env`, a name in `[tools]
env`), and each value is a table with one key.

```toml
[secrets]
GH_TOKEN = { command = ["gh", "auth", "token"] }
```

The command runs on the host, outside every jail, as the operator, with the
daemon's environment. Its standard output less one trailing newline is the value.
A command that exits 0 with no output resolves nothing, and the name stays unset.
The value lives in the daemon's memory only and takes precedence over an
environment variable of the same name. Entries run afresh each time a session is
created or opened, one after another, each bounded by ten seconds. A failure or
timeout is one warning line naming the variable and never refuses the session. See
[effects](architecture/effects.md#secrets).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `command` | array of strings | required | non-empty, each argument non-empty | The argv of the command that prints the value. Never a shell line. |

## `[daemon]`

Optional. The listener address, connection limits and the web view belong to
the daemon, not to a session. The daemon reads the table once at startup from the last `--config`
file, and a running daemon never rereads it. The two limits reserve potential
payload capacity. They do not allocate memory in advance and do not bound total
RSS. See [daemon](architecture/daemon.md).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `bind` | string | `"127.0.0.1:0"` | `127.0.0.1:<port>` or `[::1]:<port>`, port 0 to 65535 | The loopback address the daemon listens on. Port 0 asks for an ephemeral port, which the daemon publishes in its endpoint record for `loom` to find. An explicit `loomd --bind` outranks it; `loom` passes no `--bind` when it starts the daemon, so the file decides. A fixed port pairs with a stable browser name such as `http://loom.localhost:7440`, which the web view admits as loopback (protocol-change 052); `GET /` there forwards to a remembered sign-in. `loom ui` prints a `127.0.0.1` link, so open one with its host changed to the name once, and `/` forwards from then on, or keep using `127.0.0.1`. Any other host, such as `0.0.0.0` or `localhost`, refuses startup. A changed value takes effect only when the daemon restarts. |
| `max_connections` | integer | `64` | positive | HTTP upgrades reserved and WebSockets admitted, combined. |
| `max_reserved_message_bytes` | integer | `536870912` | positive | The sum, over admitted connections, of each one's reserved inbound message and delivery allowance. The default is 512 MiB, room for twelve ordinary terminal pairs. |
| `capacity` | integer | `1000000` (no limit) | 1 to 1000000 | The maximum occupied session reservations, including unconfirmed cleanup: the "N of M slots" the web admin pages report. The default is no practical limit; set a smaller number to ration sessions on a small host. An explicit `loomd --capacity` outranks it, exactly as `--bind` outranks `bind`. A closed or archived session frees its slot at once. A resident session costs on the order of ten MiB of daemon memory ([what is left](design-notes/startup-and-memory.md#what-is-left)), and a session stays resident until it is stopped. A changed value takes effect only when the daemon restarts. |
| `ui` | boolean | `false` | `true`, `false` | Turns the web view on for the life of the daemon, as `loomd --ui` does. Either one enables it; the file cannot turn off a view the flag turned on. See [web view](architecture/web-view.md). |
| `ui_origins` | array of strings | `[]` | each a full origin `https://host[:port]`: no user information, path, query or fragment, not a loopback host, which includes any `*.localhost` name (an `https` proxy must use another name); at most 16 | The `https` origins the web view is also served at, through a TLS proxy on the daemon's own host such as Tailscale Serve (protocol-change 052). A request whose `Host` names one is admitted, with `Secure` `__Secure-` cookies and a `wss:` socket. The daemon still binds loopback only, and reads no `X-Forwarded-*` header. Needs the view (`ui = true` or `--ui`): a list without it, or a bad entry, refuses startup and names the entry. `bind = "127.0.0.1:<port>"` (or `--bind`) gives the proxy a fixed target. See [web view](architecture/web-view.md#remote-origins). |
| `profile` | boolean | `false` | `true`, `false` | Read by the shell launcher, not the daemon, to start the daemon as a profiling node (`scripts/profile-launcher.sh`). The daemon accepts and ignores it. It works with `[distribution]`: the VM is then already a TLS distribution node, so the launcher adds only `+Muatags true`, and a tool joins with credentials from `loom distribution attach-file` ([protocol-change 096](../protocol-change/096-tool-members-and-profile-over-tls.md), [profiling](distribution.md#profiling-a-distributed-daemon)). |

## `[advisor]`

Optional. Settings for the advisor strand, which exists only when `[roles]`
routes an `advisor`. See [advisor](architecture/advisor.md) and
[`examples/loom-advisor.toml`](examples/loom-advisor.toml).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `tools` | array of strings | `["fs_read", "grep"]` | non-empty built-in tool names | The tools the advisor is registered with besides `advise`, which is always present. An empty array is honoured. The default is read-only on purpose, since a second agent that can edit the workspace races the first. |
| `feed_every_steps` | integer | `20` | zero or more | How many of the primary's steps pass inside one run before the work so far is offered to the advisor. `0` leaves the end of the run as the only occasion. A floor, not a cadence: a feed that arrives while the advisor is reviewing is coalesced. |
| `block_cooldown_reviews` | integer | `2` | zero or more | How many reviews a delivered block silences the next one for. A block inside the window is downgraded to a nudge. `0` lets every block through. |

## `[memory]`

Optional. What memory is injected into runs. The notes index is injected by
default. The table is independent of a session's runtime configuration: it
belongs to the memory domain the daemon keeps. See
[memory](architecture/memory.md).

The distillation pass that once consolidated sessions into a digest was
removed. `distill` and `distill_wall_ms` are still accepted with any value,
and `inject = "digest"` is read as `notes`, so that an existing file loads.
They do nothing, and the daemon logs a `memory.config_retired_key` warning for
each; delete the key. A key that never existed is still refused.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `inject` | string | `notes` | `off`, `notes` | `notes` attaches an index of the notes `remember` wrote, one line per note, newest first, about a kilobyte, to each run's opening messages; a repository with no notes gets no message. The daemon rebuilds the index from the store when a session opens, so notes written before the index existed reach the first run. `off` attaches nothing and leaves the index file alone. See `docs/design-notes/memory-recall.md`. |
| `distill` | any | none | any | Removed. Accepted and ignored, with a warning, so a file written while the pass existed still loads. |
| `distill_wall_ms` | any | none | any | Removed with the pass it bounded. Accepted and ignored, with a warning. |

## `[jobs]`

Optional. Limits on background jobs, the long-running shell processes a strand
starts and polls. See [effects](architecture/effects.md#background-jobs) and
[async collaboration](architecture/async-collaboration.md).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `max_wall` | integer | `3600` | positive, in seconds | Raises the ceiling a background job's wall time is clamped to. It cannot lower it: a value under one hour is raised to one hour. |
| `heartbeat_s` | integer | `600` | zero or more, in seconds | How long a strand may sit idle while its jobs are still running before it is woken with a listing of them. `0` turns the heartbeat off. |

## `[persistent]`

Optional limits for each [persistent Astra run](architecture/models.md#persistent-effort).
Omit either key to leave that resource uncapped. These limits do not
set the timeout for an individual HTTP request or change a goal budget.

| Key | Type | Default | Range | Meaning |
| --- | --- | --- | --- | --- |
| `max_seconds` | integer | unset | positive | Wall time from run acceptance, including waits and downtime. |
| `max_tokens` | integer | unset | positive | Stop admitting additional work once reported usage reaches the threshold. An in-flight response can cross it. |

## `[retry]`

Optional. The provider retry ladder: how a run waits and retries after a
retryable provider failure. Each key stands alone, so a table that sets only
`max_delay_ms` keeps the default attempts and first wait. Without the table the
ladder is the runtime default: unbounded attempts, a one-second first wait that
doubles up to a one-minute cap.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `attempts` | integer or string | `"unbounded"` | a whole number of at least 1, or `"unbounded"` | The retry budget. A bounded ladder fails the run once spent. `0` is refused. |
| `base_delay_ms` | integer | `1000` | zero or more | The first wait, in milliseconds. |
| `max_delay_ms` | integer | `60000` | zero or more | The ceiling the wait doubles toward, in milliseconds. |
| `request_timeout_ms` | integer | `600000` | 1 to 86400000 | Per-attempt HTTP response timeout, in milliseconds (10 minutes by default). |

## `[peers]`

(From protocol-change 077.) Optional, read once when the daemon starts, like
`[daemon]`. A peer link is a grant that lets one session's strand put a message
into another's prompt. By default every link is an explicit owner grant. This
table lets an owner say once that the sessions the daemon's owner holds alone are
linked, `main` to `main`. The default link is computed at admission and never
stored, a recorded unlink overrides it, and a session that has a member is not
eligible. A message to a session that is not running is refused for every link. See
[protocol-change 077](../protocol-change/077-web-peer-links.md) for the trust
argument and its costs, and [async collaboration](architecture/async-collaboration.md)
for explicit links.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `default_links` | string | `off` | `off`, `same_owner` | `same_owner` admits a `main` to `main` message between two different sessions that the owner holds alone and that have no recorded unlink. |
| `default_wake` | string | `busy_only` | `busy_only`, `may_wake` | The wake permission of a default link. `busy_only` adds to a running strand and does nothing to an idle one. `may_wake` may start a run on the recipient's `main`. An explicit grant for the pair overrides it. |

## `[project]`

(From protocol-change 106.) Optional, read once when the daemon starts, like
`[peers]`. It holds the **defaults** for every project the daemon runs. A project is
made with `loom project init`, which sets up its `check` and `setup` for it, and needs
no table at all. The keys below are what a project falls back to; `loom project settings`
shows the value in force for each and where it came from.

Five of the keys are also held per project, in the project's own ledger, and change with
no restart: `check`, `setup`, `publish`, `max_workers` and `protected_paths`. The value in
force is the project's own, else this table's, else the default shown below, so a file
that changes while the daemon is down moves every project that did not set that key
itself. `loom project set <key> <value>` sets one for the project of the working
directory and `loom project unset <key>` gives it back to this table. See
[Per-project settings](#per-project-settings). `token_ceiling`, `queue_limit`,
`attention_limit`, `file_mb`, `storage_mb` and a source's `bots`, `account` and `interval_s` are daemon-wide and need this file and a restart. A project can also hold its own GitHub source switch, allow list, rule presets and what happens to a reply from its page (`github`, `github_allow`, `presets` and `github_replies` of `projects.set_settings`), over the file's `[[project.source]]` and `[[project.rule]]`. `github_replies` has no key in this file: it is `held` until the owner sets it to `allowed` for one project, and then a reply to somebody on that project's allow list is posted without waiting. `workers_on` has no key here either. It is `here` until the owner sets it for one project to `<executor>/<workspace>` or `pool:<pool>/<workspace>`, and then that project's new workers run their tools on that machine, in a worktree of the workspace it registered. The workspace must be in worktree mode, `setup` does not run there, and the check still runs here.

The keys change a project's limits, what the host does with a worker's finished work, and
where else work can come from. The composer is always a source. `[[project.source]]` and
`[[project.rule]]` add GitHub as one more.

Each worker has a clone of the owner's repository under the daemon's state root
(`<state>/projects/<id>/tickets/<ticket>-<n>`), not a worktree of it, so nothing a worker
writes can reach the owner's `.git`. The three keys that govern finished work default to
doing nothing outward. A worker that reports itself idle has its branch's head taken into the
project's host repository (`<state>/projects/<id>/host.git`, which no worker can write) and
the paths it changed are read there. A head that changes a protected path goes to a person
and the check never runs. A head the host repository refuses also goes to a person, with the
refusal's words. Any other head is checked by `check`, in a fresh repository cut from the host
repository at that commit, in the sandbox, with the network off, the state root's secrets
masked and only that tree writable. A passing check makes the ticket ready, and with `publish
= "pull_request"` the host then pushes the commit from the host repository to
`project/<ticket>` of the URL that `origin` had in the owner's checkout when the project was
created, and opens a pull request through `gh api`. It never merges. A checkout with no
`origin` when the project was created publishes nothing and says so.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `max_workers` | integer | `4` | 1 to 16 | General worker sessions a project runs at once. One more slot is kept for a ticket a person is waiting on. |
| `token_ceiling` | integer | `5000000` | 1 or more | The token ceiling above which a project starts no new inferred work. Recorded in this slice; inferred work is off. |
| `check` | string | none | a command of at most 4096 bytes | The command run against a worker's head, as `bash -c`. Unset, there is no check, and a ticket whose work is done waits for a person. A blank command is refused. The words of the command are protected paths too, so a worker cannot rewrite the script the check runs. |
| `setup` | string | none | a command of at most 4096 bytes | The command that prepares the project's template, as `bash -c`, once per base commit. It runs in the sandbox on a clean checkout of the base commit with the network on, `HOME` inside that tree and only that tree writable, so a dependency download and every cache land in the template. Unset, there is no template: each worker and each check starts from a plain clone, offline, as before. A blank command is refused. See [The template](#the-template). |
| `local_work` | string | `allowed` | `allowed`, `refused` | Whether this machine runs project work at all (protocol-change 167). `refused` is for a daemon that holds credentials and whose workers run on another machine through `workers_on`: a worker, a check, a setup command or a routine is then never run here, whatever a project or its router asks. A project must set `workers_on` before a ticket or a routine can start. Its routines and its router's own programs then run there too, with no network, and keep their files from run to run (protocol-change 172 and 173). A file that says `refused` and names a `check` or a `setup` is refused. The daemon still runs its own Git here, in the sandbox, to send a clone out and to take commits back. No project can hold this key. |
| `protected_paths` | array of strings | `["Makefile", "GNUmakefile", "makefile", ".github/**"]` | literal paths, or a directory followed by `/**` | Files whose change keeps the check from running. There is no other pattern syntax. Matching ignores case. An empty array protects only the files `check` names. |
| `publish` | string | `off` | `off`, `pull_request` | `pull_request` lets the host push a verified commit and open a pull request with the owning machine's credentials and `gh`, and post the router's replies to a GitHub issue or pull request as comments. `off` sends nothing outward: the ticket waits for a person with the reason shown, and a reply stays a draft on the board. |
| `queue_limit` | integer | `100` | 1 to 10000 | The most candidates one source may hold queued for the router. Past it, an arriving inferred candidate is shed and recorded as shed, and an arriving explicit one makes room by shedding the oldest inferred one. An explicit candidate is never dropped. |
| `file_mb` | integer | `256` | 1 to 4096 | The largest file a project's shared files hold, in MiB. |
| `storage_mb` | integer | `5120` | `file_mb` to 1048576 | The most a project's shared files take on disk together, in MiB, with the old versions that are kept for 30 days. |
| `max_reminders` | integer | `50` | 0 to 200 | The most reminders a project has waiting, the router's and the owner's together. Each one that comes is a turn of the router's model. |
| `attention_limit` | integer | `5` | 0 to 1000 | A source stops inferring new work while more than this many of its open tickets wait on a person. |
| `source` | array of tables | none | at most one of `kind = "github"` and eight of `kind = "relay"` | An event source besides the composer. See [`[[project.source]]`](#projectsource) and [`[[project.source]] relay`](#projectsource-relay). |
| `rule` | array of tables | none | at most 32 | What an inferred trigger may become. See [`[[project.rule]]`](#projectrule). |
| `router` | string | `model` | `model`, `jev` | Who decides where an incoming message goes first. `model` is the router session alone, as before. `jev` asks a typed decision service first and leaves what it cannot place to the router session. It is the daemon's, not a project's. The service is Jev's own unless `[jev] service` is `local`, and Jev's own is a third party that receives the message text, so this is the owner's act and off by default. See [`[jev]`](#jev). |
| `jev_min_probability` | integer | `80` | 51 to 100 | With `router = "jev"`, how sure Jev must be, as a percent, to attach a message to an existing ticket. The other bars are fixed in code. |
| `agent` | array of tables | none | at most 16 | The agents Jev may choose among for new work. See [`[[project.agent]]`](#projectagent). |
| `lookup` | array of tables | none | at most sixteen tools for one project | The tools of MCP servers that a project's router may call. See [`[[project.lookup]]`](#projectlookup). |
| `handover` | array of tables | none | at most one for a workspace | The MCP server's tool that publishes a project's tickets. See [`[[project.handover]]`](#projecthandover). |

### Per-project settings

A person sets a project up without opening `loom.toml`:

```sh
loom project init                    # proposes setup and check from the repository, asks you to confirm
loom project init --check "make unit" --setup "go mod download"
loom project init --model-profile codex  # the router and its workers start on [profiles.codex]
loom project show                    # its name, description, instructions and sessions
loom project edit --instructions-file GUIDE.md --description "the harness"
loom project add-session <id>        # moves a session here; remove-session takes one out
loom project conversation            # what you posted and what the router answered
loom project land <ticket>           # puts its work on a branch of your repository
loom project replies                 # what the router wrote to people outside, waiting for you
loom project send <key>              # posts one of them; discard drops it
loom project proposals               # settings the router proposed; approve or decline ID rules on one
loom project notes                   # what the router remembers from you; forget ID drops one
loom project reminders               # what the router is woken for; cancel-reminder ID takes one back
loom project remind "read CI" --in 90m --every 24h  # sets one; leave --every out for once
loom project routines                # programs that run on a schedule; routine ID prints one whole
loom project add-routine ci watch.gleam --every 1h --host api.github.com  # approves and starts one
loom project approve-routine <id>    # lets one the router proposed run; decline-routine, drop-routine
loom project lookups                 # the tools the router asks other servers with
loom project lookup <tool>           # one whole, with what its server changed about it
loom project accept-lookup <tool> <digest>  # accepts that change, from the daemon's next start
loom project archive                 # puts it away
loom project restore                 # brings back this directory's archived project
loom project settings                # each key, its value, and where the value came from
loom project set check "make check"  # takes effect with no restart
loom project unset check             # back to loom.toml's value
loom project set publish pull_request --publish-to https://github.com/o/r
```

- `loom`, opened in a repository with no project, asks once whether to make one. Yes is
  `loom project init`. No is remembered for that repository, and `init` still works later.
- `init` reads the repository and proposes from a fixed table (a `Makefile` with a `check`, `test`,
  `unit` or `lint` target; `go.mod`; `gleam.toml`; `Cargo.toml`; `package.json` scripts;
  `pyproject.toml`). It runs nothing, follows no symbolic link, reads at most 256 KiB of a file, and
  proposes only the table's own strings, never text from a file. It applies nothing until you answer
  yes or type your own command. Without a terminal it prints what it would use and the command that
  sets it.
- `--model-profile` names a [`[profiles.<name>]`](#profilesname) table, and the web home's new-project
  form offers the same names. The profile's `router` role is the router's model and its `main` role is
  the workers'. Only its roles apply: a project's sandbox, tools and approvals come from the ticket's
  mandate. A project that exists keeps the profile it has. `/profile <name>` in the router's session
  changes it, for the router and for workers started afterwards.
- A value is refused for the same reasons, in the same words, as the same value in this file.
- Each change is recorded in the project's ledger with who made it and when, and survives a restart.
- A changed `check` or `setup` rebuilds the project's template and proves the base check again.
  New workers wait for it. Workers already running are not stopped.
- Turning `publish` on is the one change that needs naming: the settings show the URL a published
  branch would go to, and the write must carry that URL as `--publish-to`. A write that carries
  other keys beside it is refused whole.
- Only the owner can read or change settings. Nothing a router, a worker or a GitHub comment says
  reaches them.
- Two projects on one daemon keep their own commands and their own templates, and a change to one
  leaves the other alone.

### The template

A check runs worker-authored code, so it runs with the network off, and a real repository's
build needs its dependencies before that. `setup` is how they get there. The host makes a
template at `<state>/projects/<id>/template`: a checkout of the recorded base commit, in which
`setup` ran with the network on and `HOME` set to `<template>/.loom-check-home` and `TMPDIR` under it, and in which
`check` then ran once with the network off to show that it passes on the clean base. The
template is built only from that clean commit and never from anything a worker wrote. A worker's
clone and each check tree are then copies of the template (`git-cow copy` with the binary a
release ships at `bin/git-cow`, or the first one on `PATH` in a development tree, and a plain
recursive copy otherwise), moved to the commit they need. The caches that `setup` wrote are
carried along, and the check finds them offline. Before the template is swapped in, the build
copies it once with the same copier, so a tree the copier refuses fails the build as a setup
failure on the board and not at the first worker.

- A ticket assigned while the template is being built waits, and nothing fails. If `setup` or
  the base check fails, no worker starts: the board's sources list shows what failed, with the
  last 4000 characters of its output, and says it is the project's setup and not any ticket. A
  retry is `projects.retry` with the ticket `setup`.
- When the owner's `HEAD` moves, the template is rebuilt in a new directory and swapped in only
  on success. The host looks at most once every 10 minutes. A failed rebuild keeps the last good
  template and shows a note. Workers and checks that are running are not affected.
- The `PATH` that `setup` and `check` see is the daemon's own, read once when it starts. A tool
  that is on the daemon's `PATH` is found by the check, and one that is not is not. When the
  daemon has no `PATH`, the system directories (`/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin`)
  stand in.
- `setup` runs the repository's own scripts with the network on, in the same jail as a check, so
  it can read the host and write only the template. Read it as you would read the build file of a
  repository you are about to run. A dependency change in a worker's commit is not fetched: the
  offline check fails, and a person decides.

## `[[project.source]]`

(From protocol-change 106.) The GitHub source of a project. The daemon polls the
repository that the project's pinned push URL names, with `gh api` on the REST
interface and the owner's credentials, and never reads another repository. It reads new
issues, comments on issues and pull requests, pull request review comments, failed check
runs on the default branch and on the head of each pull request a ticket opened, and
whether those pull requests merged or closed. It uses no webhook and no GraphQL. The first
pass only records the present as its read position, so a project that starts watching does
not take in the repository's history. A rate limit (`retry-after`, or an exhausted
`x-ratelimit-remaining` and its reset time) stops the pass and defers the next one to the
time GitHub names. Each stream and check-run read also sends the `ETag` of its last page, and a 304 changes nothing and costs no allowance.

Every field of what GitHub returns is untrusted text. A person's comment becomes work only
through the gate: the owner is never a sender that comes from GitHub; an `allow` login is a
person, a `bots` login is a bot, and anyone else is unlisted and recorded without being
delivered, unless a rule below admits their text. The agent's own account is dropped before
the engine sees it.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `kind` | string | required | `github` | The source's kind. The other kind is [`relay`](#projectsource-relay). |
| `allow` | array of strings | none | at most 64 logins | People whose comments may start or steer work. Compared by equality, without case. |
| `bots` | array of strings | none | at most 64 logins, such as `dependabot[bot]` | Bots whose comments may become inferred work. |
| `account` | string | asked of GitHub | a login | The agent's own login. Its messages are dropped, and `@account` in a text addresses the agent. Unset, the daemon asks GitHub who the credentials belong to. |
| `interval_s` | integer | `60` | 15 to 86400 | Seconds between two passes. |

## `[[project.source]] relay`

(From protocol-change 156.) A program outside the daemon that brings messages into one
project from a place where several people or agents write, such as a chat channel or a
forum. It sends each message with `projects.relay` ([client-protocol.md](client-protocol.md),
section 3.32) and says who wrote it. This table says what each name is worth, so nobody in
the room holds the owner's authority. A person in `allow` who addresses the agent asks for work
as a listed GitHub login does. Everything else needs a rule, as for GitHub.

```toml
[[project.source]]
kind = "relay"
name = "room"
workspace = "/src/parser"
principal = "room-bridge"
allow = ["ada", "grace"]
bots = ["build-agent"]
account = "loom-bot"
```

The daemon believes the relay about the writer's name, so put an agent in `bots` and never in
`allow`: what an agent writes may have been written for it by somebody else. `principal` is a
member of the daemon, and its credential can do nothing in a project but deliver here. A member is
made by accepting an invitation. An invitation is to a session, so invite it to any session as an
observer and then revoke that access; the member and its credential stay. Without `principal`
the relay needs the owner's credential, which can do everything.

The same credential reads what the project has for the room with `projects.relay_outbox`
(protocol-change 157): what became of each message, and the router's replies. A reply waits on
the board until the owner sends it. With `replies = "allowed"`, one to a sender in `allow` or
`bots` goes to the room unread, and one to anybody else still waits. The table is read when the
daemon starts.

The router answers questions from the room only when `share` says what it may tell
(protocol-change 158), for example `share = "The state of open work and of public pull requests."`.
It then answers the names in `allow` and `bots` when they address the agent, and nobody else. An
answer starts no work. Everybody in the room can read it, and `share` guides a model that has read
your code, so leave `replies` at `held` until you trust what it writes. A thread takes three answers
to agents, and then none until a person writes there.

With `overheard = "read"` (protocol-change 175) the router also reads what a name in `allow`
says without addressing the agent. It may keep a note of it under that name, say nothing, or,
with a `share`, reply. Nothing is done about a message it says nothing on, and no such message
opens work that a rule would not have opened. Each batch is a turn of your model. Agents'
unaddressed messages are not read, so that two of them can't go on for ever.

`starts` lets the router speak first (protocol-change 160): it opens a thread for the room or for
one name on the lists, or hands a piece of work to one name in `bots`, whose own owner decides
whether it is done. With `held` each waits for you beside the replies, five at most, and `loom
project replies` shows it. It starts nothing on the word of anybody but you. With `open` (protocol-change 168) each
goes out unread, and the router may also start one after it has read somebody else's message or
looked something up, at most 20 in a day and each for a name on the lists. What it read may then have led to what it writes, so use
`open` only where you would let everybody on the lists read all that the router can. Leave the key out
until the relay you run knows the item kind `post`.

Where the room's people sign what they write, `checker` names a program of yours that knows
their signatures (protocol-change 163), for example
`checker = ["/opt/room/bin/check", "--keys", "/etc/room/keys"]`. The daemon runs it for each
message with one more argument, the path of a JSON file with the message and the relay's
`proof`. It ends with 0 when the message is from the name on it, and with 3 when that is not
shown. A message that is not shown to be from `ada` is kept as `?ada`, which no list can hold,
and starts nothing. When the program ends in any other way or takes longer than ten seconds,
the message is not taken and the relay sends it again. The program runs outside every sandbox,
so keep it and its keys where no worker can write.

With `team_size` the router may ask for a team (protocol-change 166): up to that many agents, each
with a project of its own on a clone of this repository, a job, a limit on tokens, and one time
at which all of them end. You sign the list in the room, and the relay brings it with your
signature. The `checker` is asked about each team too, with the list in the file, and nothing
is made unless it ends with 0. `loom` lists teams under `projects.teams`, and
`projects.end_team` ends one from here, also when the relay is away. A team that is over never
starts again.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `kind` | string | required | `relay` | The source's kind. |
| `name` | string | required | 1 to 24 lowercase letters, digits and `-`, unique; not `check`, `composer`, `github`, `loom`, `owner`, `project`, `router` or `setup` | The name a delivery, a rule and the board use. |
| `workspace` | string | required | an absolute path | The workspace of the one project the relay delivers to, written as `loom project show` prints it. |
| `principal` | string | none | a member's id, at most 128 bytes | The member whose credential may deliver besides the owner's. |
| `allow` | array of strings | none | at most 64 names | People whose messages may start or steer work. Compared exactly, with case. |
| `bots` | array of strings | none | at most 64 names | Bots and agents whose messages may become inferred work. |
| `account` | string | required | a name | The agent's own name there. Its messages are dropped. |
| `replies` | string | `held` | `held`, `allowed` | Whether the router's replies wait for the owner. It does not depend on `publish`. |
| `share` | string | none | 1 to 2000 bytes | What the router may tell the people in `allow` and the agents in `bots` when they ask. Without it the router answers none of them. Every message that the relay marks as addressed from a name in `bots` may be answered, so a relay should not mark automatic status notes so. |
| `overheard` | string | `ignored` | `ignored`, `read` | Whether the router reads what a name in `allow` says without addressing the agent. Such a message opens no work by this, and needs no reply. |
| `starts` | string | none | `held`, `allowed`, `open` | Whether the router may open threads and hand work over here, and whether you read each one first. `open` also lets it start one after it has read somebody else's message. It needs `share`. Without it the router starts nothing. |
| `checker` | array of strings | none | 1 to 16 strings of at most 4096 bytes, the first an absolute path without `..` outside `workspace` | The program, with its arguments, that says whether a message is from the name on it. Without it the relay's word is taken. |
| `team_size` | integer | none | 1 to 8 | The most members of one team that the relay may bring. It needs `starts` and `checker`. Without it there are no teams. |

A name here holds letters, digits and `-_.[]`, at most 64 bytes, and is not `owner`.

## `[[project.rule]]`

(From protocol-change 106.) What a source's inferred work may become. An inferred trigger
is one from a person who did not address the agent, from a listed bot, from a failed check,
or from an unlisted sender whose text a rule matches. It needs a rule and a mode. The first
rule whose `match` strings occur in the text, in file order, is the trigger's rule, whoever
sent it. A trigger from an unlisted sender that matches no rule is recorded and goes no
further. The owner's composer needs no rule and works in every mode.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `name` | string | required | letters, digits, `-`, `_`, `.`, at most 64 bytes, unique | The rule's identity in the ledger and on the board. |
| `source` | string | required | `github`, or the `name` of a relay | The source the rule belongs to. It must have a table of its own. |
| `mode` | string | `observe` | `off`, `observe`, `auto`, `limited` | The rule's first mode. `limited` (protocol-change 169) acts like `auto` with no verdict, needs `from`, and lets at most 5 messages in 24 hours reach a worker. The workers of one such ticket may use 3,000,000 tokens, ten cached ones counting as one, and an hour together, and are then stopped. `off` ignores its inferred work. `observe` offers it to the router and records what the router would have done, without doing it; the board lists those under "would have done". `auto` is refused until the rule has a current passing verdict (see `projects.verdict`), so a rule written with it starts in `observe` unless one already exists. A change to the policy version, the router prompt or the router model makes the verdict stale and returns the rule to `observe`. A person changes the mode with `projects.set_mode`, and the change survives a restart. |
| `match` | array of strings | required | 1 to 16 non-empty strings of at most 200 bytes | Literal strings, compared without case. There are no patterns. |
| `from` | array of strings | none (everybody) | at most 64 names | The senders the rule is for, by their exact names at the source. `limited` is refused without it. |
| `approvals` | boolean | `false` | `true`, `false` | Whether work admitted by the rule may route approvals to a person. |

## `[[project.agent]]`

(From protocol-change 106.) An entry of the catalogue that Jev chooses among when a message
opens a new ticket under `router = "jev"`. The ticket's worker then starts with the entry's
profile or model in place of the project's own chain, which is the `[roles]` chain unless the project
was made on a profile. An entry that names only a `model` leaves the worker's other roles to the
project's profile. Choosing an agent changes which models a
worker uses and nothing about its jail, tools, approvals or network, which the ticket's
mandate decides. With no entry, new work uses the project's chain. With one entry, that entry
is used for all new work Jev opens and Jev is not asked. A ticket the router session opens
uses the project's chain. With two or more, Jev is asked, and below a
fixed confidence the project's chain is used.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `name` | string | required | 1 to 40 characters, unique | The entry's name, as the ledger records the choice. |
| `use_for` | string | required | 1 to 200 characters | What the agent suits, in the owner's words. Jev reads it, so it leaves the machine with the message. |
| `profile` | string | none | a `[profiles.<name>]` of the file | The profile the worker's session starts with. |
| `model` | string | none | a `[models.<name>]` of the file | The model the worker's `main` role is pinned to. An entry names a `profile`, a `model` or both. |

## `[[project.lookup]]`

(From protocol-change 165.) Tools of one [`[mcp.<name>]`](#mcpname) server that one project's router
may call, to ask another system a question. A router has no `code_mode`, and the programs it runs reach
no server, so without this it can call no MCP tool. Workers, helpers and routines don't get these.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `workspace` | string | required | an absolute path | The project's workspace, as `loom project show` prints it. |
| `server` | string | required | an `[mcp.<name>]` of the file | The server that has the tools. |
| `tools` | array of strings | required | 1 to 16 names, each once; sixteen for one project over all its tables | The tools, by the server's own names. The router calls each one `<server>_<tool>`. |

- **Name only tools that read.** Loom can't tell whether a tool writes. A stranger's message can lead
  the router to call one, so a tool that writes doesn't belong here. A credential for the server
  that can only read is a better guard than the list.
- Each argument of a tool must be a number, a boolean, a choice from a list, or a text with a stated
  limit (`maxLength`) of at most 200 characters. A tool with any other argument is left out.
- A run of the router makes at most eight calls, one at a time, of ten seconds each. It reads at most 16 KiB
  of text from an answer.
- What an answer says counts as somebody else's words. For the rest of that run the router can't set a
  reminder, propose a routine or start work, unless your own message is in front of it.
- Loom remembers what the server says about each tool. When that changes, the router goes without the
  tool until you read the change with `loom project lookup <tool>` and accept it.
- A tool that is left out is named in the log, as `project.lookup_refused`, with the reason. A change to
  this table takes effect at the daemon's next start.

## `[[project.handover]]`

(From protocol-change 170.) Publishes one project's tickets through a tool of an
[`[mcp.<name>]`](#mcpname) server, and not with this machine's own Git and `gh` credentials. The host
calls the tool. No model can.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `workspace` | string | required | an absolute path, once in the file | The project's workspace, as `loom project show` prints it. |
| `server` | string | required | an `[mcp.<name>]` of the file | The server that pushes and opens the pull request. |
| `tool` | string | required | a name of at most 64 bytes | The tool, by the server's own name. |
| `unchecked` | string | `hold` | `hold`, `publish` | What a project with no check does with a worker's commit. `publish` hands it to the server without a person, inferred work included (protocol-change/174). Use it only with a server that opens a draft in a private repository and runs none of it. |

- `publish` says whether the host publishes after a passing check, or, with `unchecked = "publish"`,
  without one. A person can publish a ticket otherwise.
- The tool gets `repository`, `key`, `base`, `tree`, `diff`, `title` and `summary`, and answers `number`
  and `url`. Protocol-change 170 says what each one means. A diff of more than 200,000 bytes isn't sent.
- A server that can't be reached is tried again, as a failed push is. When it refuses, a person sees why.
  Loom never pushes such a project's work itself.

## `[jev]`

(From protocol-change 106.) Optional, read once when the daemon starts. It says how the
daemon reaches the Jev service, which `[project] router = "jev"` asks first about each
message. The table is the daemon's and not project mode's, so any part of the daemon that
calls Jev reads the same value. The service's address is fixed in code and is not a key, so a
file cannot point the key at another host. The key is sent only as a bearer header.

`service = "local"` (from protocol-change 139) asks a service on this machine instead, one
that answers the same request, `POST /v1/systemone`. Its address is `127.0.0.1`, fixed in
code, and [`[jev.local]`](#jevlocal) sets the port. With it no message, title or routing note
leaves the machine for a decision, and the key is neither looked up nor sent, so the text
below about the key is about the hosted service only. Neither service stands in for the
other: when the local one does not answer, the message goes to the router session with the
reason `unavailable`, and the hosted service is not asked. Loom does not start the local
service, download its model or check at startup that it is up; the
[local decision service guide](local-decision-service.md) covers that. A verdict is pinned to
the service it was measured with, so changing `service` returns every `auto` rule to
`observe`.

The daemon sends nothing to the Jev service until a caller asks it a question, and it
looks the key up only when something needs it. The one feature that uses Jev today is
`[project] router = "jev"`, so with the default `router = "model"` startup runs no
`[secrets]` command for the key and contacts nobody, whatever keys the daemon holds.
`projects.verdict` with `router` `jev` is the other caller, and it looks the key up on its
first use.

The key is looked up once, the way a model's or an MCP server's key is looked up: a
[`[secrets]`](#secrets) entry named like `api_key_env` runs its host command (bounded to 10
seconds) and its output is the key, and the daemon's environment answers when there is no
such entry or the command did not produce a key. A `[secrets]` value wins over the
environment, and only the entry `api_key_env` names is run. A command that fails or prints
nothing is one warned line (`jev.secret_unresolved`), and the environment then answers, as
it does for a session. A command that prints only whitespace is treated the same way for
Jev, but not for a session: a session keeps whitespace-only output as the credential, and
Jev refuses it. The lookup happens once and its answer is kept until the daemon restarts,
including "no key": if a password manager was locked when the lookup ran, unlock it and
restart the daemon to have the key read again. When the key is found one line says
where it came from, `secrets` or `environment` (`jev.key_resolved`), and never the key.
A `[secrets]` table that does not parse is one warned line (`jev.secrets_table_invalid`)
and no entry, so the environment answers; it does not stop a daemon that does not use Jev
from starting. With `router = "jev"` the key is looked up at startup, so a missing key is
reported then. The daemon does not ask the service for its model list: each answer names the
model that gave it. With `router = "jev"` and a `[[project.rule]]` that starts in `auto`,
an alias for `model` is warned about (`jev.alias_with_auto_rules`), since a new Jev release
changes the router pin and returns every `auto` rule to `observe`. A daemon with `router =
"jev"` and no key logs one warning and sends every message to the router session, which is
today's behaviour.

The daemon counts its own use of Jev since it started, for every feature together: requests, the time they took, the input and
output tokens, failures by kind and the triggers left to the router by reason. The counts
are in memory and restart with the daemon. The project board shows them
(`projects.board`, additive `jev` object on the first page, `null` when the meter did not answer).

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `service` | string | `hosted` | `hosted`, `local` | Which service answers: Jev's own, or the one on this machine that `[jev.local]` describes. |
| `api_key_env` | string | `JEV_API_KEY` | an environment variable name of at most 64 letters, digits and `_`, not starting with a digit | The variable, or `[secrets]` entry, the key is read from. A rotated key needs a daemon restart. |
| `model` | string | `jev-latest` | at most 64 characters of letters, digits, `.`, `_`, `-` and `/` | The model or alias each request to the hosted service names. Jev moves `jev-latest` to each new release, which changes the model a verdict was measured under; a version id such as `jev-1.14.0` keeps it stable. |
| `timeout_ms` | integer | `3000` | 500 to 30000 | The bound on one request. A whole pass over a batch is bounded to 45 seconds, and the first request that fails to answer ends it. |
| `local` | table | none | see [`[jev.local]`](#jevlocal) | The service on this machine. |

## `[jev.local]`

(From protocol-change 139.) Optional. It describes the service on this machine that
`[jev] service = "local"` asks. It is checked whichever service is in force. There is no
address and no key in it: the address is `127.0.0.1` and no key is sent.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `port` | integer | `8009` | 1 to 65535 | The port the service listens on. |
| `model` | string | `kev-latest` | at most 64 characters of letters, digits, `.`, `_`, `-` and `/` | The model each request names. |
| `timeout_ms` | integer | `3000` | 500 to 30000 | The bound on one request. |

## `[insights]`

(From protocol-change 135.) Optional, read once when the daemon starts. It has one key, which
decides whether the Insights feed can be tried inside the real app. With `development = "on"`
the daemon serves the feed's replies and the clients show the sample, so the feed can be
exercised before it ships. With `"off"`, the default and what a file without the table means,
none of that is reachable and the daemon behaves as it did before the feed existed.

The value is checked when the file is read. Anything other than the two lower-case strings
`"off"` and `"on"` stops the daemon at startup with `insights.development must be "off" or
"on"`, so `"On"`, `""`, `true` or a number cannot leave the feature off while the operator
believes it is on. An unknown key in the table is refused by name. A change needs a daemon
restart.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `development` | string | `"off"` | `"off"`, `"on"` | `"on"` serves the Insights feed's replies and lets a session's insights be made. `"off"` makes none of it reachable. |

With `development = "on"` nothing is sent for a session until the owner turns it
on with the control command `insights.switch`
([client protocol](client-protocol.md)), which approves where the text goes. A
turned-on session's text is masked, including the values of every secret the
daemon holds for it, and sent to the first entry of the `summarize` role only.
There is no spending limit: requests are bounded one at a time per session, two
per daemon and by backoff after failures
([protocol 135](../protocol-change/135-session-insights.md), the addendum of
2026-12-03). With `"off"` no machine starts and nothing is sent; turning a
session off still works.

## `[tool_feed]`

(From [protocol-change 164](../protocol-change/164-tool-call-feed.md).) Optional, read once when
the daemon starts. With it the daemon writes down every tool call of every session before the call
runs, and one member reads the record with the control command `tools.calls`
([client protocol](client-protocol.md)). Without it nothing is written.

```toml
[tool_feed]
principal = "watcher"
```

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `principal` | string | required | at most 128 characters, no blanks around it | The id of the one principal that may read the record, as `members.list` shows it. |

A call that can't be recorded is refused, so a full disk stops the agents of a daemon that has this
table. No command turns the feed off, and the owner's own credential can't read it. A table with no
`principal`, or with another key, stops the daemon at startup. A change needs a restart.

Known secrets are taken out before anything is written, and long texts are cut. The rest is
whatever the agents saw, so the member that reads it is trusted with that. Whoever can edit this
file can take the table out. Keep the file where the people whose agents are watched can't write,
and have the reader raise it when a daemon goes quiet.

## `[distribution]`

(From protocol-change 078.) Optional, read once when the daemon starts, like
`[daemon]`. It lets this daemon join other Loom daemons as a trusted Erlang node
over TLS. Without the table the daemon never starts distribution and nothing
about it changes. This release provides membership only: the daemon starts
distribution, accepts the listed peers and can connect to them. The executor role
and remote tool calls build on it later.

A connected peer has the full privileges of a distributed Erlang node, so list
only machines you administer. The daemon is hidden, `dist_auto_connect` is
`never` (a message to a node that nobody connected to is dropped, not dialed),
and only the listed peers may connect. Every certificate chain is verified
against `ca`. The peer's leaf certificate must also hash to the configured
`sha256` and carry the peer's exact node name as its only DNS name that contains
an `@`, and both sides of a connection check this. The certificate may carry
other DNS names and IP addresses, which TLS needs for the host name check, such as
the host in the node name. The certificate of this daemon must carry its own
`node` name in the same way, or the daemon refuses to start.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `node` | string | required | `name@host`, ASCII letters, digits, `_`, `-` and `.`, with a dot in the host, at most 255 bytes | The full name of this node. |
| `ca` | string | required | absolute path | PEM file of the trusted roots. |
| `certificate` | string | required | absolute path | PEM file of this node's certificate chain. |
| `key` | string | required | absolute path, mode 0600 | PEM file of this node's private key. |
| `cookie` | string | required | absolute path, mode 0600 | The daemon's `$HOME/.erlang.cookie`: at least 16 characters of `A-Z`, `a-z`, `0-9`, `_` and `-`, no trailing newline. The emulator reads its cookie from that file, so the daemon refuses any other path. |
| `listen_port` | integer | any free port | 1 to 65535 | Fixes the port of the distribution listener, for a firewall. Peers still find it through `epmd`. |
| `listen_address` | string | every interface | an IPv4 loopback address, `127.a.b.c` in canonical decimal (`127.0.0.1`) | Binds the distribution listener to this one address, so the node opens no port on the network. Set it on a node that nobody dials, such as an orchestrator with no peer orchestrators ([Who dials whom](architecture/distributed.md#who-dials-whom)); an executor must leave it unset, because its connections arrive from another machine or from a microVM's virtual gateway. Anything that is not a loopback address is refused when the file is read, `::1` among them, since the distribution carrier is IPv4. TLS, the pins and the cookie still apply. It is applied when distribution starts, as the kernel parameter `inet_dist_use_interface`, so it is not part of the options file and changing it needs no new file, only a restart. `epmd` has its own bind setting, `ERL_EPMD_ADDRESS`. |
| `ledger` | string | none, and then `peers` is required | absolute path, exclusive with `peers` | The membership ledger file (protocol-change 086). When set, the ledger decides who may connect: the daemon opens the file, checks that its genesis names the certificate in `ca`, publishes the pin table of the members this node is linked to, and only then starts distribution, so the table exists before the listener does. It also runs the `loom_ledger` process, which keeps the file current by exchanging heads with the peers it is connected to, and disconnects a member as soon as an entry revokes it or replaces its certificate. The file must exist and hold a valid ledger, and the daemon refuses to start otherwise, and also when its own `node` is not an active member of the ledger. The daemon is the file's only writer: the operator's tool appends to the operator's own copy and hands entries to a daemon, and nothing else should edit the file while the daemon runs. A document with both `ledger` and `[[distribution.peers]]` is refused at load. A ledger has at most 64 active members, so a node trusts at most 63 peers in ledger mode, not the 32 that `peers` allows. `[executors.<name>]`, `[orchestrators.<name>]` and `[spawners.<name>]` are checked for shape when the file is parsed, which does not open the ledger. At start the daemon compares their `node` with the ledger: a node that no ledger entry has ever named is refused, and a node that was a member and has been revoked (or is not linked to this node) is kept as an inert row and logged as a warning, so a `revoke` never stops the daemon from starting or from opening a session. A call through an inert row fails. In ledger mode an orchestrator also gets a row for each linked executor and each linked orchestrator without any table naming them (see [`[executors.<name>]`](#executorsname) and [`[orchestrators.<name>]`](#orchestratorsname)), and the executor names that `[pools.<name>]` and `[spawners.<name>]` list are compared with the ledger at start the same way. A `[directory]` table cannot be combined with a ledger: the session directory's members are then the ledger's active members whose `directory` standing is `voter` or `learner` (see [`[directory]`](#directory)). `loom distribution install` of a ledger bundle writes this key. |
| `peers` | array of tables | required unless `ledger` is set | one to 32 `[[distribution.peers]]` rows | The nodes allowed to connect, and the nodes this daemon may connect to. Fixed for the life of the VM; a ledger replaces them. |

## `[[distribution.peers]]`

One row per trusted node. A node may not list itself, and no two rows may share a
node name or a pin.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `node` | string | required | `name@host`, same form as `distribution.node` | The peer's full node name. |
| `sha256` | string | required | 64 hexadecimal characters | SHA-256 of the DER of the peer's leaf certificate, for example `openssl x509 -in peer.pem -outform DER \| openssl dgst -sha256`. |

Peers find each other through `epmd`, the Erlang name service. The VM is booted
without a node name, so the emulator does not launch one; the daemon checks for an
`epmd` on loopback when it starts distribution and starts the release's own
`epmd -daemon` if none answers. It honours `-start_epmd false` in `ERL_FLAGS`, for
an `epmd` you manage or forward yourself. `epmd` takes its port from
`ERL_EPMD_PORT` and its bind addresses from `ERL_EPMD_ADDRESS`, both read from the
daemon's environment. When no `epmd` can be had the daemon exits naming the port,
and it does not report a credential problem. See
[distributed-setup](distributed-setup.md#check-that-both-are-tls-nodes).

The VM has to be booted for distribution before any Gleam code runs. A daemon
that `loom` starts (`loom`, `loom ui`, `loom run -p`, `loom acp`, a reconnect)
gets this done for it: when the configuration it will load has a `[distribution]`
table, the client runs `loomd distribution options` into
`<state>/distribution-launch.options` and starts the daemon with
`LOOM_DISTRIBUTION_OPTFILE` set to that file for the child only. It renders the
file again on every start, so the file always matches the table, and a table that
the renderer refuses stops the start with its message. A non-empty
`LOOM_DISTRIBUTION_OPTFILE` in the environment of `loom` is used as given and
nothing is rendered. A daemon you start yourself through `bin/loomd` takes two
steps, because the shell launcher cannot read the table. (`loom distribution
install` does both for a provisioned node; see [Provisioning a
deployment](#provisioning-a-deployment).) First write the options file from the
same configuration:

```sh
loomd distribution options ~/.loom/loom.toml ~/.loom/distribution.options
```

The file names the credential paths and the public pins and holds no secret. It is
written with mode 0600, and the daemon refuses an options file that other users
can write or that was not generated from the current `[distribution]` table, so
rerun the command after editing the table. Then start the daemon through
`bin/loomd` with the file named in `LOOM_DISTRIBUTION_OPTFILE`:

```sh
LOOM_DISTRIBUTION_OPTFILE=~/.loom/distribution.options bin/loomd --config ~/.loom/loom.toml
```

The launcher appends `-proto_dist inet_tls -ssl_dist_optfile <file>` to any
`ERL_FLAGS` already set, and does nothing when the variable is unset. A daemon that
has the table but was started without the variable exits at startup, names this
step, and opens no catalogue. `ERL_FLAGS` must not also set `-name`, `-sname`,
`-setcookie` or `-ssl_dist_opt`. Code-mode satellites and other child VMs never
inherit these flags or the credential files.

## `[executors.<name>]`

(From protocol-change 078.) Optional, read once when the daemon starts, like
`[distribution]`. Each table names a machine whose registered workspaces a session
can use instead of a directory on this host: `sessions.create` accepts an
`executor` that is one of these names, and its `workspace` is then the name of a
workspace registered on that machine. `<name>` is a lowercase letter, then
lowercase letters, digits, `_` or `-`, at most 32 characters. The tables require a
`[distribution]` table, because an executor is a pinned peer, and a daemon
without `[executors]` refuses every creation that names an executor. A session is
created on one with `loom --executor <name> --workspace <registered name>` or with
the web home's "New session" form, whose "Runs on" choice lists executors only when
this table has an entry; see [Setting up a distributed Loom](distributed-setup.md).

An executor may also declare what its machine provides. A declaration is a claim
written in this file, not something the daemon discovers. A pool that requires a
platform, an enforcement or a toolchain skips the executors that did not declare
it, and when a session attaches, the executor's answer is compared with the
declaration: a session whose executor contradicts it fails to open with a reason
that names the declared and the reported value. An executor that provides more
than it declared is not contradicted.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `node` | string | required for a trusted executor; refused for an untrusted one | one of the `node` values in `[[distribution.peers]]` | The peer node that serves this executor's workspaces. |
| `trust` | string | `trusted` | `trusted` or `untrusted` | Whether the executor is a distribution peer with the full privileges of one (`trusted`), or is never a peer and is reached over the untrusted link, which checks everything it sends back (`untrusted`, protocol-change 109). See [Untrusted executors](#untrusted-executors). |
| `address` | string | required for an untrusted executor; refused for a trusted one | `host:port`, an IPv6 host in brackets | Where the untrusted executor's `[executor_listener]` listens. The orchestrator dials it; the executor never dials back. |
| `pin` | string | required for an untrusted executor; refused for a trusted one | 64 lower-case hexadecimal digits | The SHA-256 of the untrusted executor's leaf certificate in DER. The link refuses any other certificate, even one from the same authority. |
| `platform` | string | none declared | `<os>/<architecture>`, such as `linux/x86_64` or `macos/arm64` | The platform the machine reports in the system prompt. |
| `enforcement` | string | none declared | `enforced` or `degraded` | Whether the machine's sandbox helper confines what it runs. |
| `toolchains` | array of strings | none declared | distinct lowercase names | What the machine provides: `codemode` for the code-mode toolchain, or the key of an `[lsp.<name>]` server it serves. |
| `attach_within_s` | integer | `30` | `1` to `900` | How long an attach to this executor keeps retrying while the executor answers that it is still preparing the workspace (protocol-change 095). A first attach to a [`worktree` workspace](#worktree-workspaces) runs a whole checkout; time `git worktree add` once on the executor for the largest such workspace and set this to twice that. |

### Untrusted executors

(From protocol-change 109.) An executor whose `trust` is `untrusted` is never an
Erlang distribution peer. The orchestrator dials its `address` over TLS 1.3, both
sides present a certificate under the authority in their `ca`, and each side
requires the other's leaf to hash to a configured pin. The executor's tool calls,
callbacks and repository states travel in length-prefixed JSON frames of at most
32 MiB, and the orchestrator checks every callback against the session it was
attached for before an owner sees it. No `[distribution]` table is needed for an
untrusted executor, and the orchestrator needs an
[`[executor_link]`](#executor_link) table. Background code mode, remote evolution,
and the commands that project hooks, goal checks, Git observation and the worktree
diff run through the executor's broker are refused on an untrusted executor for
now.

The untrusted rows are the one part of `[executors.<name>]` that a running daemon
rereads. `executors.reload` (protocol-change 116) rereads the file, starts a link
for a new untrusted row, replaces the link of a row whose address or pin changed
or whose link ended, and stops the link of a row that was removed. A session that
is already placed keeps its placement. Trusted rows are read once, at start.

### Executors that come from the ledger

(From protocol-change 086, phase 2.) A daemon that runs from a membership ledger
(`[distribution] ledger`) and is an orchestrator needs no table for an executor it
is linked to. It lists every executor member it is linked to as if it had written
`[executors.<name>]` for it, using the ledger's name for the member and its Erlang
node, with no declaration. So `loom --executor <name>` and `sessions.create` accept
an executor the moment it is enrolled, and stop accepting it when it is revoked,
with no restart. The daemon reads the ledger each time it decides, and a session
that is already open keeps the executor it was placed on: a revoked one fails as an
executor that is down does.

The ledger carries what every node must agree on: the name, the node, the role and
the links. It does not carry what is one orchestrator's own claim. A derived row
therefore has no `platform`, `enforcement` or `toolchains`, a pool that requires one
skips it, and a workspace is still named by the session. To give a ledger executor
declarations, write its `[executors.<name>]` table with the same name. A row you
write replaces the derived row of the same name, and it also replaces a derived row
for the same `node` under any other name, so one machine is never listed twice. A
node that is not an orchestrator derives nothing.

A table that you write and the ledger later revokes stays in the file as an inert
row (see `ledger` above); `loom deployment status` shows it as down.

## `[executor_link]`

(From protocol-change 109.) Required on an orchestrator that names any untrusted
`[executors.<name>]`, and read once when the daemon starts. It is the certificate
this orchestrator presents on the link to every untrusted executor.

`executors.reload` (protocol-change 116) does not change this table in a running
daemon. It applies the table of the new file only when it equals the table the
daemon started with, or when the daemon started with none and each of the three
files is under `$HOME/.loom/vm` or `<state root>/vm`. Any other change takes
effect at the next start.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `ca` | string | required | a PEM file | The authority an untrusted executor's certificate must chain to. |
| `certificate` | string | required | a PEM file | This orchestrator's leaf certificate. Each untrusted executor lists its pin in `[executor_listener] orchestrators`. |
| `key` | string | required | a PEM file | The leaf's private key. |

## `[executor_listener]`

(From protocol-change 109.) Makes this daemon an untrusted executor: it serves its
`[workspaces.<name>]` to the orchestrators listed here over the untrusted link, and
never as a distribution peer. A file with `[executor_listener]` and
`[distribution]` is refused. The daemon needs `[workspaces]`, because the listener
fronts its executor host. Read once when the daemon starts.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `listen` | string | required | an IP address and a port, such as `0.0.0.0:7443` or `[::]:7443` | Where to listen. The unspecified address listens on every interface. |
| `ca` | string | required | a PEM file | The authority an orchestrator's certificate must chain to. |
| `certificate` | string | required | a PEM file | This executor's leaf certificate, whose SHA-256 is the `pin` of its `[executors.<name>]` row on each orchestrator. |
| `key` | string | required | a PEM file | The leaf's private key. |
| `orchestrators` | array of strings | required | 1 to 32 distinct pins, each 64 lower-case hexadecimal digits | The SHA-256 of each orchestrator leaf that may connect. Any other certificate fails the handshake. |

## `[pools.<name>]`

(From protocol-change 078.) Optional, read once when the daemon starts, like
`[executors.<name>]`. A pool is a named list of executors, so that a session can
be created on "any of these" instead of on one machine: `sessions.create` accepts
a `pool` in place of an `executor`, never both, and its `workspace` is the name of
a workspace that every executor of the pool is expected to register. `<name>` has
the same grammar as an executor name. The pool's executors must each be a
configured `[executors.<name>]`. In ledger mode a member may instead be the name
the ledger gave an executor ([above](#executors-that-come-from-the-ledger)): the
file is checked for the name's shape, and the daemon compares it with the ledger at
start. A name that no table and no ledger entry ever gave refuses the start. A name
whose member was revoked, or that this node is not linked to, is logged and skipped,
as an executor that is down is. A ledger executor declares nothing, so a pool that
sets a requirement skips it until you write its `[executors.<name>]` table.

The daemon picks the executor when the session first opens. It drops the
executors that do not satisfy the pool's requirements, then spreads the sessions
it places. It tries first the executor on which this daemon has the fewest open
sessions, and the order the pool lists them breaks ties. A session that is still
opening counts for the executor it was sent to, so eight sessions opened at once
in a pool of four executors end up two on each. A pool that none of this
daemon's sessions is using is tried in the order listed. The count is the
daemon's own and says nothing about load or about the scopes other orchestrators
hold on the same machines. The daemon goes to the next executor only when the first could not have created a
scope: the machine could not be reached, or it answered that it already holds
its maximum number of scopes. Any other failure fails the open.
The chosen executor is recorded with the session and is never chosen again: a
session that is stopped and opened again goes back to the same executor, and
when that executor is full or down the open fails with `executor_unavailable:`
and no other machine is tried, because the checkout it holds is the session's
only copy. See [Setting up a distributed Loom](distributed-setup.md).

The three requirement keys have the same values as the declarations of an
executor. A pool that sets one admits only the executors that declared the same
value (for `toolchains`, every name listed), and an executor that declared nothing
is skipped, because the daemon would be guessing.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `executors` | array of strings | required | one or more distinct names of `[executors.<name>]` tables | The executors of the pool. A new session goes to the one with the fewest open sessions of this daemon, and the order listed breaks ties. |
| `platform` | string | no requirement | `<os>/<architecture>` | Admit only executors that declared this platform. |
| `enforcement` | string | no requirement | `enforced` or `degraded` | Admit only executors that declared this enforcement. |
| `toolchains` | array of strings | no requirement | distinct lowercase names | Admit only executors that declared all of these toolchains. |
| `attach_within_s` | integer | each member's own | `1` to `900` | Replaces the `attach_within_s` of every member for sessions placed through this pool. |

## `[workspaces.<name>]`

(From protocol-change 078.) Optional, read once when the daemon starts, like
`[distribution]`. This is the executor's side of a registered workspace: each table
names a checkout this machine serves, and an orchestrator that registers a
workspace under that name is attached to it. The orchestrator sends only the name.
It never learns or sends a path, so a session cannot reach a directory that is not
listed here. `<name>` is 1 to 128 bytes with no `/` and no NUL. The tables require
a `[distribution]` table, and a daemon that has at least one starts the executor
host, which serves every listed workspace to the peers it pins. A daemon with no
`[workspaces]` starts no host.

The machine's own settings apply to every attached session: the `[tools]`,
`[workspace]`, `[lsp.<name>]`, `[jobs]` and `[secrets]` tables of this file, the
toolchain and code-mode seed it finds, and the helper it runs. A session's
scratch, blob and work directories are created under the daemon's state
directory, in `scopes/<session>`, and removed when the session's scope closes.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `root` | string | required | an absolute path with no `..` segment, naming an existing directory | The checkout served under this name. The daemon refuses to start when it is not a directory. |
| `mode` | string | `shared` | `shared` or `worktree` | `shared`: every session attached under this name runs in `root`, as before. `worktree` (protocol-change 095): each session gets its own linked Git worktree of `root` and its own branch `loom/<session id>`, created when the session first attaches. With `worktree` the daemon refuses to start unless `root` is the top of a non-bare Git repository whose `.git` is a directory (a primary checkout, not itself a linked worktree). |
| `base` | string | `HEAD` | a branch, tag or commit name; refused with `shared` | With `worktree`, the commit each new branch starts from, resolved in `root` when the worktree is created. A name that is empty, starts with `-` or holds a space or control character is refused. |

### Worktree workspaces

A workspace in `worktree` mode keeps each session's files apart. The tree is
`<state directory>/worktrees/<workspace>/<session id>`, outside `root`, so a tool
that walks `root` never sees another session's tree and `git status` in `root`
lists none. The executor creates the tree at the session's first attach and keeps
it across scope closes. A close removes the tree when `git status` finds nothing
in it except Loom's own `.codemode` directory, and leaves it, never touching its
files, when it holds changes. A reopen adopts a tree that was kept, and recreates
a removed one from the session's branch. The branch is never deleted: one
accumulates per session until you prune them with Git.

Deleting a session on the orchestrator does not reach the executor, so its tree
stays until you remove it. `loom executor release --worktrees --config PATH
[--state-dir PATH] [--helper PATH] [--force-session SESSION]...` settles the trees
the executor made under the rule of a close: a clean tree is removed, and a tree
with changes, or on a detached HEAD, is kept unless you name its session with
`--force-session`. `--config` is this executor's `loom.toml`. Stop the daemon
first, as for a scope release. The command never deletes a branch.

A tree is made with `git cow add` when a `git-cow` is beside the server or on the daemon's `PATH`, so it starts as a copy-on-write copy that includes the checkout's ignored files and build output, and with plain `git worktree add` otherwise. A dirty checkout makes `git-cow` decline (exit 2) and the tree is made with plain Git; on a file system without copy-on-write `git-cow` itself falls back to a plain copy. The log line `executor.worktree_not_copy_on_write` says why. There is no key for this. Any other `git-cow` failure fails the attach.

A first attach makes the tree, which checks out the whole repository. The
orchestrator keeps retrying an attach the executor answers "still preparing" for
`attach_within_s` seconds ([`[executors.<name>]`](#executorsname)), 30 unless set.
Time `git worktree add` once on the executor for the largest worktree workspace it
serves, and set `attach_within_s` to twice that.

The isolation protects against accidents, two agents editing one file or
switching branches under each other. It does not protect against a hostile model:
the linked worktree's Git directory and `root`'s `.git` are writable from the
tree, as `root` and its `.git` are writable in shared mode, so a session could
rewrite another session's refs or set a hook.

### A worktree for one session

A session in a folder on the daemon's own machine can ask for a worktree of its
own, whatever `loom.toml` says: this is a choice made when the session is
created, not a table. `loom --worktree [--base REF]` creates new sessions in a
linked worktree of `--workspace` (default the current directory), on a branch
`loom/<session id>` that starts from `REF` (default `HEAD`), and `loom run -p ...
--worktree [--base REF]` does the same for a headless run. The web view's new
session form has a Worktree checkbox beside the folder, off unless ticked.

The folder must be the top of a repository's main checkout: a directory with a
`.git` directory. A subdirectory of a repository, a linked worktree and a folder
that is not a repository are refused when the session is created
(`not_a_repository`), before anything is reserved. `--worktree` cannot be
combined with `--session` (an existing session keeps where it works), `--executor`
or `--pool` (an executor's workspace chooses its mode in its own `[workspaces]`
table above) or `--vm`.

The session's tools see the tree as their working directory, and its jail can
write the tree and the repository's Git directories, not the folder's files. The
session keeps the folder for display and grouping, and its record names the
branch. The tree is `<state directory>/worktrees/local-<digest of the
folder>/<session id>`. It follows the rules above: it is made when the session
first opens, kept across a stop and a reopen, removed when the session stops with
nothing uncommitted, and kept with its files untouched when it holds changes. The
branch is never deleted.

A kept tree is an ordinary linked worktree of your folder: `git worktree list`
shows it, and the daemon's log names the session (`daemon.session_worktree_kept`).
Reopen the session and close it clean to have it removed, or run `git worktree
remove <path>` yourself, and `git branch -d loom/<session id>` once the work is
merged. `loom executor release --worktrees` does not touch these trees, because it
settles only the workspaces an executor's `loom.toml` serves
([protocol-change 133](../protocol-change/133-session-worktree.md)).

## `[orchestrators.<name>]`

(From protocol-change 078.) Optional, read once when the daemon starts, like
`[executors.<name>]`. This is the table for a deployment with more than one
orchestrator. Each orchestrator keeps its own catalogue, and a session is created
on, and owned by, the orchestrator the client was connected to. A client that
connects to the other orchestrator and names that session gets no record there, so
the daemon asks the orchestrators listed here, over distribution, which of them
holds it. If one does, `sessions.get` and `sessions.open` answer `not_owner`,
naming that orchestrator and, when this table gives one, the address to connect
to; if none does, the answer is `not_found` as before, and if a listed
orchestrator cannot be reached the answer is `owner_unreachable`. Only the daemon's
owner is redirected. The daemon never connects a client to the other orchestrator
itself: the client needs that machine's own credential.

`<name>` is a lowercase letter, then lowercase letters, digits, `_` or `-`, at most
32 characters, and is the name a `not_owner` refusal carries. The grammar excludes `@`
and `#`, which a remote subagent's handle depends on. The table requires a
`[distribution]` table, because an orchestrator is a pinned peer, and two names may
not share a node. List each orchestrator on the other. A daemon with a
`[distribution]` table answers these questions for its peers whether or not it
lists any orchestrator itself; the table only says whom this daemon asks. A daemon
without `[orchestrators]` asks nobody.

Every row is also a value of `on` in `agent_spawn`, which starts a subagent on that
orchestrator instead of in the session. It is offered only in a session its owner
holds alone, and the other orchestrator's `[spawners.<name>]` table, below, is the
one authority: this table has no switch for it, and an orchestrator with no spawner
table for this machine refuses the spawn and says so. `loom deployment status` lists,
for each peer, whether this machine holds a row for it and a `[spawners.<name>]`
table for it, with that table's `seed`, and names the table to add here when only one
direction exists ([Spawning is one direction at a
time](distributed-setup.md#spawning-is-one-direction-at-a-time)); it changes nothing.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `node` | string | required | one of the `node` values in `[[distribution.peers]]` | The peer node that answers for this orchestrator. |
| `address` | string | none | `wss://<host>[:<port>]/v2/control`, or `ws://` for a loopback host, with no credentials, query or fragment | The control address a client passes to `loom --addr` to reach this orchestrator. A daemon binds loopback only, so this is whatever the operator exposes (a tunnel, a proxy). When absent, `not_owner` names the orchestrator and no address. |
| `checkout_executor` | string | none, and then a local session does not move here | an `[executors.<name>]` key of this daemon; given together with `checkout_workspace` | Where a session that works in a directory on this machine puts its checkout when it moves to this orchestrator (protocol-change 107, slice 4c). This daemon captures the directory, sends the state to this executor, has the executor check it out in a scope of its own, and closes the scope, and the other orchestrator then takes the session as it takes any session on that executor. The other orchestrator needs an `[executors.<name>]` of the same name that reaches the same machine. |
| `checkout_workspace` | string | none | a workspace name; given together with `checkout_executor` | The `[workspaces.<name>]` the executor serves that the checkout lands in. It must be in `worktree` mode: this daemon cannot read the executor's table, so the executor refuses a `shared` workspace or a name it does not serve when the move asks it, and the move ends with its words. |

### Moving a session that works in a directory on this machine

A session whose workspace is a directory on this machine moves only to an
orchestrator whose row names `checkout_executor` and `checkout_workspace`. The
directory is captured with its working tree (an uncommitted edit and an untracked
file arrive as one `Working snapshot` commit on the session's branch there), sent
to the executor, and checked out in a tree the receiver then finds. The directory
on this machine is not changed and is not written again for the session. The
directory must be the top of a primary checkout; a linked worktree is refused when
the move is asked for, and a repository the capture refuses (a submodule, LFS, a
shallow clone) ends the move with the reason. Without the two keys the move is
refused as it always was, and a session on an executor is unaffected by them. A daemon
that is a member of the session directory does not move such a session yet. See
[docs/architecture/distributed.md](architecture/distributed.md), "Moving a session
that works in a directory".

### Orchestrators that come from the ledger

(From protocol-change 086, phase 2.) A daemon that runs from a membership ledger and
is an orchestrator lists every orchestrator member it is linked to as if it had
written `[orchestrators.<name>]` for it, using the ledger's name and node and no
`address`. It asks them which holds a session it does not know, accepts a session
moved from them, and offers them to `sessions.move` and `agent_spawn`, and it does
so for a member enrolled after it started and stops for one that is revoked, with no
restart. A row you write replaces a derived row of the same name or the same
`node`; write one to give a ledger orchestrator an `address`.

A node whose ledger entry gives it a directory standing derives only the
orchestrators that have one too, because a directory member refuses an orchestrator
row for a node that is not a member. `[spawners.<name>]` is never derived: letting a
machine start subagents here is a decision the ledger does not make.

## `[directory]`

(From protocol-change 083.) Optional, read once when the daemon starts. It makes
the daemon a member of the session directory's Khepri cluster, which holds the
single authoritative record of which orchestrator owns each session on an
executor. Write the same table on every orchestrator and executor that is a member.
A daemon without the table is not a member and behaves exactly as described under
`[orchestrators.<name>]`. [docs/architecture/directory.md](architecture/directory.md)
describes what the cluster does.

The table requires `[distribution]`. A member starts distribution visible instead of
hidden, so the launcher boots its VM with `-kernel connect_all false`, which
`bin/loomd` and the release's `loomd` always pass with the TLS flags; a member VM
booted without it is refused. Every member must pin every other member in
`[[distribution.peers]]`, executors included. On a member daemon, every
`[orchestrators.<name>]` node must also be a member. The store keeps its data under
`<state root>/directory`. A new cluster is created once with
`loomd directory bootstrap` on one member; every other member joins on its own.

**With a membership ledger (`[distribution] ledger`) there is no `[directory]` table,
and a document that has both is refused.** The members are the ledger's active
members whose `directory` standing is `voter` or `learner`, and a daemon is a member
when its own entry says so. `loom distribution provision` gives the plan's
`directory` nodes the standing `voter`, and `enroll --directory voter|learner|none`
sets it for a later member (`none`, the default, suits a laptop; a `learner` reads
the directory locally and never counts toward the majority). The daemon reads the
seats when it starts to decide whether it is a member and whether each
`[orchestrators.<name>]` node is one, and again every two seconds while it runs: it
connects to the nodes the ledger seats, joins the cluster in its own seat, and, on
the Ra leader, removes the members the ledger unseats. `loomd directory bootstrap`
works from the ledger and requires it to seat this node as a voter. A count of voters
outside three to seven, or an even one, is logged as `daemon.directory_voters` and
not refused; `enroll` and `revoke` keep the count between three and seven.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `members` | array of strings | required | three to seven distinct node names: this daemon's own `[distribution] node` and `[[distribution.peers]]` nodes | The cluster's voting members, orchestrators and executors. An odd count is recommended: an even count is accepted with a warning, because it adds a member without letting the cluster survive one more failure. |

## `[spawners.<name>]`

(From protocol-change 084.) Optional, read once when the daemon starts, like
`[orchestrators.<name>]`. This is the table for a deployment in which a model on one
orchestrator, a laptop say, starts subagents on another, the box. It is written on
the box, and each table names one spawning orchestrator and the terms on which the
box will run its children. The box's table is the only authority: the spawning
daemon's `[orchestrators.<name>]` rows carry no spawn switch, and a box with no table
for the laptop refuses the spawn and says why. A daemon with no `[spawners]` table
accepts no spawns.

Every child of one spawning session runs in a delegate session that this daemon
creates on the spawner's first spawn, placed as the table says. The limits bound an
honest spawner and a model that spawns too much. They are not a security boundary: a
spawner is a pinned distribution peer, which is fully trusted. The table is separate
from `[orchestrators.<name>]` so that a spawner needs only to be a pinned peer;
under a Khepri directory, every orchestrator a member daemon lists must itself be a
member.

`<name>` is a lowercase letter, then lowercase letters, digits, `_` or `-`, at most
32 characters. The table requires a `[distribution]` table, and two names may not
share a node. Exactly one placement is required: `executor` with `workspace`, `pool`
with `workspace`, or `directory` alone. The daemon refuses a table whose
`default_within_s` is above `max_within_s`, and one whose `retain_s` is below
`max_within_s`, so that a delegate session past retention holds no child that could
still be running.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `node` | string | required | one of the `node` values in `[[distribution.peers]]`, used by no other spawner | The spawning orchestrator's node. A message is judged by the table whose node it came from. |
| `executor` | string | one placement is required | the name of an `[executors.<name>]` table, or in ledger mode the name the ledger gave an executor | Place every delegate session on this executor. Needs `workspace`. |
| `pool` | string | one placement is required | the name of a `[pools.<name>]` table | Place every delegate session on a member of this pool. Needs `workspace`. |
| `directory` | string | one placement is required | an absolute path with no `..` segment | Place every delegate session in this directory on this machine. Does not take `workspace`. |
| `workspace` | string | required with `executor` or `pool` | 1 to 128 bytes with no `/` and no NUL | The workspace name registered on the executor or the pool's executors. |
| `profile` | string | required | the name of a `[profiles.<name>]` table | The profile that seeds every delegate session, so this daemon's catalogue, roles and pricing apply. |
| `tools` | array of strings | every built-in tool except `remember`, the `peer_*` tools and the `schedule_*` tools, and except `agent_spawn` when `max_depth` is 1 | a nonempty array of distinct tool names | The ceiling on a child's tools. A child's tools are narrowed by its request and by its parent's own set, and never widened past this list. The default ceiling includes `agent_spawn` exactly when `max_depth` is above 1. A list you write is used as written, so with one a child can spawn only if `max_depth` allows it and the list names `agent_spawn`. |
| `max_depth` | integer | 1 | at least 1 | The deepest child allowed, counting the spawning orchestrator's own strand as depth 0, so a child here is at depth 1. One means children may not spawn. With 2 or more, a child below the limit keeps `agent_spawn` and may start children of its own, in its delegate session and on the orchestrators `spawn_on` lists. Every spawn in the delegate session is judged by this figure, and a child at the limit loses the spawn tool. |
| `spawn_on` | array of strings | none | distinct `[orchestrators.<name>]` keys of this daemon; needs `max_depth` above 1 | The other orchestrators on which a child of this spawner may start a child of its own (from protocol-change 084, phase 4). This daemon is then the spawner there, so the other orchestrator needs a `[spawners.<name>]` table for this daemon's node, and its own limits apply. A grandchild's deadline is cut to what its parent's deadline leaves, and when the spawning orchestrator releases the parent session, this daemon releases the grandchildren in turn. An orchestrator not in the list is not offered and is refused. Without the key, children spawn nowhere else. |
| `max_sessions` | integer | 4 | 1 to 16 | The delegate sessions this spawner may hold. Sixteen is the number of scopes an executor admits. |
| `max_within_s` | integer | 14400 (4 hours) | at least 1 | The longest deadline a spawn may ask for, in seconds. A longer request is refused, not shortened. |
| `default_within_s` | integer | 1800 (30 minutes) | 1 to `max_within_s` | The deadline a spawn gets when it names none, in seconds. |
| `retain_s` | integer | 604800 (7 days) | at least `max_within_s` | How long a delegate session with no message from its spawner is kept before the sweep deletes it, in seconds. A spawner whose table is removed has its sessions deleted at the next sweep whatever their age. |
| `idle_close_s` | integer | 3600 (1 hour) | at least 1 | How long a resident delegate session with no running child and no message from its spawner stays open before the hourly sweep closes it, in seconds. Closing frees the executor scope the session holds and deletes nothing: the next spawn or join reopens it, and pays the open again. |
| `token_budget_per_day` | integer | none (unmetered) | at least 1 | The tokens, input plus output, that every child of this spawner may use over a rolling day of 24 hours. A spawn is refused with `token_budget_per_day` named once the day's total has reached it. Children already running are not stopped by it. |
| `child_token_budget` | integer | none (unmetered) | at least 1 | The tokens one child may use. A child is stopped, with its outcome recorded as spent, after the request that takes it to the budget, so it can overshoot by one request. |
| `max_per_day` | integer | none (unmetered) | at least 1 | The spawns admitted for this spawner over a rolling day. A new spawn is refused with `max_per_day` named once the day's count has reached it. A resent spawn that finds its child already started is answered with that child and is not counted. |
| `approval_ceiling` | table | none (no ceiling) | a [`[spawners.<name>.approval_ceiling]`](#spawnersnameapproval_ceiling) table | What the spawning orchestrator's operator may approve for a child that asks for more than its sandbox allows (protocol-change 089). With no table, a delegate session counts as unattended and a refused call settles in band, as it always has, and no decision from the spawner is accepted. With a table, a refused call is held open while the spawner's node is connected, the spawner's operator is asked, and a decision is accepted only if every grant it carries is inside the table. |
| `transcript` | string | `"hidden"` | `"visible"` or `"hidden"` | Whether the spawning orchestrator may read its children's transcripts here, one bounded page at a time (protocol-change/090). With `"hidden"` a request for one is refused and the spawner sees a child's result, notes and glances and nothing of its working. The transcript is recorded on this machine and may hold what its tools returned, so it is this daemon's owner who allows it. |
| `seed` | string | `"none"` | `"none"` or `"workspace"` | Whether a child of this spawner may start from the spawning orchestrator's workspace (protocol-change/107). With `"none"` a spawn that names a state is refused with a reason that names `seed`, and nothing is stored. With `"workspace"` the spawner may send the state of the workspace its parent session works in, which this machine keeps in its state store for a week. A spawner placed on a `directory` applies it into a repository of its own under that directory before the child starts. A spawner placed on an `executor` or a `pool` gives each seeded child a delegate session of its own, sends the state to that executor and has it checked out as the child's worktree before the child's first turn; that needs the executor's workspace to be `mode = "worktree"`, and a `shared` workspace is refused with a reason that names the mode. A `loom vm` guest writes its workspace with no `mode`, so it is `shared` unless it was made with `loom vm up --workspace-mode worktree`, which writes `mode = "worktree"` and `base = "HEAD"` into the guest's `[workspaces.<name>]` and keeps it across later `up` and `ensure` runs. Each such child counts against `max_sessions` until it settles, so size that cap for the children in flight, one more for the spawner's shared session. The spawning side's model may ask for less than this key allows and never for more. |
| `top_level` | table | none (no top-level sessions) | a [`[spawners.<name>.top_level]`](#spawnersnametop_level) table | Lets the spawning orchestrator's page start sessions of its own here and drive them (protocol-change 094). With no table, every message of the relay is refused with `TopLevelOff`. |

## `[spawners.<name>.approval_ceiling]`

(From protocol-change 089.) Optional, written on the box inside a
`[spawners.<name>]` table, and read with it when the daemon starts. A child that
runs here can ask for more than its sandbox allows: write access to a directory, a
host on the network, an environment variable. Nobody is attached to a delegate
session, so without this table the child's call settles on the refusal. With it,
the refused call is held open for as long as the spawner's node is connected, the
operator on the spawning orchestrator is shown the request, and the box accepts
their decision only if every grant in it is inside the ceiling. A decision that
names anything wider is refused (`outside the spawner's approval ceiling`) and the
request stays pending for the owner of this machine, who can still attach to the
delegate session and answer it.

There is one key for each kind of grant. A key that is absent admits nothing of its
kind, and a table with no keys asks the operator and admits nothing. The ceiling
binds an honest spawner, like the rest of the spawn policy: it stops a mistaken
approval, and a compromised peer does not have to send the message it judges.

An operator on the spawning side may approve a grant for one call (once) or for the
rest of the delegate session (session). A session approval is remembered in the
delegate session and is honoured by every later call of that parent's children on
this machine, and by no other session. It is checked against the ceiling again each
time the delegate session opens, so narrowing the ceiling and restarting the daemon
revokes what the old ceiling let through.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `writable_roots` | array of strings | none | absolute paths with no `..` or `.` segment | A writable root may be granted if it is one of these paths or under one, compared on a path segment (`/srv/work` admits `/srv/work/a` and not `/srv/workshop`). |
| `readable_roots` | array of strings | none | absolute paths with no `..` or `.` segment | A readable root may be granted under one of these paths. A path that is writable under `writable_roots` may be read as well. |
| `network` | string or array of strings | none | `"any"`, or host globs: a bare host name, `*.domain.tld`, or `*` | `"any"` admits unrestricted network. A list admits a proxy grant whose every allowlist entry is in it, compared as the `[tools]` `allow` entries are. An entry written as `host:443`, from before a proxy grant named hosts without a port, is read as `host`; any other port is refused. |
| `env` | array of strings | none | environment variable names | These variables may be added to the allowlist. |
| `limits` | table | none | any of `cpu_s`, `wall_s`, `mem_bytes`, `pids`, `fsize_bytes`, `output_bytes`, each a positive integer | A limit may be raised up to the value listed. A request for unlimited (`0`) is never admitted. |
| `scratch` | array of strings | none | `"tmpfs"`, or absolute paths | The scratch choices that may be granted: a fresh tmpfs, or a host path at or under one of the listed paths. |

## `[spawners.<name>.top_level]`

(From protocol-change 094.) Optional, written on the box inside a
`[spawners.<name>]` table, and read with it when the daemon starts. It lets the
spawning orchestrator's page, the laptop's, start sessions here that are not the
children of any session it runs, and read, message, stop, archive and decide the
requests of the ones it started. The agent of such a session runs on this
machine. Where its tools run is a placement the table offers: a workspace on an
executor, a workspace in a pool, or a folder this daemon remembers. The browser
talks only to the laptop. This daemon sends nothing on its own, and the laptop
asks for the sessions it started each time a page needs them.

The table bounds an honest spawner and a mistaken page. It is not a security
boundary against a compromised peer: a pinned distribution peer is fully trusted
(see protocol-change 094, "Security argument"). A session is relayed when the
laptop's request created it. A message about any other session, including one the
owner of this machine started, is refused with `NotRelayed`.

A table with no keys is present and offers nothing: the laptop sees an empty list
of placements. The daemon refuses a name that is not configured on this machine, a
`folders` value other than the two below, a `max_sessions` outside 1 to 64, and
any key it does not know.

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `executors` | array of strings | none | distinct names of `[executors.<name>]` tables, or in ledger mode names the ledger gave an executor | The executors whose registered workspaces the page may pick. |
| `pools` | array of strings | none | distinct names of `[pools.<name>]` tables | The pools whose registered workspaces the page may pick. |
| `folders` | string | `"recent"` | `"none"` or `"recent"` | `"none"` offers no folder on this machine. `"recent"` offers only the folders this daemon remembers, and each is judged again by the folder checks of protocol-change 074 when the session is created. |
| `profiles` | array of strings | every `[profiles.<name>]` | distinct names of `[profiles.<name>]` tables | The profiles a relayed session may start with. Models are this daemon's catalogue. |
| `max_sessions` | integer | 8 | 1 to 64 | The relayed sessions of this spawner that are not archived. Archiving one frees its place. A session that was reserved and never finished still counts until it is deleted on this daemon's own page. |
| `max_per_hour` | integer | 10 | at least 1 | Creations over a rolling hour, counted on this daemon. The laptop's page has its own allowance of the same size. |
| `approval_ceiling` | table | none (no deciding) | a table with the keys of [`[spawners.<name>.approval_ceiling]`](#spawnersnameapproval_ceiling) | What a decision from the laptop's page may grant to a relayed session. With no table the page shows the session's requests and cannot decide them, and the request stays pending for this daemon's own page. |
| `page` | string | `"live"` | `"live"` or `"paged"` | (From protocol-change 108.) How the laptop's page draws a relayed session. `"live"` serves it the full session page: this daemon attaches to the session's gateway for the page, queues the frames the gateway writes in a bounded numbered queue, and the laptop pulls them with a long poll and sends its lane's frames back. Streaming, folds, diffs, strands, "allow for the session" and steering work as on this daemon's own page, and a decision still goes through `approval_ceiling` and nothing else. `"paged"` refuses the live page with `NotOffered(page, live)`, and the laptop draws the transcript page of protocol-change 094. An older laptop never asks for the live page, so `"live"` costs it nothing. |

With `page = "live"`, a spawner holds at most eight feeds at once, and each takes
one of this daemon's connection permits. A feed ended by a lapse keeps its place for
one more lease (15 seconds) so a late poll learns why, so a laptop that attaches
again at the cap is refused for up to that long. A feed's permit is charged what a
feed can hold, which is its unacknowledged queue (1,048,576 bytes), one partly
received frame (12,582,912), one answer being built (1,048,576) and one piece being
read (786,432), and, when the last piece arrives, the whole frame joined from its
pieces while the pieces are still referenced (a second 12,582,912), 28,049,408 bytes
in all. Eight feeds therefore take 224,395,264 of the default
`max_reserved_message_bytes` of 536,870,912, about 42 percent,
and leave room for the owner's own control socket and pages. A frame from the laptop
arrives in pieces of at least 196,608 bytes and a last piece, at most 64 pieces for
the 12,582,912-byte frame bound. A feed is a gateway
attachment as this machine's owner at the Operator authority, so it shows the page
what this daemon's own operating page would show, and the commands it forwards are
a closed list: prompts, steers and aborts to any strand of the session, the reads
the page needs, and decisions judged by `approval_ceiling`. A fork, a compaction,
a model or profile change, the goal commands, proposals, memory, schedules and
evolution are refused with the words "not offered to a page on another
orchestrator". A spawner with no `approval_ceiling` is not counted as someone
attached, so a refused call in its session settles in band, as it does with nobody
on this daemon's own page, and the request stays pending here.

## Provisioning a deployment

The tables above are what a node reads. Writing them for every machine by hand,
with a matching certificate, pin and cookie, is what `loom distribution` does
for you. It is a subcommand of `loom` that is forwarded to `loomd` the way
`loom ext` is, it is also `loomd distribution`, and `dist` is short for
`distribution` in both (`loom dist install node.loombundle`). It needs no
openssl and no script: the certificates are minted by the Erlang runtime the
daemon already runs on.

The flow has three steps. Provision once, on any machine. Copy each bundle to its
machine. Install it there.

```sh
loom distribution init plan.toml            # write an example plan
loom distribution provision plan.toml out --passphrase-file pass.txt   # mint everything, sign a ledger, write out/
scp out/devbox.loombundle devbox:           # a secure channel; see below
ssh devbox loom distribution install devbox.loombundle
```

`provision` writes `out/<node>.loombundle` (mode 0600) for each node and
`out/system.json`. A bundle holds the node's private key and the deployment's
cookie, so copy it only over a channel you trust, and delete it after installing.
`system.json` holds no private material: each node's role, Erlang node name,
host, port, certificate pin, peers, executors and workspaces. `loom distribution
show out` prints it as a table. `provision` refuses a directory that already
holds files unless you pass `--force`. By default it signs a membership ledger
(`out/ledger.log`, and in every bundle) and seals the certificate authority's key
under a passphrase in `~/.loom/authority/<deployment id>`, asking for the passphrase
on the terminal or reading `--passphrase-file PATH`; `loom distribution provision`
cannot ask, so it needs `--passphrase-file`, `--drop-authority` (keep no key, and
the ledger can never change) or `--static`. With the key kept, `loom distribution
enroll`, `renew` and `revoke` add, replace and remove nodes without provisioning
again, and `log` and `import` read the ledger and carry it to a node. `provision
--static` writes bundles that list their peers and discards the key, so every change
means provisioning again and reinstalling every bundle with `--force`. A plan
with a session directory is provisioned either way; with a ledger its directory
members are voters in it, and `enroll --directory voter|learner|none` seats a later
member. Certificates are valid for five years and the
authority for ten.

`revoke NAME [--reason TEXT] [--force] [--wait SECONDS]` checks three things before it
signs. It checks the link graph: it refuses a revoke that would leave an executor
with no orchestrator linked to it, or cut members off from the rest. It also asks the
deployment what the revoke would strand. The daemon the command talks to asks each
orchestrator it is linked to, and itself, how many sessions its catalogue owns and
how many are placed on each executor. Revoking an orchestrator is refused while it
owns sessions, and revoking an executor while an orchestrator linked to it has
sessions placed on it. An orchestrator that does not answer is unknown, not empty,
so a laptop that is off cannot be revoked without `--force`, and neither can any
member when no daemon is reachable. It also refuses a revoke of a session directory
voter that would leave fewer than three. `--force` skips all three checks. The refusal
lists whichever of the link-graph concerns, the sessions and the voter count apply, and
signs nothing. Revoking
deletes no session, and enrolling the same name again restores access. Archived
sessions are not counted.

`install BUNDLE [--home DIR] [--config PATH] [--force]` runs on the node's machine
and does everything the daemon needs before it starts:

- It validates the bundle: well formed, a role that carries only its own tables,
  a certificate that chains to the CA and is not expired, a key that belongs to the
  certificate, the node name as the certificate's only DNS name with an `@`, and a
  cookie the daemon accepts.
- It writes `ca.pem`, `cert.pem`, `key.pem` (mode 0600) and `dist.options` into a
  private directory: the plan's `bundle_dir`, or `<home>/.loom/distribution`.
- It writes the cookie to `<home>/.erlang.cookie`, where `home` is `--home` or
  `$HOME`. A different cookie already there is refused, because Erlang reads that
  one file for every distributed node you start; `--force` replaces it.
- It merges `[distribution]`, its `[[distribution.peers]]` rows (or, from a ledger bundle, a `ledger` key and the ledger file beside the credentials) and the role tables
  (`[executors.<name>]` on an orchestrator, `[workspaces.<name>]` on an executor)
  into `--config`, which defaults to `<home>/.loom/loom.toml`. Every other table
  and comment stays as it was. A table that already exists with different values is
  refused; `--force` replaces exactly the tables the bundle owns.
- It prints the command that starts the daemon, with `LOOM_DISTRIBUTION_OPTFILE`
  set.

Nothing is written unless every destination is acceptable, and installing the same
bundle twice changes nothing the second time. No command prints a key, a cookie or
a certificate.

### The plan

A plan is a TOML or JSON file, chosen by its extension, and both spellings mean the
same thing. The JSON form has the same keys, with a top-level `node` array.

```toml
[[node]]
name = "laptop"                              # bundle name
role = "orchestrator"
erlang_node = "loom@laptop.example"
host = "laptop.example"
listen_port = 4370
bundle_dir = "/Users/me/.loom/distribution"
executors = ["devbox"]

[[node]]
name = "devbox"
role = "executor"
erlang_node = "loom@devbox.example"
host = "devbox.example"
listen_port = 4370
bundle_dir = "/home/me/.loom/distribution"
[node.workspaces]
repo = "/home/me/src/loom"
```

| Key | Type | Required, default | Allowed values | Meaning |
| --- | --- | --- | --- | --- |
| `name` | string | required | lowercase letter, then lowercase letters, digits, `_` or `-`, at most 32; unique | The bundle's name, and for an executor its `[executors.<name>]` key on every orchestrator that uses it. |
| `role` | string | required | `orchestrator`, `executor` | What the daemon does. |
| `erlang_node` | string | required | the `distribution.node` form; unique | The Erlang node name, which becomes the certificate's exact node name. |
| `host` | string | host of `erlang_node` | DNS name or address | Also a name in the certificate, for the TLS host name check. |
| `listen_port` | integer | any free port | 1 to 65535 | The fixed distribution port. Two nodes on one host need different ports. |
| `bundle_dir` | string | `<home>/.loom/distribution` | absolute path | Where that machine's credential files go. |
| `executors` | list of strings | none | names of executor nodes | Orchestrators only. The executors this node uses. |
| `workspaces` | table of name = root | none | name of 1 to 128 bytes with no `/`, absolute root | Executors only. The workspaces it registers. |
| `spawners` | table of `<name>` tables, each with `profile`, `executor`, `workspace` | none | `<name>` is another orchestrator of the plan; `profile` is a profile name; `executor` is one of this node's `executors`; `workspace` is one that executor registers | Orchestrators only. Lets the named orchestrator start sessions here. The bundle writes `[spawners.<name>]` with that placement and profile, and a `[spawners.<name>.top_level]` table offering the same executor and profile, so the named orchestrator's page can start and read sessions here. The plan does not define the profile, so this node's `loom.toml` must have `[profiles.<profile>]`, or the daemon refuses its file. |

Every orchestrator peers with the executors it uses and with every other
orchestrator, and each executor peers with the orchestrators that use it, always in
both directions. An executor that no orchestrator uses, and an orchestrator with no
peer, are errors. Unknown keys are refused.

A bundle made with `--static` also writes an `[orchestrators.<name>]` row on each
orchestrator for every other orchestrator it peers with, using the plan's name and
node, so a session can move between them with no edit. Those rows carry no
`address` and no `checkout_executor`; a session that works in a directory still needs
the two checkout keys added by hand, and a later install of a bundle that writes the same
row refuses it without `--force`, which drops those keys. A ledger bundle writes no rows, because the daemon
derives them from the ledger (see [Orchestrators that come from the
ledger](#orchestrators-that-come-from-the-ledger)).

A plan may also name, in a top-level `directory` list of node `name`s, the members
of a session directory (`[directory]` above): three to seven distinct nodes,
including every orchestrator, because a member refuses an
`[orchestrators.<name>]` peer that is not a member. Provisioning with `--static`
then peers every member with every other member, executors included, and writes
the `[directory]` table into each member's bundle. Provisioning with a ledger (the
default) makes the listed nodes voters in the ledger, links them to one another
through it, and writes no `[directory]` table. `directory` comes before the first
`[[node]]`:

```toml
directory = ["laptop", "desk", "devbox"]
```

## Releasing an executor's stuck scope

An executor keeps one scope for each session whose checkout it holds. When a
session closes and the executor cannot prove that every process of the scope has
exited, the scope records unknown cleanup and the executor refuses every later
open of that session. The executor never decides on its own that those processes
are gone. After an executor daemon restarts this happens to every session that
closes before its next tool call, because the new daemon has no workspace for the scope to retire. A daemon
that ends in the middle of a close leaves the scope closing, which is refused in
the same way. Each such scope holds one of the executor's sixteen slots for scopes
that are not cleanly closed.

`loom executor release --worktrees` is the other form of the command, for the Git
worktrees of a [worktree workspace](#worktree-workspaces); it is described there.

`loom executor release SESSION [--processes-gone] [--state-dir PATH]` is the operator's override. It
is also `loomd executor release`. Run it on the executor, with the executor daemon
stopped: it opens the daemon's ledger at `<state-dir>/exec-ledger.db` (the state
directory defaults to `~/.loom`), and it refuses to start while a daemon holds that
state directory. It closes a closing scope, or one with unknown cleanup, as having
every child retired, and records the release in the ledger with the state the scope
was in and the time. It refuses a scope that is open, because its session may be
running, and a scope that is already closed cleanly. `SESSION` is the orchestrator
session id that the refused open names. The session's next open reopens the scope.
Check first that nothing from the session still runs on the machine, because the
command trusts you on that point and nothing else does.

A scope can also stay open after its session is gone. The orchestrator's close
at shutdown reaches an executor that is stopping too and goes unanswered, and
nothing closes the scope afterwards. `--processes-gone` lets the command release
an open scope. It says that the executor is stopped (the command refuses to run
otherwise) and that the orchestrator which owned the session no longer runs it, so
no process of the session remains on the machine. The scope is closed as having
every child retired, as for any release, and the record keeps `open` as the state
it was in. A session that still exists reopens at the next incarnation on its next
open. Do not use the flag for a session that is running. A scope that holds a
worktree keeps its record and its tree; the command prints the path, and
`--worktrees` removes a tree with no changes, and a tree with changes needs
`--force-session SESSION`.

The command holds the state directory's daemon reservation while it runs and leaves
that record behind when it exits. A daemon started during the release is refused
and has to be started again, and `loom` may report that the daemon is still
starting until the next daemon starts.

## What this file does not configure

- **Hooks.** Claude-compatible hooks are read from `~/.claude/settings.json`, the
  workspace's `.claude/settings.json` and `.claude/settings.local.json`. A `hooks`
  table in `loom.toml` is refused. See
  [hooks compatibility](architecture/hooks-compat.md).
- **Goals.** There is no goals table. See [goals](architecture/goals.md).
- **Compaction.** It is set by the `LOOM_COMPACTION`, `LOOM_COMPACTION_RESERVE`
  and `LOOM_COMPACTION_KEEP_RECENT` environment variables. See
  [compaction](architecture/compaction.md).
- **Helper pool and disabled tools.** `LOOM_HELPER_POOL` and
  `LOOM_DISABLE_TOOLS`, environment variables read by the daemon. Governed
  evolution has no tool to disable, so the reserved name `evolution` in
  `LOOM_DISABLE_TOOLS` withholds `cap/evolution` from a source session's code
  mode instead.
- **Executor scope limit.** `LOOM_EXECUTOR_MAX_SCOPES`, an environment variable
  read by a daemon that serves `[workspaces.<name>]`: the most scopes the executor
  admits that are not cleanly closed, 16 when unset. An executor at its limit
  refuses a further session's attach, which is what a pool moves past.
- **Daemon flags.** `--state-dir`, `--owner-name`, `--helper`,
  `--codemode-seed`, `--codemode-seams`, `--best-effort` and
  `--full-enforcement` are flags with no table. `--bind`, `--capacity` and
  `--ui` have tables whose value the flag outranks. Run `loomd --help`.

## Common setups

### One provider

A single model, no fallback. This is the smallest valid file: `[models]` with one
entry and a `[roles]` table that routes `main`.

```toml
[models.opus]
dialect = "anthropic"
api_key_env = "ANTHROPIC_API_KEY"
model_id = "claude-opus-5"
context_window = 1000000
max_output_tokens = 32000

[roles]
main = ["opus"]
```

With no `subagent` or `summarize` route, a spawned child inherits its parent's model and summaries use `main`.

### Several providers with roles

A cheap model for subagents and summaries, a strong one for the main strand, and a
second provider as the fallback when the first rate-limits.

```toml
[models.opus]
dialect = "anthropic"
api_key_env = "ANTHROPIC_API_KEY"
model_id = "claude-opus-5"
context_window = 1000000
max_output_tokens = 32000

[models.flash]
dialect = "gemini"
api_key_env = "GEMINI_API_KEY"
model_id = "gemini-3.8-flash"
context_window = 1048576
max_output_tokens = 65536

[roles]
main = ["opus", "flash"]
subagent = ["flash"]
summarize = ["flash"]
```

The fallback is walked only on a retryable failure, and never after a settled
response. Add `[models.<name>.pricing]` tables to see cost in the ledger.

### Profiles

One file, two model sets. A profile names only the roles it changes.

```toml
[profiles.cheap.roles]
main = ["flash"]

[profiles.review.roles]
main = ["opus"]
advisor = ["flash"]
```

Start a session with `loom --model-profile cheap`, or switch a running one with
`/profile cheap`. Roles a profile omits keep the `[roles]` chain.

### A Go module mirror

Jailed `go` commands use a private cache per workspace and download modules into
it. A mirror offers the host's module cache read-only so the first build does not
download everything again.

```toml
[workspace]
go_module_mirror = "/home/me/go/pkg/mod"
go_cache_limit_mib = 20480
```

The directory must hold `cache/download`, which is what `go env GOMODCACHE`
prints on most hosts.

### A jail network

Network is independent of read scope. For an offline, workspace-only jail:

```toml
[workspace]
read_scope = "workspace"
mounts = [{ path = "/srv/datasets", access = "ro" }]

[tools]
network = "off"
```

To let the shell reach named hosts and nothing else, route egress through the
helper's proxy. The two lists are one mechanism: a named `allow` is
default-deny, and `allow = ["*"]` with a `deny` is default-allow with exceptions.

```toml
[tools]
network = "proxy"
allow = ["github.com", "*.githubusercontent.com"]
deny = ["gist.github.com"]
```

For the default posture with `gh` working inside the jail, keep `network = "full"`,
add the host's tool directory to `path`, and fetch the token from the keychain:

```toml
[tools]
network = "full"
path = ["/opt/homebrew/bin"]
env = ["GH_TOKEN"]

[secrets]
GH_TOKEN = { command = ["gh", "auth", "token"] }
```

The same two settings are available as `loomd --read-scope workspace --network
off`, and the flags win over the file.
