# Setting up a distributed Loom

A distributed Loom splits one session across two machines. One machine runs the
agent loop and the other runs the tools against your files. This page shows how
to set that up, in the order you would do it.

The design is in [the distributed runtime note](design-notes/distributed-runtime.md)
and [protocol-change/078](../protocol-change/078-distributed-runtime.md). You do
not need either to follow this page.
[The architecture page](architecture/distributed.md) explains how the parts fit
and what the system does under each failure, which helps when a step below
fails for a reason this page does not list.

## How to read the status marks

Each procedure carries a mark that says how far to trust it.

| Mark | Meaning |
|---|---|
| **Verified** | Observed in a named run, with the result described. The run is named at the mark. |
| **Pending** | Written from the code and its tests. Not observed in a named run on this commit. |
| **Not run** | Depends on your network or operating system, and nobody has run it. |

There is one run behind the **Verified** marks, the cross-host run on candidate
commit `193dbd8db`. It joined a Mac and a Linux box over SSH tunnels and has
three parts:

- **First attempt:** no tunnel, so the Mac could not reach the box. It observed
  the failure path of section 7.
- **Direction A:** the orchestrator on the Mac and the executor on the Linux box.
- **Direction B:** the orchestrator on the Linux box and the executor on the Mac.

All three minted their credentials with `scripts/distributed/mint-fixture.sh`,
and drove sessions over the control protocol with a scripted model provider. None
used `loom distribution provision` or `install`, the terminal or the web page.

A second run covers those, the local provisioning run on commit `46a3d0112`. It
ran on one Mac, with the orchestrator and the executor as two daemons under
separate home directories on the loopback address. It followed sections 3, 4, 7
and 8 literally: `init`, `provision`, `show` and `install`, the start commands
that `install` prints, a scripted model provider, a remote session created from
the terminal and from the web page, and the checks of section 8. It could not
observe anything that depends on two machines, such as a host name that differs
between the two roles, a tunnel or a firewall, so those marks stay with the
cross-host run or stay **Pending**.

The cross-host run was repeated on commit `61429be82` with the same two
directions and the same tunnels, this time from `provision` and `install --home`
on both machines, with direction B's orchestrator started dial-only as section 5
now describes. Every check passed in both directions, including a partition held
past the end of the call (section 7). The marks below still name the run that
first observed each step.

A third run covers section 6, the Compose run on commit `caf8bfcac`. It ran on a
Linux x86_64 box with Docker 29.1.3 and Compose 2.40.3. It built the image from the
commit, followed section 6 command by command in both postures, and created
remote sessions over the control protocol with a scripted model provider that ran
`fs_write`, `fs_read`, `bash` and `git` on the executor. It did not use a real
model, a terminal prompt or the web page.

A fourth run covers Quick start D in section 7, the state-transport drive for loom
#1137 on commit `5f4ebffa5`. It ran on one Mac, with two orchestrators as two
daemons under separate home directories on the loopback address, and a scripted
model provider. It followed `provision`, `install --home` and the configuration of
that quick start, handed a workspace with uncommitted edits to a child on the other
daemon, and took the child's commits back. It also moved a 100 MiB bundle and killed
the receiving daemon part way through it. It did not use a real model, the terminal
or the web page, and the link was the loopback address.

Steps that an earlier edition of this page ran on one machine, and that no run
repeated, are also **Pending**.

## 1. The two roles

Both roles are the same release. A node's configuration decides which role it
plays.

| | Orchestrator ("brains") | Executor ("hands") |
|---|---|---|
| Runs | The agent loop, approvals, budgets | Tools, shell commands, language servers, code mode, background jobs |
| Holds | The conversation database (SQLite), session catalogue, approvals and grants, provider API keys, your `~/.loom` and user-level hooks | The checkout (files, `.git`, uncommitted edits), toolchains and caches, the sandbox, the record of tool calls in flight |
| Talks to | Clients (terminal, web), the model provider, the executor | The orchestrator only |
| Configured with | `[distribution]` and `[executors.<name>]` | `[distribution]` and `[workspaces.<name>]` |

Either machine can play either role. A laptop can be the orchestrator with a
Linux box as the executor, or the reverse. One machine can run both, as in the
first quick start.

The rule behind the table: settings that name a path on a machine live on that
machine. The orchestrator never reads the executor's disk, and the executor
never opens the conversation database.

The two nodes connect over Erlang distribution inside TLS. A connected node has
the full power of an Erlang node on the other side, so only join machines you
administer.

## 2. Before you start

You need:

- The same Loom release on both machines (`loomd`, and `loom` for clients). See
  [running Loom](running.md) for installing it, or build from a checkout. The
  commands below say `loomd` and `loom`; from a checkout, use `bin/loomd` and
  `bin/loom`. A checkout builds them, the sandbox helper and the code-mode seed
  with:

  ```sh
  make codemode-seed server-shipment tui-shipment sandbox
  install -m 0755 packages/sandbox/loom-exec bin/loom-exec
  ```

  `bin/loomd` finds `bin/loom-exec` beside it, which is what an executor needs to
  run commands. Build `bin/loom` from the same commit as `bin/loomd`: the terminal
  warns that the daemon build differs from its own when the two commits differ.
- A network path from the orchestrator to the executor. Only the orchestrator
  dials. Section 5 says which ports.
- For the Docker quick start, Docker with the Compose plugin and an x86_64
  Linux host. See [the Docker guide](docker.md) for why.

Node names matter. A node is named `name@host`. The host part must contain a
dot, so use a DNS name (`box.example.com`), a Tailscale name, or an IP address
(`10.0.0.5`). The orchestrator dials the host part of the executor's name, and
that same host is a name in the executor's certificate, so the address you put
here must be the address the orchestrator really connects to. Section 5 uses
this for tunnels.

## 3. Create the credentials

Every node gets a certificate signed by one private authority that `provision`
creates, and every node learns whom it may trust. A node accepts a peer only if
the certificate chains to that authority, hashes to the peer's pin (the SHA-256
fingerprint of its certificate), and names exactly that peer's node name. All
nodes share one cookie.

By default the list of whom a node may trust is a signed membership ledger
([protocol-change/086](../protocol-change/086-membership-ledger.md)), and
`provision` keeps the authority's key, sealed under a passphrase, so that you can
add, replace and remove nodes later without provisioning again (section 3a).
`provision --static` is the older mode: each bundle lists its peers' pins, the
key is discarded, and any change means provisioning again and installing every
bundle with `--force`. The quick starts in sections 4 to 6 use `--static`, which
is what the runs behind their **Verified** marks used.

You do not make these by hand. `loom distribution` does it, in three steps: write
a plan, provision it once, and install one bundle per machine. (`loom dist` is a
shorthand for `loom distribution`; this page uses the full form.) It needs no
`openssl`, because the Erlang runtime mints the certificates.

**Verified** (local provisioning run `46a3d0112`: `init`, `provision`, `show` and
`install` for one orchestrator and one executor, then both daemons started from
the files `install` wrote). The cross-host run used `mint-fixture.sh` instead (see
the end of this section). The files are the same.

Write an example plan:

```sh
loom distribution init plan.toml
```

Success prints `wrote /…/plan.toml` and a line that names the next command.
`init` refuses to overwrite an existing file. Edit the plan to name your nodes. A plan lists each node, its role, its
Erlang node name, and for an executor its workspaces (a short name and an
absolute path on that machine). This one has a laptop orchestrator and a Linux
box executor:

```toml
[[node]]
name = "laptop"
role = "orchestrator"
erlang_node = "orch@10.0.0.1"
executors = ["box"]

[[node]]
name = "box"
role = "executor"
erlang_node = "exec@10.0.0.2"
listen_port = 9100

[node.workspaces]
proj = "/home/me/src/myproj"
```

`name` is the bundle name, and for an executor it is also the
`[executors.<name>]` key on the orchestrator, which clients pass as
`--executor`. [The configuration reference](configuration.md#provisioning-a-deployment)
lists every plan key.

Then mint everything:

```sh
loom distribution provision plan.toml out --passphrase-file ~/.loom/authority-passphrase
```

The passphrase protects the authority's key, which signs every change to the
deployment's membership. Without `--passphrase-file`, `loomd distribution
provision` asks for it twice on the terminal. `loom distribution provision` cannot
ask, because the launcher runs `loomd` with a pipe for input, so it needs
`--passphrase-file PATH` (a file only you can read, 12 to 1024 bytes), or
`--drop-authority` to keep no key (the ledger can then never change), or
`--static`. The key is sealed in `~/.loom/authority/<deployment id>` (`--home DIR`
changes the `~`). Keep the passphrase: without the key and the passphrase the
deployment's membership cannot change.

This prints each bundle's path, role and node name, and writes
`out/system.json`, a description of the deployment with no secrets,
`out/ledger.log`, the signed ledger, and one file per node,
`out/<name>.loombundle`. A plan with a session directory (section 7) is provisioned
the same way: its directory members become voters in the ledger. `loom distribution show out` prints
`system.json` as a table of nodes, pins and peer edges. **A bundle contains that node's
private key and the shared cookie.** Copy each bundle to its machine over a
channel you trust and delete the copies you do not need. Do not commit bundles.

```sh
scp out/box.loombundle me@box:
```

On each machine, install the bundle it was given:

```sh
loom distribution install box.loombundle
```

Install puts the certificates and key under `~/.loom/distribution` (or the
plan's `bundle_dir`), writes the cookie to `$HOME/.erlang.cookie`, merges the
role tables into `~/.loom/loom.toml`, writes the TLS options file next to the
certificates as `dist.options`, and prints the command that starts the daemon. It
is safe to run twice. Use `--home DIR` to install under another home, as section 4
does. It lists each file as `created`, and success ends with a printed line of the
form `HOME=… LOOM_DISTRIBUTION_OPTFILE=… loomd --config …`. That line names the
installed home, the options file and the configuration, and adds no flag of its
own: add `--bind` as section 4 shows, and from a checkout write `bin/loomd` for
`loomd`.

An orchestrator's installed `loom.toml` declares nothing about its executors.
Add `platform`, `enforcement` or `toolchains` to an `[executors.<name>]` table by
hand when a pool needs them (section 7).

### What install produces

You can write these files by hand, and the troubleshooting section refers to
them. This is a complete pair for one orchestrator and one executor. Each file
goes on its own machine. These are the files of a `--static` deployment, which
lists its peers. A ledger deployment has the same files with one difference in
`[distribution]`: a `ledger` key, the path of the ledger file `install` wrote
beside the certificates, in place of the `[[distribution.peers]]` rows.

```toml
[distribution]
node = "orch@10.0.0.1"
ca = "/home/me/.loom/distribution/ca.pem"
certificate = "/home/me/.loom/distribution/cert.pem"
key = "/home/me/.loom/distribution/key.pem"
cookie = "/home/me/.erlang.cookie"
ledger = "/home/me/.loom/distribution/ledger.log"
```

The orchestrator's `loom.toml` in static mode:

```toml
[distribution]
node = "orch@10.0.0.1"
ca = "/home/me/.loom/distribution/ca.pem"
certificate = "/home/me/.loom/distribution/cert.pem"
key = "/home/me/.loom/distribution/key.pem"
cookie = "/home/me/.erlang.cookie"

[[distribution.peers]]
node = "exec@10.0.0.2"
sha256 = "<64 hex characters: the executor certificate's pin>"

[executors.box]
node = "exec@10.0.0.2"
```

The executor's `loom.toml`:

```toml
[distribution]
node = "exec@10.0.0.2"
ca = "/home/me/.loom/distribution/ca.pem"
certificate = "/home/me/.loom/distribution/cert.pem"
key = "/home/me/.loom/distribution/key.pem"
cookie = "/home/me/.erlang.cookie"
listen_port = 9100

[[distribution.peers]]
node = "orch@10.0.0.1"
sha256 = "<the orchestrator certificate's pin>"

[workspaces.proj]
root = "/home/me/src/myproj"
```

Add `mode = "worktree"` to a workspace to give each session its own Git worktree
and branch (`loom/<session id>`) instead of sharing `root`; see
[worktree workspaces](configuration.md#worktree-workspaces). `root` must then be the
top of a Git checkout, and the first attach of a session runs a checkout, so size
`attach_within_s` on the orchestrator's `[executors.<name>]` to a large repository.

Every key is in [the configuration reference](configuration.md). Three rules
trip people up:

- `cookie` must be exactly `$HOME/.erlang.cookie` of the user that runs the
  daemon. The Erlang VM reads its cookie from that file and nowhere else.
- `key` and `cookie` must be mode 0600.
- The certificate must carry the node name as a DNS name in its subject
  alternative names, and only one name containing an `@`.

### 3a. Adding, replacing and removing nodes

**Pending** (written from the code and its tests; `ledger_operator_live_test`
runs these commands against emulators connected over real TLS distribution, and
no run on two machines has repeated them).

These commands run on the machine that provisioned the deployment, or any machine
that holds the kept key and a copy of the ledger. They need the passphrase, which
`loomd distribution` asks for and `loom distribution` takes from
`--passphrase-file PATH`. Each one hands its entry to a running daemon, by
default the one on this host (`--state-dir DIR` selects another state directory,
and `--addr URL --token-file PATH` a daemon on another host), which spreads it to
the other nodes over the connections they already have.

Add a laptop that uses the executor `box`:

```sh
loom distribution enroll laptop2 --node orch2@10.0.0.3 --role orchestrator \
    --links laptop,box --out . --passphrase-file ~/.loom/authority-passphrase
```

`--links` names the members the new node may connect to; an orchestrator needs
the executors it will use, and any other orchestrator it should reach. An
executor needs `--links` too, naming at least one orchestrator, because `enroll`
refuses a name that is already a member and links cannot be added to a member
later without revoking it and enrolling it again. An executor also needs
`--workspace NAME=ROOT` for each checkout it serves.
`enroll` mints a certificate, signs a `member` entry, hands it to the daemon,
writes `./laptop2.loombundle` and prints which members hold the new entry, after
at most `--wait` seconds (10 by default):

```text
Enrolled laptop2 (orchestrator, orch2@10.0.0.3) as entry 3.
Bundle: ./laptop2.loombundle (it holds the node's private key and the deployment's cookie; …)
Handed to the daemon on this host. Members that hold entry 3:
  box             confirmed
  laptop          confirmed
  laptop2         pending (has not reported)
2 of 3 members hold it. A member that is off, or not started yet, learns it when it next connects to one that does.
```

Copy the bundle to the new machine and `loom distribution install laptop2.loombundle`
there, then start the daemon as `install` prints. The other nodes learned the new
member while they ran; none restarts. A member that is off during an enrollment or
a revoke learns the entry when it next connects to a node that has it, so the
report is a status and not a wait.

An orchestrator that is linked to the new member can use it at once, with no edit to
its `loom.toml`. It lists every executor member it is linked to as an
`[executors.<name>]` (using the name you gave to `enroll`) and every orchestrator
member as an `[orchestrators.<name>]`, so `loom --executor box2 --workspace repo`
works as soon as the entry has reached it, and stops working when the member is
revoked. A table you write for the same name replaces the derived one, which is how
you give an executor a `platform` or an orchestrator an `address`, and a pool still
needs a line in the file because a pool is your policy; the
[configuration reference](configuration.md#executors-that-come-from-the-ledger)
has the rules (**Pending**: `ledger_operator_live_test` enrolls and revokes
members on running emulators and reads the derived rows, and no run on two
machines has repeated it). Read the same state from the orchestrator with
`loom deployment status`: it prints the executors and orchestrators the daemon
holds, and for a ledger deployment a `LEDGER` section with the head, which members
have reported it and when, and the last line the daemon refused. A `SPAWNING`
section lists, for each peer orchestrator, whether this machine can spawn on it and
whether it can spawn here (see [Spawning is one direction at a
time](#spawning-is-one-direction-at-a-time)).

Replace a certificate (`renew`), remove a node (`revoke`), read the ledger
(`log`) and carry a ledger to a node nothing else reaches (`import`):

```sh
loom distribution renew laptop2 --out . --passphrase-file …   # install the new bundle with --force, restart the node
                                                               # (add --bundle-dir DIR if the node was enrolled with one)
loom distribution revoke laptop2 --reason "lost" --passphrase-file …
loom distribution log
loom distribution import ledger.log          # on a member's machine, against its daemon
```

`revoke` refuses when it would leave an executor with no orchestrator linked to
it (that executor would never hear of a later entry) or cut members off from the
rest, and says which; `--force` overrides. It also asks the deployment what it
would strand. The daemon it talks to asks each orchestrator it is linked to, and
itself, how many sessions each owns and how many it placed on each executor. It
refuses while the orchestrator you are revoking owns sessions, or while an
orchestrator linked to the executor you are revoking has sessions placed on it,
and says how many; end or move the sessions first, or pass `--force`. An
orchestrator that does not answer is unknown, not empty, so a laptop that is off
cannot be revoked without `--force`, which is also what a lost laptop needs
(**Pending**: the question and the counts are tested across two emulator nodes on
one host, and no run on two machines has repeated them). The check is a moment in
time: a session created after the daemon answered and before the revoke reaches
the daemons is not caught. Archived sessions are not counted. It also refuses to take a session directory voter away when fewer than
three would remain (see "The session directory" in section 7), and when more than one check fails it reports all
of them together. A revoked node's connections are dropped at once, and a revoked
name can be enrolled again. If no daemon can be reached, `revoke` cannot ask, and
refuses without `--force`. With `--force` it signs and keeps the entry in your copy of the
ledger (`~/.loom/authority/<deployment id>/ledger.log`) and tells you to run
`import` with that file on any member's machine. If a signing command says your copy
disagrees with the daemon (two machines holding the key signed different entries
at the same position), copy a member's ledger file over
`~/.loom/authority/<deployment id>/ledger.log` and run the command again.

A node that applied its own revoke cannot start: the daemon refuses with a
sentence that says so. Run `enroll` for it again on the operator's machine and
`loom distribution install --force` the new bundle on the node (the name gets a
new certificate).

### Attaching Observer, pickglass or a shell to a daemon

An inspection tool joins a TLS deployment as one more node. `attach-file`
enrolls it as a `tool` member of the ledger and writes the files an ordinary
Erlang node needs, instead of a bundle:

```sh
loom distribution attach-file inspector --node inspector@127.0.0.1 --links hub \
    --out ~/inspector --passphrase-file ~/.loom/authority-passphrase
```

`--links` is the daemon it may reach; `--node` is the name the tool must start
under. The directory then holds `ca.pem`, `tool.pem`, `tool.key`,
`.erlang.cookie`, `node` (the tool's own node name) and a standard
`ssl_dist.conf`, and the command prints `pickglass attach --node <daemon>
--attach-dir <dir>` first, then the `erl` flags that use the same files. With `--for
pickglass` in place of `--out`, the directory is `NAME` under pickglass's attach
root (`$PICKGLASS_ATTACH_HOME`, else `$HOME/.pickglass/attach`) and the report adds
`pickglass attach --node <daemon> --attach NAME`. If the sealed authority key is
not under `$HOME`, pass the `--home` that ran `provision`; the error names the
deployment id and the flags. [Profiling a distributed
daemon](distribution.md#profiling-a-distributed-daemon) has the commands for a
remote shell, Observer and pickglass. `revoke` the tool when you are done; to
replace its certificate, revoke it and attach again. [Attaching Pickglass or
another tool to a TLS
deployment](distribution.md#attaching-pickglass-or-another-tool-to-a-tls-deployment)
says which account can run `attach-file`, what to hand a tool user, and what
each error means.

### The test fixture

`scripts/distributed/mint-fixture.sh` writes the same files with plain `openssl`.
It is for tests and demos, not for real deployments, and the smoke test
(`make docker-distributed-smoke`) and the cross-host run used it. Its arguments
are the output directory, the orchestrator's node and home, the executor's node
and home, and a workspace name and root. It refuses to overwrite an existing
directory, writes each node's files under `<output>/<role>/home`, and prints no
secret. Environment variables `EXEC_LISTEN_PORT`, `ORCH_LISTEN_PORT`, `EXEC_NAME`
and `WORKSPACES` are described at the top of the script. With the fixture you
render the options file yourself:

```sh
loomd distribution options $HOME/.loom/loom.toml $HOME/.loom/distribution.options
```

and start the daemon with `LOOM_DISTRIBUTION_OPTFILE` pointing at it. Rerun that
command whenever you edit `[distribution]`, because the daemon refuses an options
file that does not match its configuration. `install` does this for you.

## 4. Quick start A: two daemons on one machine

This is the fastest way to see it work. Both daemons run on your machine, each in
its own terminal, each with its own home directory so each has its own cookie and
state.

### Provision and install

**Verified** (local provisioning run `46a3d0112`, with `/Users/me/src/myproj`
replaced by a small git repository and `listen_port` 9150). Write a plan with two
nodes on the loopback address. Only the executor needs a fixed `listen_port`,
because the orchestrator dials and does not need to be dialled. Save it as
`plan.toml`:

```toml
[[node]]
name = "orch"
role = "orchestrator"
erlang_node = "orch@127.0.0.1"
executors = ["box"]

[[node]]
name = "box"
role = "executor"
erlang_node = "exec@127.0.0.1"
listen_port = 9100

[node.workspaces]
proj = "/Users/me/src/myproj"
```

```sh
loom distribution provision plan.toml out --static
```

`--static` writes the bundles this quick start was verified with. Without it
`provision` writes a signed ledger and asks for a passphrase (section 3), which
works the same way from here.

The workspace path is a directory on the executor's machine. It does not need to
exist when you provision. Install each bundle under its own home. `install`
creates the home directory if it is missing:

```sh
loom distribution install out/box.loombundle --home $HOME/loom-demo/exec
```

```sh
loom distribution install out/orch.loombundle --home $HOME/loom-demo/orch
```

Each prints the command that starts its daemon. The orchestrator's `loom.toml`
also needs a `[models]` table and a `main` role, as any daemon's does, and
`install` does not write them. Append them to
`$HOME/loom-demo/orch/.loom/loom.toml`; `install` keeps whatever else the file
holds. A minimal pair for one Anthropic model looks like this, and
[the configuration reference](configuration.md#modelsname) lists every key and
the other dialects:

```toml
[models.main]
dialect = "anthropic"
api_key_env = "ANTHROPIC_API_KEY"
model_id = "<the model id your provider expects>"
context_window = 200000
max_output_tokens = 8192

[roles]
main = ["main"]
```

`api_key_env` names an environment variable, and the orchestrator reads it from
the environment of the process that runs `loomd`. Set it on the orchestrator's
start command below, and not in the file. The executor needs no model, and no key.

### Start the executor

In one terminal, run the command install printed for the executor and add a
`--bind` address (**Verified**, local provisioning run `46a3d0112`: the executor
started from the provisioned files and logged `daemon.executor_serving`, and the
cross-host run started its daemons the same way from fixture files). It looks like
this:

```sh
HOME=$HOME/loom-demo/exec LOOM_DISTRIBUTION_OPTFILE=$HOME/loom-demo/exec/.loom/distribution/dist.options \
  loomd --config $HOME/loom-demo/exec/.loom/loom.toml --bind 127.0.0.1:7442
```

`LOOM_DISTRIBUTION_OPTFILE` makes the launcher boot the Erlang VM with
`-proto_dist inet_tls -ssl_dist_optfile <file>`. Both the `bin/loomd` that
`make server-shipment` builds and the self-contained release launcher honour it.
Use the exact path install printed, which may differ from the one shown. From a
checkout, `loomd` is `bin/loomd`.

The daemon writes JSON log lines to its standard output, and starting TLS
distribution adds many `"event":"erlang"` progress records first. Look for the
`daemon.executor_serving` line, which an executor logs when it is ready to serve
its workspaces.

Code mode is off on an executor until you give it a seed, because `loomd` looks
for one at `<workspace>/build/codemode-seed` and then in the release. A remote
session then starts with a notice that code mode is unavailable and the
`code_mode` tool is not registered; every other tool works. From a checkout, add
`--codemode-seed <checkout>/build/codemode-seed` to the executor's command, after
`make codemode-seed`.

### Start the orchestrator

In another terminal. This is the command install printed with `--bind` added and
the model's key in front (**Verified**, same run):

```sh
ANTHROPIC_API_KEY=… HOME=$HOME/loom-demo/orch LOOM_DISTRIBUTION_OPTFILE=$HOME/loom-demo/orch/.loom/distribution/dist.options \
  loomd --config $HOME/loom-demo/orch/.loom/loom.toml --bind 127.0.0.1:7441
```

Add `--ui` to this command if you want the web page of section 7. Each daemon
prints `daemon listening on ws://127.0.0.1:<port>/v2/control` and its token file
path when it is up.

### Check that both are TLS nodes

**Verified** (local provisioning run `46a3d0112`; the cross-host run used
`epmd -names` on each machine). From a third terminal:

```sh
epmd -names
```

The output lists both nodes next to the ports of their distribution listeners:

```text
name exec at port 9150
name orch at port 49392
```

The executor shows the `listen_port` from the plan. The orchestrator shows a port
the system chose. Any other Erlang node on the machine is listed too.

If you are running a release without Erlang installed, `epmd` is in the release
at `erts-<version>/bin/epmd`.

You do not have to start `epmd` yourself (**Pending**). The daemon boots its VM
without a node name, so the emulator does not launch `epmd` the way `erl -name`
does. Instead, when a daemon with `[distribution]` starts distribution, it asks
for an `epmd` on the loopback address and, if none answers, runs the release's own
`erts-<version>/bin/epmd -daemon` (or the `epmd` on `PATH` when the release does
not carry one) and waits up to three seconds for it to answer. A machine that has
never run Erlang therefore works. The `epmd` it starts is an ordinary daemon: it
keeps running after the Loom daemon stops, and later daemons on the machine share
it, as with any other Erlang node.

`epmd` reads two environment variables, and the daemon passes its own environment
on to the `epmd` it starts. `ERL_EPMD_PORT` moves it off port 4369, and
`ERL_EPMD_ADDRESS` limits it to a comma-separated list of interfaces plus
loopback. Set them in the environment of the command that starts `loomd`, in the
same place for every daemon and tool on that machine, or the daemon and `epmd`
will disagree about the port:

```sh
ERL_EPMD_PORT=14369 ERL_EPMD_ADDRESS=10.0.0.5 LOOM_DISTRIBUTION_OPTFILE=$HOME/.loom/distribution/dist.options loomd --config $HOME/.loom/loom.toml
```

`epmd -names` and any other `epmd` command need the same `ERL_EPMD_PORT` to find
that instance. If you manage `epmd` yourself (a system service, or a forwarded
port as in section 5), start the daemon with `-start_epmd false` in `ERL_FLAGS`
and it will not launch one.

To see the TLS handshake itself, connect to the executor's port with the
orchestrator's certificate. Use the port `epmd -names` printed for the executor,
which is its `listen_port`:

```sh
openssl s_client -connect 127.0.0.1:9150 -cert $HOME/loom-demo/orch/.loom/distribution/cert.pem -key $HOME/loom-demo/orch/.loom/distribution/key.pem -CAfile $HOME/loom-demo/orch/.loom/distribution/ca.pem </dev/null
```

Look for `Verification: OK` and `Protocol: TLSv1.3`. The certificate shown has
the executor's bundle name as its subject (`CN=box`), the deployment's authority
as issuer, and the node name in its subject alternative names.

Stop each daemon with Ctrl-C in its terminal when you are done.

## 5. Quick start B: a laptop and a Linux box

The orchestrator dials the executor, and the executor never dials the
orchestrator. So the executor's machine must accept inbound connections on two
TCP ports, and an orchestrator with no peer orchestrators needs only outbound
access. In a deployment with two orchestrators (section 7), each orchestrator
also dials the other, to find a session, deliver peer mail or move a session,
so each orchestrator's machine must accept `epmd` and its own distribution
listener from the other. Set that orchestrator's `listen_port` to open one known
port.

| Port | What | Notes |
|---|---|---|
| 4369 | `epmd`, the Erlang name service | The orchestrator asks it which port the executor's node listens on. |
| `listen_port` | The executor's distribution listener | Set `listen_port` in the executor's plan entry so you can open one known port. Without it the port is random. |

Open exactly those two ports, to the orchestrator's address only. The TLS pins
and the cookie protect the connection, but an open port is still more than you
need to show.

The steps for either direction are the same as in section 4 with the roles on
different machines:

1. Choose how the orchestrator reaches the executor, and write that address as
   the host part of the executor's node name (`exec@<address>`).
2. Write the plan with both nodes and a workspace on the executor, and provision
   it (section 3).
3. Copy each bundle to its machine and install it there.
4. Start the executor first, then the orchestrator, each with the command its
   install printed.

### Reaching the executor

Pick the first of these that your network allows.

**Tailscale** (**Not run**). Install it on both machines and sign in to the same
tailnet. Use the executor's MagicDNS name or its `100.x.y.z` address as the host
in the node name, such as `exec@box.tailnet-name.ts.net`. Tailscale already
limits who can connect, so a firewall rule is optional. If the Linux box has
`ufw`:

```sh
sudo ufw allow in on tailscale0 to any port 4369,9100 proto tcp
```

**A private network or LAN** (**Not run**). Use the executor's LAN address in its
node name and allow the two ports from the orchestrator's address only:

```sh
sudo ufw allow from 192.168.1.20 to any port 4369,9100 proto tcp
```

**An SSH tunnel.** Use this when the executor's ports are not reachable from the
orchestrator, as on a hosted VM behind a provider proxy. Two tunnel recipes were
run in both directions, and they differ because of where each machine's own
`epmd` listens. In both, the node name's host is the address the tunnel is
reached at, and the executor's `listen_port` is the same number on both ends of
the tunnel.

#### Brains on the Mac, hands on Linux

**Verified** (cross-host run `193dbd8db`, direction A). The orchestrator runs on
a Mac and the executor on a Linux box that the Mac cannot reach directly. The
Mac's own `epmd` already listens on all addresses on port 4369. macOS allows a
second listener on one specific address and the same port, so the tunnel binds the
Mac's Tailscale or LAN address instead of `127.0.0.1`:

```sh
ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -L 100.64.0.10:4369:127.0.0.1:4369 -L 100.64.0.10:9101:127.0.0.1:9101 me@box
```

Here `100.64.0.10` is the Mac's own address and `9101` is the executor's
`listen_port`. Leave this running in its own terminal. The tunnel's address is the
executor's node name, even though the executor runs on the box, so that the
certificate names what the Mac dials. In the plan:

```toml
[[node]]
name = "box"
role = "executor"
erlang_node = "exec@100.64.0.10"
listen_port = 9101
```

The orchestrator's node needs no special name. Start both daemons normally. The
executor registers with the box's own `epmd`. The Mac then asks
`100.64.0.10:4369`, which the tunnel carries to that `epmd`, and dials
`100.64.0.10:9101`, which the tunnel carries to the executor.

Check the tunnel from the Mac before you start the orchestrator (section 9 explains
why `nc -vz` is not enough):

```sh
printf '\x00\x01n' | nc -w 3 100.64.0.10 4369
```

The output must contain `name exec at port 9101`. In the run this printed
`name xhexec at port 9101`.

A Linux orchestrator cannot use this recipe. Linux does not let a second
listener share port 4369 with a wildcard `epmd`, so use the next recipe.

#### Brains on Linux, hands on the Mac

**Verified** (cross-host run `193dbd8db`, direction B). The orchestrator runs on a
Linux box and the executor on a Mac. The box already runs its own `epmd` on port
4369, and `sshd` binds a reverse forward to the box's loopback only. So the reverse
tunnel carries the Mac's `epmd` to an alternate port on the box, and the
orchestrator is told to use that port. Run this on the Mac, where the executor
listens on 9201:

```sh
ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -R 127.0.0.1:14369:127.0.0.1:4369 -R 127.0.0.1:9201:127.0.0.1:9201 me@box
```

Name the executor with the loopback address, because that is where the box reaches
it, and give the orchestrator the same host part:

```toml
[[node]]
name = "orch"
role = "orchestrator"
erlang_node = "orch@127.0.0.1"
executors = ["mac"]

[[node]]
name = "mac"
role = "executor"
erlang_node = "exec@127.0.0.1"
listen_port = 9201
```

The orchestrator on the box must not start its own `epmd` or open a listener: the
box's `epmd` already holds port 4369, and the orchestrator only dials. `-start_epmd
false` is what stops the daemon from launching one (section 4 says when it
otherwise would). The orchestrator also must look peers up at the forwarded port. Both are set in the environment of the
process that starts `loomd`, in front of the command install printed:

```sh
ERL_FLAGS="-dist_listen false -start_epmd false" ERL_EPMD_PORT=14369 LOOM_DISTRIBUTION_OPTFILE=$HOME/.loom/distribution/dist.options loomd --config $HOME/.loom/loom.toml
```

`ERL_FLAGS` and `ERL_EPMD_PORT` belong to that command line, to the shell that
runs it or to the service unit that supervises it (`Environment=` in systemd).
The launcher appends its own `-proto_dist` flags to whatever `ERL_FLAGS` already
holds. The daemon refuses `ERL_FLAGS` that set `-name`, `-sname`, `-setcookie` or
`-ssl_dist_opt`, and accepts these two. `ERL_EPMD_PORT` must equal the local port
of the forwarded `epmd` (14369 here). A node that runs this way does not register
with `epmd`, so it does not appear in `epmd -names`; that is expected.

Check the tunnel from the box before you start the orchestrator:

```sh
printf '\x00\x01n' | nc -w 3 127.0.0.1 14369
```

The output must contain `name exec at port 9201`.

#### Keeping a dial-only orchestrator off the network

An orchestrator that never receives connections still opens a distribution
listener on every address unless you tell it otherwise. If it can skip the
listener (the Linux recipe above does), it should. If it must keep one, as the Mac
in direction A does, restrict it to loopback with one key in its `[distribution]`
table:

```toml
[distribution]
listen_address = "127.0.0.1"
```

**Verified** on macOS (2026-11-01) under an isolated home with a two-node static
plan, the daemon started by `loom sessions list` with no
`LOOM_DISTRIBUTION_OPTFILE` set: with the key unset
`lsof -nP -iTCP:14471 -sTCP:LISTEN` showed the listener on `*:14471`, and with it
set the same command showed `127.0.0.1:14471`, while `epmd -names` still listed
the node. Only an IPv4 loopback address is accepted, and the executor must leave
the key unset, because its orchestrator's connections arrive from another machine
or from a microVM's virtual gateway. A bundle `install` that finds the table
already carrying this key reports a different table and needs `--force`, which
drops the key; add it again afterwards. The older way to the same result, for a
daemon without the key, is `ERL_FLAGS="-kernel inet_dist_use_interface
{127,0,0,1}"`.

TLS, the pins and the cookie still apply to a reachable listener, so this reduces
exposure and does not replace them. The first cross-host attempt saw the Mac
orchestrator's listener on all interfaces.

#### Running a tunnel

If you start `ssh` in the background through a shell wrapper, there are two
processes. To drop the tunnel, stop the `ssh` process, not the wrapper.

## 6. Quick start C: Docker Compose

Compose runs an orchestrator container and an executor container from the same
`loom-runtime` image on one private network. Only the orchestrator's client port
is published, and only on the host's loopback. Distribution stays on the private
network.

The files are in `docker/distributed/`. Each container mounts one of two things
at `/bundle`. For a real deployment, that is the node's `.loombundle` from
`loom distribution provision`. The entrypoint also accepts the directory that
`scripts/distributed/mint-fixture.sh` writes, and the smoke test uses that.

This section needs a Linux x86_64 host with Docker and Compose 2.24 or later. The
repository `Dockerfile` is amd64 only, and building it under emulation on an
Apple Silicon Mac fails; see [the Docker guide](docker.md). Build the image on that
host:

```sh
make docker-image
```

### Provision

The host does not need a `loom` binary. The image has one, and `provision` is a
local command that makes the bundles. Write a plan that names the two nodes as
Compose addresses them, gives both the listener port that `compose.yaml` documents,
and registers the executor's workspace at `/work/project`:

```toml
[[node]]
name = "orchestrator"
role = "orchestrator"
erlang_node = "orchestrator@orchestrator.loom.internal"
listen_port = 9100
executors = ["executor"]

[[node]]
name = "executor"
role = "executor"
erlang_node = "executor@executor.loom.internal"
listen_port = 9100

[node.workspaces]
project = "/work/project"
```

Save it as `plan.toml`, then run `provision` from the image, as your own user so
that the bundles are yours (**Verified**, Compose run `caf8bfcac`):

```sh
docker run --rm --user $(id -u):$(id -g) -e HOME=/plan/home -v $PWD:/plan -w /plan --entrypoint loom loom-runtime:dev distribution provision plan.toml out --static
```

```sh
cp out/orchestrator.loombundle out/executor.loombundle docker/distributed/
```

### Give the orchestrator a model

Only the orchestrator calls a model (**Verified**, Compose run `caf8bfcac`, with the
catalogue's `base_url` pointed at a scripted provider and the key passed through
`orchestrator.env`). Edit `docker/distributed/orchestrator.loom.toml`,
which holds one model and the `main` role, to name the model you use. The
[configuration reference](configuration.md#modelsname) lists the keys. Put the
provider's key in `docker/distributed/orchestrator.env`, one line in the form that
the model's `api_key_env` names:

```sh
echo 'ANTHROPIC_API_KEY=…' > docker/distributed/orchestrator.env
```

Compose passes that file to the orchestrator's environment when it exists, and
`.gitignore` keeps it and the bundles out of version control. To use a catalogue
kept elsewhere, set `ORCHESTRATOR_CONFIG` to its path. At start, the entrypoint
copies the catalogue to `~/.loom/loom.toml` and the install appends the bundle's
tables to it, so do not put `[distribution]` or `[executors.*]` tables in it.

### Start

**Verified**, Compose run `caf8bfcac`: both containers were `healthy` within five
seconds, and `epmd -names` in each listed its node on port 9100.

```sh
docker compose -f docker/distributed/compose.yaml up -d
```

```sh
docker compose -f docker/distributed/compose.yaml ps
```

Each container mounts its own bundle read-only. At start, its entrypoint copies
the bundle into the container's home, runs `loomd distribution install`, creates
each workspace root the installed configuration names, and starts the daemon with
`LOOM_DISTRIBUTION_OPTFILE` set. Both containers show `healthy` within a few
seconds.

### Put your project on the executor

The executor's checkout is a named volume mounted at `/work`, and the entrypoint
has already made `/work/project` in it, owned by uid 10000, the user the daemon
runs as. Stream the project in as that user (**Verified**, Compose run `caf8bfcac`;
the session opened and its files were owned by `loom`):

```sh
tar -C ./myproj -c . | docker compose -f docker/distributed/compose.yaml exec -T -u 10000 executor tar -x -C /work/project
```

Do not use `docker compose cp` for this (the failure is **Verified**, from the
first run of this section on commit `23a39695a`). It keeps the files' host owner, the daemon
cannot create its `.codemode` directory beside them, and the session fails with
`executor_unavailable` and `Eacces`. If you set `EXECUTOR_CHECKOUT` to a host
directory instead of the volume, that directory must be writable by uid 10000.

### Reach the orchestrator

To reach the orchestrator from a client on the host, start the forwarder. It
exists because the daemon only binds the container's loopback (see
[the Docker guide](docker.md), "The bind restriction"), which a published port
cannot reach. The first start pulls `alpine/socat`, so it needs internet access:

```sh
docker compose -f docker/distributed/compose.yaml --profile client-port up -d
```

```sh
docker compose -f docker/distributed/compose.yaml cp orchestrator:/var/lib/loom/owner.token ./owner.token
```

**Verified**, Compose run `caf8bfcac`: the forwarder published `127.0.0.1:7331`, the
copied token was accepted, and `loom access ... list` printed the owner. That run
used the `loom` binary of the image on the host network, as the host user, since
the host had none. Set `LOOM_CLIENT_PORT` to publish a different host port. A
client on the host speaks the control protocol there with that token, and `loom
access` runs its control commands through it:

```sh
loom access --addr ws://127.0.0.1:7331/v2/control --token-file ./owner.token list
```

The terminal client cannot do the same. `loom --executor … --workspace …` finds
the daemon through its state directory and has no remote address form, so run it
inside the orchestrator container, as the daemon's user, with a terminal
(**Verified** as far as the session picker, which listed `PROJECT on executor`
with its sessions, and `n`, which created a session that reached `resident` on the
executor, Compose run `caf8bfcac`; no prompt was typed):

```sh
docker compose -f docker/distributed/compose.yaml exec -it -u 10000 -e HOME=/home/loom orchestrator loom --state-dir /var/lib/loom --config /home/loom/.loom/loom.toml --executor executor --workspace project
```

Section 7 shows its `loom --executor` command for two daemons on one machine;
under Compose, this is that command. The same holds for the other client commands
that take no `--addr`.

### Postures

Both rows are **Verified**, Compose run `caf8bfcac`.

| Posture | How | What it gives | What it costs |
|---|---|---|---|
| Plain (default) | `compose.yaml` alone | Docker's boundary is the jail. This is the right posture for the orchestrator, which runs no model-written code. | Loom's own sandbox does not come up: `loom-exec --self-test` enforces 0 of 11 probes and fails 9. **An executor in this posture cannot run commands.** |
| Full isolation | Add `compose.isolated.yaml` | Loom's own bubblewrap, Landlock, seccomp and cgroup limits come up for the executor: 10 of 11 probes, and `bash` runs. | Removes pieces of Docker's confinement from the executor container (`SYS_ADMIN`, no seccomp, no AppArmor, unmasked `/proc` and `/sys`). Needs a Linux host with cgroup v2. |

In the plain posture the executor's `fs_read`, `fs_write` and other file tools work,
because the daemon does them itself, but every `bash` call fails: `bwrap` cannot
create a namespace under Docker's default profile and exits 1, and without it
the daemon refuses the command as degraded. Starting the executor with
`--best-effort`, which accepts a degraded jail, does not change that, since the
jail does not come up at all: the command runs nowhere and exits 1 with the `bwrap`
message (**Verified**, same run). Use the plain posture for an executor only to read
and write files, never to run commands. To run commands, use full isolation:

```sh
docker compose -f docker/distributed/compose.yaml -f docker/distributed/compose.isolated.yaml up -d
```

The override gives the executor a private cgroup namespace, so `/sys/fs/cgroup`
inside it is the container's own cgroup. The entrypoint carves the delegated base
out of that, moves the daemon into it, and sets `LOOM_CGROUP_BASE`. Nothing is
created in the host's cgroup tree and nothing is left behind after `down`. The
entrypoint refuses to delegate if the container shares the host's cgroup
namespace, so a changed override cannot make it move host processes.

Start it with both files, as above (**Verified**, Compose run `caf8bfcac`: the
executor's `bash` ran with `degraded: false` and the enforcement list carried
`bwrap` and the mount plan, `git` ran in the project, and a stopped session
reopened and ran `bash` again). Then run the self-test with
`LOOM_CGROUP_BASE` set, because `docker compose exec` starts a process outside the
entrypoint, which does not give it that variable:

```sh
docker compose -f docker/distributed/compose.yaml -f docker/distributed/compose.isolated.yaml exec executor env LOOM_CGROUP_BASE=/sys/fs/cgroup/loom loom-exec --self-test
```

Expect 10 of 11 probes enforced and the Erlang one skipped, as in the measured
table in the [Docker guide](docker.md) (**Verified**, same run, as root and as uid
10000). Without the variable, `exec executor loom-exec --self-test` reports 9
enforced and also skips the fork-bomb probe, because `loom-exec` then takes its own
cgroup, which holds the daemon, as the base. The daemon's own commands are not
affected, since it has the variable. The host's `/sys/fs/cgroup` was listed before
and after the run, and nothing was added in either posture. If the
override is changed to `cgroup: host`, the executor exits at start with status 70
and that message, and the host's cgroup tree is left alone (**Verified**, same
run).

### Stop and remove

`down` stops and removes the containers and the network but keeps the named
volumes, which hold each daemon's state and the project copy. Add `-v` to delete
the volumes too, which discards every session on both nodes and the project.
Give `down` the same `-f` files and `--profile` that you started with, or it
leaves the services those files add running (**Verified**, Compose run
`caf8bfcac`: `down` kept the volumes and the project was still in the executor
after the next `up`; `down -v` left no container, volume or network):

```sh
docker compose -f docker/distributed/compose.yaml -f docker/distributed/compose.isolated.yaml --profile client-port down
```

The smoke test (`make docker-distributed-smoke`) starts the pair with throwaway
credentials from `mint-fixture.sh`, waits for both daemons to be ready, checks that
each container lists its node in `epmd`, and tears down only what it started. It
skips with a message when Docker is missing or the image cannot be built on the
host.

## 7. Create and use a remote session

A remote session is a normal session whose workspace is a name registered on an
executor instead of a directory on the orchestrator. A client asks for one by
passing `executor` and `workspace` to `sessions.create`
([client protocol, section 3.7](client-protocol.md)).

Both clients can create one. Each needs a `loom.toml` on the orchestrator that
defines at least one model and a `main` role, as any session does. The workspace
name is the executor's `[workspaces.<name>]` key. It is a name and not a path: the
orchestrator never looks for it on its own disk.

**In the terminal** (**Verified**, local provisioning run `46a3d0112`; the
cross-host run created sessions over the control protocol), start `loom` as the
orchestrator's user with the executor and the registered name. It needs a real
terminal, and exits with `interactive mode requires terminal input and output`
when its input or output is not one:

```sh
HOME=$HOME/loom-demo/orch loom --executor box --workspace proj
```

`--executor` is an `[executors.<name>]` key of the orchestrator's `loom.toml`, and
with it `--workspace` is the registered name, not a directory. The session picker
opens as it always does, with the remote sessions you already have grouped under
`PROJ on box`, or with `No saved sessions. Press n to create one.` when there are
none. Press `n` to create a new one in that workspace on that executor. The
session is `resident` once it opens, and the composer takes your prompt. Every `n`
in that terminal does the same until you quit. Add `--model-profile
<name>` to choose a model profile. `--executor` cannot be combined with
`--session`, which opens a session that exists, and `loom sessions list` shows a
remote session's workspace as `box:proj`.

**In the browser** (**Verified**, same run), start the orchestrator's daemon with
`--ui` (or set `[daemon] ui = true`), then run
`HOME=$HOME/loom-demo/orch loom ui --open`. Without `--ui` on that daemon,
`loom ui` answers `the running daemon was started without --ui` and starts
nothing, because it will not stop a daemon that other terminals may be using. When
the orchestrator configures any
executor, the home page's "Other folders" section has a "New session" button
whose form opens with a "Runs on" choice: this machine, then each executor and
pool. Choosing an executor swaps the folder field for a list of the workspaces it
registered, and the form also takes an optional session name. A remote session is listed
under a `box:proj` heading, and that heading has no "New session" button of its
own: use the form.

What to expect:

- A name that is not an `[executors.<name>]` key is refused with
  `executor_unknown`. The terminal says `executor_unknown: no executor with that
  name is configured on this daemon; --executor must be an [executors.<name>] key
  of the daemon's configuration`. The page says the executor is not in the
  daemon's configuration, in fixed words that its tests pin. **Verified** for the
  terminal message, local provisioning run `46a3d0112`.
- A workspace name that holds a `/` is refused before a daemon is asked, with
  `--workspace with --executor needs a registered workspace name: 1 to 128 bytes
  with no / and no NUL, not a path`. `--executor` with `--session` is refused with
  `--executor and --pool name where a new session is created; --session opens an
  existing one`. **Verified**, same run.
- A valid name creates the session, which is `opening` while the orchestrator
  attaches the workspace on the executor, then `resident`. **Verified** in both
  directions of the cross-host run `193dbd8db`, and from the terminal and from the
  web form in the local provisioning run `46a3d0112`.

### When the executor cannot be reached

**Verified** (cross-host run `193dbd8db`, first attempt, over a real network with
no tunnel). `sessions.create` answered `opening`, and polling `operations.get`
returned `start_failed` with a message that begins `executor_unavailable:`:

```text
executor_unavailable: OTP could not start distribution or reach the peer; check
that epmd is reachable, the listen port is free, and the peer pins and
certificates match
```

That is the wording of the run's release. A release since then words the same
fault as `the peer could not be reached: it may be stopped, or its node name,
pins or certificates may not match`, because the dial cannot tell a stopped
peer from a refused certificate.

The terminal shows the same reason as `session startup failed
(executor_unavailable): <reason>` (**Pending**; the run used the control protocol).
The reason names what failed: the connection,
a refusal by the executor (full, wrong incarnation, workspace not registered), or
a contradicted declaration. The daemon also logs it, as `reason` on the
`daemon.session_start_failed` record with `class` `executor_unavailable`. A reason
that contains a path is left out of the log and stays in `operations.get`.

**A failed open leaves the session `reserved`.** In the first attempt, the
session's state was `reserved` afterwards, and `sessions.open` answered
`not_initialized` with the message `request refused`. A reserved row has no
database behind it. Only a `sessions.create` retry under the original request key
finishes it, so a client that sees `not_initialized` must send the create again
with the same key, not call `sessions.open`. The protocol documents this in
[the status table (section 3.4)](client-protocol.md) and in
[the control codes (section 7.2)](client-protocol.md). Fix the cause first, and
check it with section 9. A session that has opened once and then fails to reopen
stays `saved`, and `sessions.open` retries it on the same executor.

**Verified** (local provisioning run `46a3d0112`) for the reopen case. With the
executor stopped, `sessions.open` on a saved remote session answered `opening` and
then `start_failed` with the same `executor_unavailable:` message as above. The
session stayed `saved`, and the orchestrator logged `daemon.session_start_failed`
with `stage` `runtime_assembly`, `class` `executor_unavailable` and that `reason`.
After the executor was started again, `sessions.open` on the same session reached
`resident`.

### Once a session is open

**Verified** (cross-host run `193dbd8db`, both directions). With a remote session
resident, a scripted turn called `fs_write`, `bash`, `fs_read` and a `bash` that
ran `uname -n; pwd; git …`. The results came from the executor: its host name, its
checkout path and its git commit. The file the model wrote was on the executor and
nowhere on the orchestrator. Approval prompts still appear on the orchestrator's
clients.

**Verified** on one machine (local provisioning run `46a3d0112`, from the terminal,
with a scripted provider). The same four tool calls ran, and the file landed in the
registered workspace on the executor and nowhere under the orchestrator's home. One
machine cannot show a different host name, so that part of the check needs two
machines. On that run the `bash` call that ran `ls -la` exited 1 with `Operation
not permitted` for `.blobs/`, because the executor's sandbox protected that
directory inside the checkout, so the terminal summarised the turn as `1 failed`;
the model's other calls and the turn itself succeeded. The blob store has since
moved out of the checkout (it is `<state>/blobs/<session>` on the executor), so a
listing of the workspace no longer meets it. The executor creates `.codemode/` in
the workspace root with its own `.gitignore`, so `git status` there stays clean.
Stopping the session and opening it again reattached at the next incarnation, and
a command in a second turn read the file written in the first.

Stopping the session closed the executor's scope, recorded as `closed` with
`all_retired`. Opening it
again reattached at the next incarnation, and a command in the second turn read
the file written in the first.

A call in flight when the tunnel dropped also survived. A 75-second command was
started, the tunnel was cut after about 12 seconds in direction A (and mid-call in
direction B), and the tunnel came back 16 to 30 seconds later. The command ran
exactly once, and the model received its result after recovery. The rerun on
`61429be82` repeated that and added a longer partition in both directions: the
tunnel stayed down for 96 seconds, past the end of the command, and after the
reconnect the model still received the command's real result, read from the
executor's ledger, with the command run once.

### Background code mode and MCP servers

**Pending**. Written from the code and the shipped fixtures
`daemon_shipped_remote_background_test` and `daemon_shipped_remote_mcp_test`,
which run both daemons on one machine; no named run has repeated them.

A remote session runs `code_mode` with `mode: "launch"` as a local session does.
The program runs on the executor beside the checkout. Its record, the input the
model sends it and its progress stay on the orchestrator, and the model's
`check`, `send`, `join` and `cancel` work unchanged. If the connection drops,
the program keeps running and a program waiting for input waits for the
connection to return. If the executor restarts, every running program is
reported lost to the model. If the orchestrator restarts, a program that had
already finished keeps its result, and one still running is reported lost and
stopped.

An MCP server for a remote session runs on the orchestrator unless its table
says otherwise. To run it on the executor beside the checkout, give the
orchestrator's table `runs_on = "executor"` and put a table of the same name in
the executor's `loom.toml`:

```toml
# The orchestrator's loom.toml. The command is used only by local sessions.
[mcp.repo]
command = ["repo-mcp"]
runs_on = "executor"

# The executor's loom.toml. This command and key are the ones that run.
[mcp.repo]
command = ["/usr/local/bin/repo-mcp", "--stdio"]
api_key_env = "REPO_TOKEN"
```

The executor reads `api_key_env` from its own environment or its own
`[secrets]` table, so the key is set on the executor and never crosses the
connection. When a session opens, the orchestrator logs `mcp.ready` or
`mcp.unavailable` for each server it expects on the executor, with
`placement: executor`. An executor with no table for the name answers
`this executor declares no [mcp.repo] table`, and a program that imports
`cap/mcp/repo` is refused. Editing either table takes effect when the session is
next stopped and opened.

### Several executors: pools

With more than one executor you can let the orchestrator choose (**Pending**; the
shipped end-to-end test below covers it). A pool is a named list of executors in
the orchestrator's `loom.toml`:

```toml
[executors.box]
node = "exec@10.0.0.2"
platform = "linux/x86_64"
enforcement = "enforced"

[executors.spare]
node = "spare@10.0.0.3"
platform = "linux/x86_64"
enforcement = "enforced"

[pools.linux]
executors = ["box", "spare"]
platform = "linux/x86_64"
```

Create a session in the pool with `loom --pool linux --workspace proj`, or send
`pool` in place of `executor` to `sessions.create`. Every executor of the pool
needs a `[workspaces.proj]` of its own, because the orchestrator sends only the
name. `loom distribution provision` writes `[executors.<name>]` tables with no
declarations and no `[pools]`, so add both by hand. The rules are short:

- **Fewest sessions first, then listed order.** The orchestrator tries first the
  executor on which it has the fewest resident sessions, and the order the pool
  lists breaks ties, so an unused pool is tried as listed. The count is this
  orchestrator's own and says nothing of the machine's load or of what another
  orchestrator holds there. It goes to the next one only when the first could not hold the
  session: the connection to it failed, or it answered that it already holds the
  most scopes it admits (16 unless `LOOM_EXECUTOR_MAX_SCOPES` lowers it).
- **A session stays where it landed.** The first open records the executor in the
  session's own store. Every later open goes to that executor and never chooses
  again, because the checkout exists only there. If that executor is full or down,
  the open fails with `executor_unavailable:` and no other machine is tried.
  `loom sessions list` shows the session as `box:proj` once it has landed.
- **Declarations are claims you make.** `platform` is `<os>/<architecture>` as the
  system prompt writes it (`linux/x86_64`, `macos/arm64`), `enforcement` is
  `enforced` or `degraded`, and `toolchains` lists `codemode` or the key of an
  `[lsp.<name>]` server. A pool that sets one of them skips the executors that did
  not declare it. When a session attaches, the executor's answer is compared with
  its declaration, and a contradiction (an executor declared as `linux/x86_64`
  that reports `macos/arm64`) closes the scope and fails the open with both values
  in the message. Fix the file and open again.
- **A pool that is full everywhere fails and keeps nothing.** The next open starts
  from the whole pool again.

The repository's shipped end-to-end test boots an orchestrator and two executors
and creates sessions with `pool` over the control protocol. It checks that a pool
skips an executor that declares the wrong platform, that a contradicted declaration
closes its scope and fails the open, that a full executor is moved past, and that a
reopen into a full executor fails without moving. That test is not the cross-host
run. The terminal's `--pool` flag is covered by its own unit tests and was not run
against these daemons. The web home's "New session" form lists each pool under
"Runs on", as section 7 describes.

### Moving a session to another orchestrator

You can hand a remote session from one orchestrator to another while the
executor's checkout stays where it is. Use it to retire a machine that runs an
orchestrator, or to put a session where its owner now works. The session's
conversation database moves. The files, the checkout and the executor do not.

A session that lives on an executor moves with its checkout in place. A session that
works in a directory on the orchestrator moves only when the destination's row in this
daemon's `loom.toml` says where the directory goes: `checkout_executor`, one of this
daemon's executors, and `checkout_workspace`, a workspace that executor serves in
`worktree` mode (see [`[orchestrators.<name>]`](configuration.md#orchestratorsname)).
The daemon captures the directory, uncommitted edits and untracked files included,
sends it to that executor and has the executor check it out for the session, and the
move then goes on as for any session on an executor. The destination must list the
same executor. The directory must be the top of a primary checkout, and it is left as
it was. A session on an executor also has to have opened at least once, so that the
executor holds a scope for it, and no session can be archived.

**What you need** (**Pending** as a hand-run procedure; the shipped move test,
described below, runs it over the control protocol). Both orchestrators and the
executor are distribution nodes under one authority and one cookie (section 3).
Each orchestrator pins the other and the executor, and the executor pins both:

```toml
# On orchestrator alpha, the one that holds the session.
[executors.box]
node = "exec@10.0.0.2"

[orchestrators.bravo]
node = "bravo@10.0.0.4"
address = "wss://bravo.example.com:8443/v2/control"
```

```toml
# On orchestrator bravo, the one that will receive it.
[executors.box]
node = "exec@10.0.0.2"

[orchestrators.alpha]
node = "alpha@10.0.0.1"
```

Each `[orchestrators.<name>]` node must also be a `[[distribution.peers]]` entry.
The name is yours to choose, and each daemon uses its own name for the other.
`address` is optional, and is only what a client is told when it asks the wrong
orchestrator where a session is. The receiver must list the sender as an
orchestrator, because it recognises the machine that hands it a session by its
node, and it must list the same `[executors.box]`, because it attaches to the
executor when the session opens. A session registered on the executor under one
name is attached under that name, so the executor name must match on both.

**1. Pick the session.** On the orchestrator that holds it, list the sessions and
find the one on the executor:

```sh
loom sessions list
```

A remote session shows its workspace as `box:proj`. The first column is the
session id.

**2. Start the move.** Name the session and the orchestrator that receives it:

```sh
loom sessions move 0198c0de-0000-7000-8000-000000000001 --to bravo
```

It prints `moving 0198c0de-0000-7000-8000-000000000001 to bravo (operation
<id>)` and returns. That means the daemon has stopped the session, recorded the
move, and will carry it out. The command waits up to seven seconds for the move to end:
a move the receiving orchestrator refuses in that time exits 1 and prints the
receiver's reason, for example that it lists no `[orchestrators.<name>]` for this
node. A move still going after the wait prints the line above and exits 0, and a
refusal that comes later is only in the daemon log as `daemon.move_aborted`. Asking
again for the same destination prints the same operation. Naming a destination that is not in the
`[orchestrators.<name>]` tables is refused with `orchestrator_unknown`. A local
session is refused with `not_movable` when the destination's table names no
`checkout_executor` and `checkout_workspace`, and so is a session that was moved here
until the orchestrator it came from has finished that move; ask again a little
later. The refusal says which: the command prints the code and the daemon's
sentence, for example `not_movable: this session works in a directory on this
machine; to move it, [orchestrators.bravo] needs checkout_executor and
checkout_workspace`.

**3. Wait for it to finish.** On the source, a session that is moving cannot be
opened. `sessions.open` answers `moving`, naming the destination and the
operation. When the move finishes it answers `not_owner`, naming the destination
and the address in your `[orchestrators.bravo]` row, and `sessions.get` reports
`moved` with `to`. The control protocol reports both
([client protocol, sections 3.5 and 3.27](client-protocol.md)). A move of an
ordinary session takes seconds: the executor closes the scope, the file is
copied, and the receiver checks it. The source daemon's log records
`daemon.move_finished` when it ends.

**4. Open it on the receiver.** Connect to the receiver as you would to any
orchestrator, with a credential for that daemon:

```sh
loom --addr wss://bravo.example.com:8443/v2/control --session 0198c0de-0000-7000-8000-000000000001 --token-file ~/bravo-owner.token
```

The session is saved there, so the terminal opens it. The executor attaches it at
the next incarnation, and a tool call reads the files the first incarnation wrote.

**What to expect.** The shipped move test runs three real daemons, two
orchestrators and one executor, and checks each of these over the control protocol
(**Verified**, the test `daemon_shipped_remote_move_test` on commit `56b384df4`,
on macOS). The `loom sessions move` command and the terminal launch above were not
run by hand.

- The executor's scope for the session is closed `all_retired` at incarnation 1
  before the copy is cut, and a background job the session had started is gone, so
  the file it appended to stops growing. A move does not carry running processes.
- The source keeps its file as `<id>.db.moved` and no file under the session's
  name. The receiver has the file under its sessions directory.
- The receiver opens the session at incarnation 2. The source's old token is
  refused by the executor.
- With `LOOM_MOVE_CRASH_AFTER` halting the source after each of the six steps, a
  restart finishes the move without being asked, and the session ends in the same
  place as a move with no fault. That variable belongs to the test; an operator
  never sets it.

**A session that works in a directory.** **Verified** by hand for the clean path
(the live drive of 2026-11-13 on commit `024afdadf`, three daemons under separate
homes on the loopback address and a scripted model provider; the record, with
the defects it found, is in [docs/review/distributed-1137.md](review/distributed-1137.md)).
It needs four things beyond the tables above, and the drive failed or stalled
without each of them:

- The source's row for the destination names the place. The keys go in the
  source's table, not the receiver's:

  ```toml
  # On orchestrator alpha, the one that holds the session.
  [orchestrators.bravo]
  node = "bravo@10.0.0.4"
  checkout_executor = "box"
  checkout_workspace = "proj"
  ```

- The executor's workspace is in `worktree` mode and its `root` is a primary
  checkout. `loom distribution provision` writes a `shared` workspace, so add
  `mode = "worktree"` to `[workspaces.proj]` by hand. Get the name right before
  the first move: an executor binds a session's scope to the first workspace it is
  asked for, and a move that was refused or stalled over a wrong name cannot be
  retried with a right one (the review's finding 1).
- The source has a global Git identity, in the `~/.gitconfig` of the user that
  runs `loomd`. Without one, the capture of a directory with uncommitted work is
  refused.
- A `loomd` started from a checkout (`bin/loomd` from `make server-shipment`)
  does not find the `loom-exec` built beside it. It takes the first `loom-exec` on
  `PATH`, and a helper installed elsewhere failed the capture. Start every daemon
  with `--helper <checkout>/bin/loom-exec`.

`loom sessions move <id> --to bravo` prints `moving <id> to bravo (operation
<id>)` and returns; a small checkout was on the executor and open on the receiver
in about four seconds. How the move ended is in the source daemon's log
(`daemon.move_finished` or `daemon.move_aborted` with the reason), and the command
shows nothing more. The checkout step writes one line for each stage on the source
(`daemon.move_checkout_captured`, `_sent`, `_applied` and `_closed`, each with the
session, the operation, the state's short hash, its size and the stage's duration in
milliseconds), and the receiver writes `daemon.move_imported` and
`daemon.move_activated`. On the executor the branch `loom/<session>` holds the
directory's history and one `Working snapshot` commit with the uncommitted and
untracked files; the receiver's first open makes the tree, which is removed again
when the session stops. The directory on the source is not changed, the session
there answers `not_owner`, and the first `git status` on the box is clean. The
session's original branch name does not travel. Two limits to know: `--abandon` is
refused in a deployment without a session directory (`not_movable: only a
directory member can abandon a move, and this daemon is not one`), so a stalled move there ends only by being fixed or finished; and a move
that is aborted after the checkout landed and then asked for again, with the
uncommitted work discarded on the source in between, finishes with the earlier
snapshot on the executor (the review's finding 2). A repository whose attributes
name a filter driver is refused by the capture.

**When a move does not finish.** The source retries a move that cannot proceed and
keeps it as `moving` in the meantime, so the session is not lost and is not served
by two orchestrators. The reason is in the source daemon's log as
`daemon.move_stalled`, written after the first, second, fourth, eighth attempt and
so on (the line carries `attempt` and `stalled_ms`) until it clears:

| Reason in the log | What to check |
|---|---|
| `the orchestrator bravo did not answer` | The receiver is down, the nodes are not connected, or its pins are wrong. Section 9 has the checks. The move continues when it answers. |
| `the executor box did not answer the close` | The executor is down, or the source does not list it. The move continues when the executor answers. |
| `the session file is held by ...` | A writer's lease has not expired, as after a crash of this daemon. Wait; it is at most a minute. |
| `this daemon does not list an orchestrator named bravo` | The configuration changed after the move began. Restore the `[orchestrators.bravo]` row and restart the daemon. |

A move that ends is logged as `daemon.move_aborted` with the reason, and the
session is the source's again and can be opened there. The reasons are final: the
executor could not prove it had retired every child of the scope; the file is
larger than 256 MiB or fails its own checks; or the receiver refused. The receiver
refuses when it does not list the sender, does not list the executor, holds the
session already, or finds that the copy's scope is not closed cleanly. Its own log
has `daemon.move_refused` with the same words. Fix the cause and start a new move.

A daemon that restarts resumes every move it had in flight. A receiver that is
restarted in the middle holds at most a partial file, which is never taken for a
copy, so the source sends the file again from the start.

**What does not move.** The memory the session remembered stays with the source's
workspace. Members and their grants stay on the source, which still lists them for
a session it no longer serves; the receiver's owner grants access on the receiver.
Nothing follows a client from the source to the receiver, so a client that held
the session open reconnects to the receiver and catches up from there.

The source keeps a tombstone. `sessions.get` and `sessions.list` still carry the
record, saved, with a `moved` member naming the new owner, and opening it, archiving
it, restoring it or deleting it names the new owner. The terminal's `loom sessions
list` and the web home do not draw the tombstone as a session of the source: the new
owner lists it, and `loom sessions list --all` shows it under that orchestrator's
section (protocol-change/085). The tombstone is what stops a late message of the move from bringing the session back,
and what lets the session return to the source later: moving it from the receiver
back to the source is a new move, and the source takes it in over the tombstone.
If you remove `[distribution]` from a daemon while a move is in flight, the move
cannot resume, and the daemon logs `daemon.moves_cannot_resume` at startup.

### The session directory: ownership in a Khepri cluster

With two orchestrators, each one's catalogue decides which sessions it owns, and
a daemon asked about a session it does not hold asks the others. A deployment
can instead keep one authoritative record of each remote session's owner in a
Khepri cluster whose members are the orchestrators and the executors
([the session directory](architecture/directory.md),
[protocol-change/083](../protocol-change/083-khepri-session-ownership.md)). Choose
it when you run two orchestrators and want a move that can be abandoned when the
receiver goes silent, lookups that never wait on a peer that is down, and the
record that failover will need. Everything above still applies; this adds to
it.

**What you need** (**Pending** as a hand-run procedure; the shipped tests
described below run it with three daemons). Three, five or seven members,
because the cluster commits a write only while a majority of members is up. Two
orchestrators and one executor is the smallest useful set: any one of them can
be down. Every orchestrator listed under `[orchestrators.<name>]` must be a
member, and every member must pin every other member, executors included,
because any member can become the cluster's leader.

With `loom distribution provision --static`, list the members at the top of the
plan by their plan names. Provisioning then peers every member with every other and
writes the `[directory]` table into each member's bundle. Without `--static` the
same `directory = [...]` line seats those members as voters in the ledger and the
bundles carry no `[directory]` table; "With a membership ledger" below has the
rest:

```toml
directory = ["alpha", "bravo", "box"]
```

By hand, every member's `loom.toml` names the same members by node:

```toml
[directory]
members = ["alpha@10.0.0.1", "bravo@10.0.0.4", "exec@10.0.0.2"]
```

**1. Create the cluster once.** On one member, with its daemon stopped, run the
bootstrap through the same launcher and options file the daemon uses:

```sh
LOOM_DISTRIBUTION_OPTFILE=/etc/loom/dist.options \
  loomd directory bootstrap --state-dir /var/lib/loom --config /etc/loom/loom.toml
```

It prints `created the directory cluster on <node> in <state-dir>/directory`
and names any member it could not reach. It refuses when this member already
has a store, and when a member it reaches already runs one, because either
would start a second cluster. Run it once per deployment, never again: a member
that lost its disk rejoins by itself.

**2. Start the daemons.** Start the bootstrapped member first, then the others.
Each joins the cluster by itself as a non-voter, catches up, and becomes a voter.
The control command `directory.status` reports the configured members, the
members in force with their votes, the leader, and whether this member has
joined ([client protocol](client-protocol.md)). There is no terminal command for
it yet.

**What changes.**

- A remote session is created only if its record can be written. Without a
  majority, `sessions.create` for an executor or a pool is refused `no_quorum`;
  the reservation stays and the same request key completes it later. A local
  session is created as before, without a majority; its record is written a few
  seconds later, or once the majority returns.
- Opening a session, running it, its tool calls and archive and restore never
  touch the cluster, so they work without a majority.
- A daemon asked about a session it does not hold answers from its own copy of
  the records: `not_owner` with the owner, at once, even when the owner is down.
  `owner_unreachable` is no longer sent. Local sessions are recorded too, so
  the other orchestrator redirects to a local session's owner and peer mail to
  it is delivered; a local session created in the last few seconds, or while the
  cluster had no majority, is `not_found` elsewhere until its record lands. A
  deleted local session's record can be left behind (always, for a delete from
  the web page); it names the right orchestrator, which answers `not_found`.
- A move is decided by the record. If the receiver stays silent for thirty
  minutes while the cluster has a majority, the source abandons the move and
  serves the session again, unless the receiver had already taken it, in which
  case the source keeps asking and the move finishes when the receiver answers.
  The owner can abandon a move at once with `sessions.move` and
  `abandon: true`. A move that cannot write the record for
  want of a majority logs `daemon.move_stalled` with the cluster's reason, waits
  for the majority, and does not count toward the thirty minutes.
- Deleting a remote session needs a majority, and is refused `no_quorum`
  without one; the session stays closed and the delete is finished once the
  majority returns.

**With a membership ledger.** **Verified** (the emulator test
`ledger_directory_test`: three voters, a learner, a refused revoke and a leader
change over real TLS distribution; the shipped `loomd` processes are **Pending**).
With a ledger (section 3a) the directory has no `[directory]` table. Each member's
ledger entry says whether the node is a `voter`, a `learner` or outside the
directory, and the members are the nodes the ledger seats.

1. Put the directory's voters in the plan, as above, and run `provision` without
   `--static`. Three to seven voters, and every orchestrator among them.
2. Create the cluster on one voter with `loomd directory bootstrap` as in step 1
   above. The configuration needs no `[directory]` table; the command reads the
   ledger and refuses a node that is not a voter in it.
3. Start the daemons. Each joins by itself in the seat its entry gives it.
4. Add members while the deployment runs: `loom distribution enroll NAME ...
   --directory voter` for an always-on machine (the directory takes at most seven
   voters), `--directory learner` for a machine that should read the directory
   locally without ever counting toward the majority, and the default `none` for a
   laptop. The new machine installs its bundle and starts; it joins the cluster
   when it connects. A learner's own `directory.status` may answer that there is no
   quorum until the next write reaches it, but its local reads are served at once.
5. `loom distribution revoke NAME` takes a member out. The pin is cut and the node
   disconnected at once, and the Ra leader removes it from the cluster within a few
   seconds. `revoke` refuses to leave the directory with fewer than three voters
   unless you pass `--force`: until Ra commits the removal the revoked voter still
   counts toward the majority, so with three voters the two that remain must both
   be up. If you do force a revoke that leaves two voters, revoke the follower and
   not the leader: revoking the leader, or giving it the standing `none` by hand,
   leaves a directory that cannot elect.

If you enroll a name again after revoking a directory member, on the same disk,
install the new bundle and start the daemon. The member notices that the cluster
no longer lists it, logs `daemon.directory_not_a_member`, and joins again in the
seat its entry gives it; `directory.status` shows it as not joined until then.
Nothing needs to be removed by hand.

**A member that loses its disk.** Stop it, give it a fresh state directory (or
keep the catalogue and delete only `<state-dir>/directory`), and start it. It
removes its old identity from the cluster, joins as a non-voter and becomes a
voter once it has caught up. Do not run the bootstrap. Losing the disks of a
majority of members at once is not a rejoin; it is a restore from backup.

**Adding the directory to a running deployment.** Let every move finish first.
Then add `[directory]` and the pins between members to every member, bootstrap
one member with its daemon stopped, and restart them all. A member that was
started with `[directory]` before any cluster existed can still be the one you
bootstrap: the files its daemon wrote are not a store. If the command says the
member already holds a store and no cluster exists, it names the directory to
remove. Each orchestrator
copies its catalogue's remote sessions into the cluster the first time it has a
majority, and logs `directory.migrated` with the count, or
`directory.migration_conflict` for a session whose record already names another
orchestrator.

A member seeds once per node name. Do not remove `[directory]` from a seeded
member and add it back later, and do not change a member's node name: remote
sessions created in between have no record, and moving one would set it aside
as deleted. To take a member out of the directory, move or delete its remote
sessions first; to rename one, decommission it and bootstrap or join it again as
a new member.

**What to expect** (**Verified**, the shipped tests on macOS on the branch
`directory/khepri`, three real daemons as members):
`daemon_shipped_remote_move_test` (the member variants: one clean move, and the
source halted after each of the six steps), `daemon_shipped_directory_test` and
`daemon_shipped_peer_mail_test` (the member variants), and
`daemon_shipped_directory_quorum_test` (two of three members killed and
returned; a member's directory deleted and rejoined). The commands above were
not run by hand.

### Quick start D: hand a workspace to another orchestrator's child

This is the one procedure on this page that moves a repository between two
orchestrators rather than a tool call to an executor. A model on one orchestrator
(the box, in this example) starts a child on another (the laptop) and asks that the
child begin in a copy of the box session's workspace, uncommitted edits included.
When the child finishes, the commits it made come back to the box as one ref. The
design is [protocol-change/107](../protocol-change/107-state-transport.md).

**Verified** (state-transport drive for loom #1137, on commit `5f4ebffa5`, on one
Mac with the box and the laptop as two daemons under separate home directories on
the loopback address, with a scripted model provider). The numbers below are from
that run. The loopback address says nothing about a real network.

**What you need.** Two orchestrators under one authority and one cookie, each
pinning the other (sections 3 and 4). Git on both machines. A git checkout on the
box that the box session works in: a primary checkout, with `.git` a directory and
not a linked worktree. A directory on the laptop for the copies.

#### Provision and install

Write a plan with two orchestrators and no executor. Each daemon's bundle pins the
other, so neither needs a list of the other (**Verified**, same run):

```toml
[[node]]
name = "box"
role = "orchestrator"
erlang_node = "box@127.0.0.1"
listen_port = 9311

[[node]]
name = "laptop"
role = "orchestrator"
erlang_node = "laptop@127.0.0.1"
listen_port = 9312
```

```sh
loom distribution provision plan.toml out --static
loom distribution install out/box.loombundle --home $HOME/loom-demo/box
loom distribution install out/laptop.loombundle --home $HOME/loom-demo/laptop
```

Each `install` prints the command that starts its daemon, as in section 4. Both
daemons listen for control clients on their own `--bind` address, which is a
different port for each when they share a machine.

#### The box's configuration

The box names the laptop as an orchestrator it can start children on, and has the
model catalogue its own session uses. Append to
`$HOME/loom-demo/box/.loom/loom.toml`:

```toml
[orchestrators.laptop]
node = "laptop@127.0.0.1"

[models.main]
dialect = "anthropic"
api_key_env = "ANTHROPIC_API_KEY"
model_id = "<the model id your provider expects>"
context_window = 200000
max_output_tokens = 8192

[roles]
main = ["main"]
```

#### The laptop's configuration

The laptop is where the child runs, so the laptop holds the table that says what a
child from the box may do ([`[spawners.<name>]`](configuration.md#spawnersname)),
the model catalogue the child uses, and a row for the box so that the child can
report upward. Append to `$HOME/loom-demo/laptop/.loom/loom.toml`:

```toml
[orchestrators.box]
node = "box@127.0.0.1"

[models.child]
dialect = "anthropic"
api_key_env = "ANTHROPIC_API_KEY"
model_id = "<the model id your provider expects>"
context_window = 200000
max_output_tokens = 8192

[roles]
main = ["child"]
subagent = ["child"]

[profiles.review.roles]
main = ["child"]
subagent = ["child"]

[spawners.box]
node = "box@127.0.0.1"
directory = "/abs/path/on/the/laptop/work"
profile = "review"
seed = "workspace"
```

The keys that matter here:

- `profile` is required. It names a `[profiles.<name>.roles]` table, and the
  child's session takes its models from it. A spawner without one is refused when
  the file loads.
- `seed = "workspace"` is what lets the box send a workspace. The default is
  `"none"`, which refuses every spawn that carries one (see below).
- `directory` is where the copies are made, under `<directory>/seeds`. A copy is
  built in `<state root>/seed-staging` and renamed into place, so `directory` must
  be on the same filesystem as the laptop's state root, and it must be an absolute
  path with no `..`. The `executor` and `pool` placements take no copy in this
  release.

#### Spawning is one direction at a time

Spawning from the box onto the laptop needs the box to hold an
`[orchestrators.laptop]` row and the laptop to hold a `[spawners.box]` table. Pairing
writes what one direction needs, so the reverse, a model on the laptop starting a child
on the box, needs `[orchestrators.box]` on the laptop and `[spawners.laptop]` on the
box, written by hand, and a restart of the daemon that gained a table, because a
daemon reads its tables once at start. Loom does not widen who may spawn where on its
own. `loom deployment status` shows the state of the machine you run it on, in a
`SPAWNING` section with one line for each peer:

```text
SPAWNING
  this machine can spawn on laptop; laptop cannot spawn here; to enable the other direction, add [spawners.laptop] on this machine and restart the daemon
  this machine can spawn on desk; desk can spawn here (seed workspace)
```

A line says whether an `[orchestrators.<peer>]` row exists on this machine (it can
spawn on the peer), whether a `[spawners.<peer>]` table exists here (the peer can spawn
here, with that table's `seed` of `none` or `workspace`), and, when only one direction
exists, which table to add here for the other. The peers are matched by their node and
not by the key of the table, and a spawner for which no row exists is listed too. The
command sees this machine's configuration and not the peer's: whether the peer admits a
spawn is decided by its own `[spawners.<this machine>]`, which `loom deployment status`
on the peer shows from its side. The Admin page's Deployment section draws the same
lines under the pools.

Each daemon needs a model key in its own environment for the model that `api_key_env`
names. The child's loop runs on the laptop, so in a real deployment the laptop needs
its own model key, and the box needs one for the session that spawns. The scripted
provider of the drive ran on the loopback address and ignored its key, but the
anthropic dialect refuses to dispatch when the variable `api_key_env` names is unset
or empty, with `secret ... is not available`. The drive gave each daemon a placeholder
string for that reason. A scripted provider therefore needs a placeholder value, and
a real provider needs the real key. What the laptop never holds is a forge or push
credential of the box's: the box sends a bundle of the repository's commits and
working files, and neither its Git configuration nor its credential helpers go with
it. The working files go as they are, though. A file that `.gitignore` excludes is not
sent, and an untracked file that it does not exclude is, so keep a credential file out
of the workspace or ignore it.

#### Git identity, on both machines

The snapshot of a workspace with uncommitted work is a commit, and Git needs an
author for it. Loom uses the operator's **global** Git identity on the box and
invents none. Set it on the box before the first spawn:

```sh
git config --global user.name "Your Name"
git config --global user.email "you@example.com"
```

A setting in the repository itself is not used for the snapshot. Without a global
identity, a spawn of a workspace that has uncommitted changes is refused with
`Git could not create the working snapshot commit: the operator's global Git
configuration has no user.name or no user.email`. A clean workspace needs no author.

The laptop needs the same for the child's commits. A child's tools see the laptop
operator's global identity, and without one the child's `git commit` fails with
`Author identity unknown` until it supplies an identity of its own. The scripted child
of the drive did that with `git -c user.name=... -c user.email=... commit`. If the
child's commits come back under an author you did not expect, check the laptop's
global configuration first.

#### Spawn, and what you see

Start both daemons, open a session on the box in the checkout, and have its model
call `agent_spawn` with `on: "laptop"` and `context: "my_workspace"`, then
`agent_wait` for the child. Do this from tool calls and not from a code-mode program:
a program is itself a tool call that holds the workspace the copy has to wait for, and
the spawn is refused with a message that says so.

**Verified**, same run, with the box checkout holding a modified tracked file and an
untracked file:

- On the laptop, `<directory>/seeds/seed-<16 hex digits>` is a git repository on
  branch `loom/seed-<16 hex digits>`. Its files equal the box checkout's, the
  modified and the untracked bytes included, and its history is the box's history
  plus one commit named `Working snapshot` that holds the uncommitted bytes.
- The box checkout does not change. The drive compared every file's hash and the
  full list of refs before and after, and they were equal.
- After the child commits in the copy and the box's `agent_wait` reports it finished,
  the box has `refs/loom/children/<child>/<tip8>`, where `<child>` is the last
  segment of the child's name and `<tip8>` is the first eight characters of the
  returned tip. `git log` of that ref on the box shows the child's commit on top of
  `Working snapshot`. Edits the child left uncommitted in its copy do not come back.
- The returned history includes the `Working snapshot` commit, so the box's
  `.git` now holds the box's own uncommitted bytes as a commit. A command that
  pushes every ref, such as `git push --mirror`, carries it.

Each side writes one info line when a state arrives, which an operator can follow
without a debugger. The box logs `remote_spawn.state_sent` with the short hash, the
size in bytes and the time the transfer took. The laptop logs
`remote_spawn.seed_placed` with the spawner, the copy's name, the short hash and the
size. The box logs `remote_spawn.commits_applied` with the child, the ref, the number
of commits and the returned state's short hash and size. None carries a path of
either machine.

#### With `seed` unset

With the laptop's `[spawners.box]` table lacking `seed`, or set to `"none"`, the
spawn is refused and nothing is started (**Verified**, same run). The model sees:

```text
the orchestrator `laptop` refused the spawn, and nothing was started: it will not
start a child from the state: this machine's table [spawners.box] has seed = "none",
so it takes no workspace with a spawn. Its owner can set seed = "workspace" to allow it
```

The box has already captured the workspace and stored the bundle by then, because the
refusal is the laptop's and the laptop is only asked after the capture. The refusal
costs the box that capture, not a child.

#### A large workspace, and a daemon that is killed

**Verified**, same run, with a box checkout that held a 100 MiB file. The state was a
bundle of 104,890,392 bytes. It crossed the loopback link in about 1.3 seconds.

The laptop daemon was then killed with SIGKILL (`kill -9`) after 40,632,320 bytes had
arrived and was started again. The partial file stayed in the laptop's state store.
The box's outbox resent the spawn, the laptop reported the bytes it held, and the sender
continued from that offset and did not start over. The whole bundle was in the laptop's
store 2.6 seconds after the restart began, the copy was built, and the child ran and
returned its commit to the box as in the first case.

One thing to expect after a kill, stated as it was observed: for about 45 seconds
after the restart, opening the delegate session failed on the laptop and its log
carried `daemon.session_start_failed` at error level with `class` `lease_held`, once
per attempt. The session's file still held the dead daemon's writer lease, and the new
daemon cannot take it until it expires on its own. The spawn did not fail for the
operator. It waited, and the child's commits arrived about 47 seconds after the
bundle had been complete. Nothing was lost, and the log lines are the cost.

#### What to check if it does not work

| What you see | What it means |
|---|---|
| `Git could not create the working snapshot commit` | The box has no global Git identity. Set it as above. |
| `... has seed = "none"` | The laptop's `[spawners.box]` has no `seed = "workspace"`. |
| `a program cannot start a child with context: my_workspace` | The call came from a code-mode program. Make it from a tool call. |
| `this orchestrator cannot capture a workspace: it keeps no state store or has no sandboxed Git` | The box daemon started without a sandbox helper. Run `make sandbox` for a development build, or use a release. |
| `the spawner's directory is not usable on this machine` | `directory` does not exist on the laptop, or is not a directory the daemon can resolve. |
| `the orchestrator laptop did not answer in time` | The laptop is down, restarting (see the lease note above), or not pinned. The box keeps asking, so check `agent_roster` before spawning again. |

## Pairing two of your own machines

For two machines you own on one tailnet there is a shorter way than
provisioning a distribution. It uses the untrusted link, so the machine that
runs the tools never becomes an Erlang peer of the one that runs the model. Both
need a `loom.toml`, which both commands add to.

On the machine that runs the model (say the box):

```sh
loomd pair hands mac mac.tailnet-name.ts.net
```

It prints one line that holds a private key. On the machine whose files and
commands the sessions should use:

```sh
loomd pair join 'loom-hands:…' --workspace app=/Users/me/code/app
```

The folders are chosen here and nowhere else. The listener binds the machine's
Tailscale address on port 4370; `--listen` names another. Restart both daemons,
then create a session on the box with executor `mac` and workspace `app`. Run
the pair of commands the other way round for the reverse direction. A session
whose tools run on a sleeping laptop waits until it wakes. A workspace under
`/tmp` fails, since the jail replaces `/tmp`.

This has been run between two daemons on one Linux host, not across two
machines.

## 8. Verify it is working

| Check | How | Status |
|---|---|---|
| Each daemon booted on TLS distribution | `epmd -names` on that machine lists its node name. A dial-only orchestrator (section 5) does not appear. | **Verified**, cross-host run `193dbd8db` (the box listed its executor and the Mac its orchestrator), and local provisioning run `46a3d0112` (both nodes listed, the executor at its `listen_port`) |
| The options file matches the config | The daemon started with `LOOM_DISTRIBUTION_OPTFILE` and did not exit with an options message | **Verified**, both runs |
| The peer answers as itself | `printf '\x00\x01n' \| nc -w 3 <host> 4369` prints `name <node> at port <n>`, and `openssl s_client -connect <host>:<port>` shows the node's own certificate | **Verified**, cross-host run `193dbd8db`: in the first attempt the `s_client` check showed a provider proxy's certificate, and in direction A the `epmd` request printed the node's name through the tunnel. In the local provisioning run `46a3d0112` the `epmd` request listed both nodes and `s_client` showed the executor's own certificate (`CN=box`, issued by the deployment's authority) |
| The TLS handshake and pins | `openssl s_client` with the peer's certificate (section 4) shows `Verification: OK` | **Verified**, local provisioning run `46a3d0112`: `Verification: OK`, `Protocol: TLSv1.3`, and the pin recomputed with `openssl dgst -sha256` equal to the `sha256` in the orchestrator's `[[distribution.peers]]` |
| The orchestrator is connected to the executor | On the executor, an established connection on its `listen_port`: `lsof -nP -iTCP:9100 -sTCP:ESTABLISHED` (macOS) or `ss -tn state established '( sport = :9100 )'` (Linux), with your `listen_port` for 9100. The daemon connects when a remote session opens, so create one first. | **Verified** on macOS, local provisioning run `46a3d0112`: after a session opened, `lsof` listed the connection from the orchestrator's VM to the executor's `listen_port`, established at both ends. The `ss` form is **Pending**. |
| The orchestrator reaches each executor | `loom deployment status` on the orchestrator. It connects to every node in `[executors]` and `[orchestrators]` and prints `ok` or `down` with a one-word reason, with no session needed. `loom deployment executors` lists the executors and pools a session can be created on. A first connection can read `down` (`timeout`) because the TLS handshake outlasts the one second the daemon waits; run it again. | **Verified** by `daemon_shipped_deployment_test` (two shipped daemons: `ok`, then `down` once the executor's process ended). The text output was not run by hand against them. |
| A tool ran remotely | Create a remote session, ask for `uname -n` and `pwd`, and compare with the executor's host and checkout. Check that a file the model wrote exists there and not on the orchestrator. | **Verified**, cross-host run `193dbd8db`, both directions. On one machine (local provisioning run `46a3d0112`) the file check passed, and the host-name comparison cannot tell the two roles apart. |

Where things land on a remote session (**Verified** for the files, same run): the
checkout and the files a tool writes are on the executor, under the workspace root.
The conversation database, approvals and `~/.loom` stay on the orchestrator. The
`.codemode` work directory is in the workspace root on the executor too
(**Verified**, local provisioning run `46a3d0112`). A session's blob store is
`<state>/blobs/<session>` in the executor's state directory, kept across a close
and reopen.

The daemon prints JSON lines to its standard output. When a boot check fails, it
prints one plain line first (see below) and exits with status 1.

## 9. Troubleshooting

**`[distribution] is configured but this VM was not booted with -proto_dist
inet_tls`** (**Pending**). You started the daemon without
`LOOM_DISTRIBUTION_OPTFILE`, or you started it by some route that does not use
`bin/loomd`. A daemon that `loom` starts needs nothing from you: the client
renders `<state>/distribution-launch.options` and sets the variable itself, unless
your environment already names a file, which it then uses as it is (**Verified**,
the isolated-home run in section 5). For a daemon you start yourself, generate the
options file and start through `bin/loomd` with the variable set. The daemon exits
without opening anything.

**`... booted without -ssl_dist_optfile`, or `ERL_FLAGS` conflicts.** `ERL_FLAGS`
must not set `-name`, `-sname`, `-setcookie` or `-ssl_dist_opt`. Remove those.
Other flags, such as `-dist_listen false` and `-start_epmd false` (section 5), are
accepted.

**`... options file is not private or was generated from a different
configuration`.** Rerun `loomd distribution options` after editing
`[distribution]`, or install the bundle again.

**The daemon exits with `no epmd answers on port N and Loom could not start
one`** (**Pending**). Nothing answered `epmd`'s question on loopback port `N`, and
the daemon could neither find an `epmd` executable (the release's
`erts-<version>/bin/epmd`, then `PATH`) nor get one to answer within three seconds.
`N` is 4369 unless `ERL_EPMD_PORT` was set. Check that an `epmd` exists, that
nothing else holds port `N` (a process that accepts connections and never answers
produces this message), and that `ERL_EPMD_PORT` and `ERL_EPMD_ADDRESS` are set the
same way for the daemon and for the `epmd` you started yourself, if any. Earlier
builds reported this case as a credential problem.

**The daemon exits with `OTP could not start distribution although epmd
answers`** (**Pending**). `epmd` is up but OTP refused to start the node. The usual
causes are a `listen_port` that another process already holds, a node name that
another VM on the machine has registered, and a node name whose host does not
resolve on this machine. `epmd -names` lists the names that are registered.

**The daemon exits with a message about credentials.** One of the four files is
missing, too large, or too open; the key and the cookie must be mode 0600; the
cookie must be 16 or more characters of `A-Z a-z 0-9 _ -` with no trailing
newline; the cookie path must be exactly `$HOME/.erlang.cookie` for the user
running the daemon (a different `HOME` means a different file); and this node's
certificate must carry its own node name as a DNS name. Check the name with
`openssl x509 -in cert.pem -noout -ext subjectAltName`.

**After an executor restart, a remote session will not open: `could not prove N
children of the closed scope are gone`** (**Pending**). The executor daemon
restarted while the session was open. A session that makes a tool call after the
restart is not affected: the orchestrator sees that the executor has no workspace
for the scope, attaches again under the same token, and runs the call. This
refusal is for a session that closed before it made another call. The new daemon
has no workspace for the session's scope, so when the session closed, the executor could not prove the
scope's processes were gone and recorded unknown cleanup. It refuses every open of
that session after that, and a scope that was left closing by a daemon that ended
in the middle of a close is refused the same way (`... is closing`). The open does
not retry, because the executor will not decide for itself that the processes are
gone. Check on the executor that nothing from the session still runs, stop the
executor daemon, and release the scope:

```sh
loom executor release SESSION --state-dir ~/.loom
```

`SESSION` is the session id in the refusal. The command closes the scope as retired
and records the release in the executor's ledger, and it refuses to run while the
daemon is up. A daemon started while it runs is refused, and `loom` may report that
the daemon is still starting until you start it again. Start the daemon again and open the session. It reopens the scope, even when the orchestrator never recorded the close that the release replaced. A
scope that is open is refused by the command, because its session may be running:
close the session first. See "Releasing an executor's stuck scope" in
[configuration](configuration.md).

**An executor reports a scope open for a session that no longer exists, and
holds a slot at its limit** (**Pending**). A child agent that runs in its
parent's own session on the orchestrator keeps that session open until its idle
close (`idle_close_s`) or the parent's deletion. If the orchestrator and the
executor stop together, the orchestrator's close at shutdown can go unanswered,
nothing records it, and after the restart nothing closes the scope. The plain
release refuses an open scope. When the executor daemon is stopped and the
orchestrator that owned the session no longer runs it, so no process of the
session remains, release it on your word:

```sh
loom executor release SESSION --processes-gone --state-dir ~/.loom
```

The command still refuses to run while the executor daemon is up, and it closes
the scope as retired, as any release does. If the session still exists on a
running orchestrator, its next open reopens the scope at the next incarnation.
Do not use the flag while the session is live: the executor would lose the scope
under a session that is using it, and children the session started would keep
running. A scope that holds a worktree keeps its record, and the tree stays on
disk. The command prints the path, and `loom executor release --worktrees`
removes a tree with no changes; a tree with changes needs `--force-session
SESSION`. The orchestrator's log has a `workspace.close_lost` warning naming
the session, the executor and the incarnation for each close that went
unanswered.

A worktree workspace leaves one more thing behind. Deleting a session on the
orchestrator never reaches the executor, so the session's tree stays in
`<state dir>/worktrees/<workspace>/<session id>`. With the daemon stopped,
`loom executor release --worktrees --config /path/to/loom.toml` removes the trees
that hold no changes, keeps the ones that do, and never deletes a branch; name a
session with `--force-session` to remove its tree whatever it holds. The branches
`loom/<session id>` accumulate, one for each session, until you prune them with
Git.

**A remote session fails to open with `executor_unavailable:`.** The reason after
the colon says what to check. It is in `operations.get` and in the daemon's
`daemon.session_start_failed` log record. For an unreachable executor, work
through these checks from the orchestrator's machine, in order.

1. The executor's node name host resolves, and the address is the one the
   orchestrator really reaches (or the tunnel's address, section 5).
2. `epmd` on that address answers. **Do not trust `nc -vz <host> 4369`.** Behind a
   TCP or TLS proxy, as on some hosted VMs, it prints `succeeded` because the
   proxy accepts the connection, though nothing of yours is behind it. Ask `epmd`
   a question instead:

   ```sh
   printf '\x00\x01n' | nc -w 3 <host> 4369
   ```

   The reply must contain the line `name <node> at port <n>`, after a few binary
   bytes. Silence, or no matching line, means the request did not reach an
   `epmd` that has your node registered. In the first cross-host attempt, `nc -vz`
   succeeded on both ports while this request returned nothing.
3. The distribution port answers as the node, not as a proxy:

   ```sh
   openssl s_client -connect <host>:<port> </dev/null
   ```

   The certificate shown must be the node's own (its subject alternative name is
   the node name, and it chains to your authority). In the first attempt this
   returned a certificate with subject `CN=exe.xyz`, which belonged to the
   provider's proxy. If the executor demands a client certificate, offer the
   orchestrator's with `-cert` and `-key`, as in section 4.
4. The clocks on both machines are within a few minutes of each other, because
   certificates have validity dates.

If the reason is a pin mismatch, see the next entry. After fixing the cause, retry
the create under its original request key (section 7).

**Pin mismatch** (**Pending**). The orchestrator cannot connect and reports the
executor as unavailable. Either the pin in `[[distribution.peers]]` is not the
hash of that peer's current certificate, or the peer presents a certificate for a
different node name. Recompute the pin and compare:

```sh
openssl x509 -in cert.pem -outform DER | openssl dgst -sha256
```

Reissuing a certificate changes its pin, and both sides must be updated. A
mismatch is reported as a plain failure, not a detailed one, on purpose.

**The nodes share no cookie.** Every node must hold the same cookie. A bundle set
from one `provision` run does. If you hand-edited one `.erlang.cookie`, copy the
same file everywhere.

**Two daemons on one machine fight over a cookie.** The cookie is per `HOME`. Give
each daemon its own `HOME`, as in section 4.

**The executor on macOS enforces less.** On Linux the executor jails commands with
bubblewrap, Landlock, seccomp and cgroup limits, and the daemon requires all of
them. On macOS the jail is a Seatbelt profile, and the daemon accepts three
reported gaps that Linux does not have (see "The sandbox" in
[running Loom](running.md)). `--full-enforcement` demands the full cross-platform
contract and refuses to start on a Mac; `--best-effort` accepts broader gaps. A
Linux Docker container on a Mac is still a Linux VM with Linux enforcement, but it
needs the full-isolation posture (section 6). Choose the Linux executor for
untrusted work.

## 10. Limits of this phase

This phase moves a whole tool call to the machine that holds the checkout. It does
not yet do the following.

- **One executor per session, chosen at its first open.** A pool picks the
  executor in the order you list, but there is no failover to a second executor
  and no moving a session from one executor to another. If the executor is down,
  the session shows it as unavailable and waits. A session can move between
  orchestrators (section 7), but it keeps its executor.
- **No extension tools on remote sessions.** Extensions are installed under the
  orchestrator's home and would have to run beside the checkout. A remote session
  refuses them.
- **No operator-added directories on remote sessions.** They are validated against
  the orchestrator's disk.
- **Background code mode waits on the connection.** The model's `check`,
  `send` and `cancel` for a background program go through the executor, so they
  wait for a dropped connection like any other tool call. A program still
  running when the orchestrator restarts is reported lost.
- **MCP servers are not restarted or jailed** on either machine, as on a local
  session, and an orchestrator starts its servers for a remote session even when
  the executor offers no `code_mode`.
- **No automatic connection.** Nodes connect only to the peers you list, only when
  asked. Members of a session directory are the exception: each keeps a
  connection to every other member, and those connections are visible.
- **Membership changes are eventual.** By default `provision` signs a membership
  ledger and keeps the authority's key, so `enroll`, `renew` and `revoke` change a
  running deployment without reprovisioning (section 3a). A member that is off
  learns an entry when it next connects to a node that has it; a node isolated
  from every peer that has the latest entries trusts an older membership until it
  syncs, and `import` carries a ledger to it. `revoke` asks the orchestrators what
  they hold, and refuses while the node owns sessions or has sessions placed on
  it. A deployment that must change its authority or its
  cookie is provisioned again, and `provision --static` is the older mode in which
  every change is a new provisioning.

The orchestrator and executor trust each other completely. Do not put an executor
on a machine you would not trust with the orchestrator's provider keys.
