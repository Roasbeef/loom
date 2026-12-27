//// The package entry point. `gleam run` on this package — and the
//// erlang shipment's `entrypoint.sh run`, which is what `bin/loomd`
//// execs, starts one daemon. Assembly lives in
//// `client/daemon/main`, while operator commands live in their own modules;
//// this module exists because
//// both runners call the module named after the package.
////
//// ## Why the verb split is here and not in `client/serve`
////
//// `loomd` grew its first subcommand with `loom ext`, and the natural
//// place for the split reads like `serve.main`. It cannot be: the
//// extension CLI needs the boot's own effect plane
//// (`serve.start_build_plane`), so `client/extension/cli` imports
//// `client/serve`, and Gleam has no cyclic imports. The two-line
//// dispatch therefore lives one module out, where both are importable.
//// `loomd ext install …` reaches the installer, `loomd vm up …` boots the
//// standing microVM executor, `loomd access …` reaches
//// the one-shot owner control client, `loomd pair` publishes the daemon on the
//// tailnet, `loomd codex …` reaches the
//// subscription helper, `loomd seat-usage` reads seat allowance from standard
//// input, and other arguments reach the daemon.
//// This note
//// is here so the next reader does not "fix" it back into a cycle.

import argv
import client/codex/cli as codex_cli
import client/daemon/admin
import client/daemon/directory_cli
import client/daemon/distribution_cli
import client/daemon/executor_cli
import client/daemon/launch_preflight
import client/daemon/main as daemon
import client/daemon/peer_cli
import client/evolution/cli as evolution_cli
import client/extension/cli
import client/mcp/cli as mcp_cli
import client/pair_cli
import client/pair_hands
import client/seat_usage_cli
import client/vm_cli
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}

/// Starts the single daemon or an operator command. See
/// `client/daemon/main` for the daemon flags and the command modules for
/// their verbs.
///
/// ## Examples
///
/// ```gleam
/// // bin/loomd --state-dir /private/loom
/// // bin/loomd ext install ./my-extension
/// // bin/loomd codex login --profile default
/// ```
///
pub fn main() -> Nil {
  let arguments = argv.load().arguments

  // Intercept explicit help requests before starting the daemon or routing
  // to subcommands.
  case help_for(arguments) {
    // Help never starts the daemon: a flag before the token (`loomd
    // --state-dir X --help`) still answers usage rather than being
    // reported as an unknown daemon argument, and nothing is bound or
    // created on the way out.
    Some(text) -> io.println(text)
    None ->
      case arguments {
        ["__launch_preflight", ..rest] -> launch_preflight.main(rest)
        ["access", ..rest] -> admin.main(rest)
        ["pair", "hands", ..] | ["pair", "join", ..] ->
          pair_hands.main(list.drop(arguments, 1))
        ["pair", ..rest] -> pair_cli.main(rest)
        ["peer", ..rest] -> peer_cli.main(rest)
        ["codex", ..rest] -> codex_cli.main(rest)
        ["mcp", ..rest] -> mcp_cli.main(rest)
        ["seat-usage", ..rest] -> seat_usage_cli.main(rest)
        ["ext", ..rest] -> cli.main(rest)
        ["distribution", ..rest] | ["dist", ..rest] ->
          distribution_cli.main(rest)
        ["executor", ..rest] -> executor_cli.main(rest)
        ["vm", ..rest] -> vm_cli.main(rest)
        ["directory", ..rest] -> directory_cli.main(rest)
        ["evolution", ..rest] -> evolution_cli.main(rest)
        _other -> daemon.main()
      }
  }
}

// The `--help` and `-h` flags win wherever they appear in argv, matching
// the `loom` launcher's rule; the topic is the first recognised
// subcommand word, so `loomd access --help` and `loomd help access`
// describe the same command. The bare word `help` is recognised in first
// position only: anywhere else it is a plausible value — a principal or
// display name in an `access` command — and intercepting it would reach
// into arguments that belong to the subcommand.
/// The help text an argument list asks for, or `None` when it asks for none.
/// `dist` and `distribution` name the same topic, so the shorthand shows the
/// same text as the full word.
///
/// ## Examples
///
/// ```gleam
/// assert client.help_for(["dist", "--help"])
///   == client.help_for(["distribution", "--help"])
/// ```
@internal
pub fn help_for(arguments: List(String)) -> Option(String) {
  // Check for the leading `help` subcommand or help flags in any position.
  let asks = case arguments {
    ["help", ..] -> True
    _ -> list.contains(arguments, "--help") || list.contains(arguments, "-h")
  }

  // Print topic usage if requested, or none when ordinary execution proceeds.
  case asks {
    False -> None
    True ->
      case list.find(arguments, is_topic) {
        Ok("access") -> Some(admin.usage)
        Ok("pair") -> Some(pair_cli.usage)
        Ok("peer") -> Some(peer_cli.usage)
        Ok("codex") -> Some(codex_cli.usage)
        Ok("mcp") -> Some(mcp_cli.usage)
        Ok("seat-usage") -> Some(seat_usage_cli.usage)
        Ok("ext") -> Some(cli.usage)
        Ok("distribution") | Ok("dist") -> Some(distribution_cli.usage)
        Ok("executor") -> Some(executor_cli.usage)
        Ok("vm") -> Some(vm_cli.usage)
        Ok("directory") -> Some(directory_cli.usage)
        Ok("evolution") -> Some(evolution_cli.usage)
        Ok(_other) | Error(Nil) -> Some(usage)
      }
  }
}

/// Checks whether a CLI token matches a known top-level subcommand topic.
fn is_topic(word: String) -> Bool {
  case word {
    "access"
    | "pair"
    | "peer"
    | "codex"
    | "mcp"
    | "seat-usage"
    | "ext"
    | "evolution"
    | "distribution"
    | "dist"
    | "executor"
    | "vm"
    | "directory" -> True
    _ -> False
  }
}

const usage =
  "usage: loomd [--state-dir PATH] [--bind ADDRESS] [--capacity N]\n       [--owner-name NAME] [--read-scope SCOPE] [--network NETWORK]\n       [--helper PATH] [--config PATH] [--codemode-seed PATH]\n       [--codemode-seams PATH] [--best-effort | --full-enforcement]\n       loomd <command> [options]\n\ncommands:\n  access <command>    Manage session access.\n  peer <command>      Inspect links, grant, revoke, or send.\n  codex <command>     Manage Codex subscription profiles.\n  mcp <command>       Manage remote MCP server OAuth credentials.\n  seat-usage          Read each subscription seat's remaining allowance.\n  ext <command>       Manage extensions.\n  evolution <action>  Govern resident-session candidates.\n  distribution <command>\n                      Provision trusted distribution: init, provision,\n                      install, show, options. `dist` is short for it.\n  executor <command>  Release a scope an executor will not reopen itself.\n  vm <command>        Run a standing microVM executor: setup, up, down, status.\n  directory bootstrap\n                      Create the session directory's cluster, once.\n\nRun `loomd help <command>` for command usage."
