//// `loomd pair`: put this machine's daemon on the tailnet, and print the one
//// line another machine's app needs to reach it.
////
//// The daemon listens on loopback only and terminates no TLS, so a person on
//// another machine reaches it through a proxy on this host. Tailscale Serve is
//// that proxy: it holds a certificate for the machine's tailnet name and
//// forwards to the loopback port. Serve remembers the port it was given, so a
//// daemon on an ephemeral port would be lost at its next restart. The command
//// therefore insists on a fixed `[daemon] bind`, adds one to a configuration
//// file that has no `[daemon]` table, and otherwise says what to write. It
//// never rewrites a line the owner wrote.
////
//// The line it prints carries the owner credential, which grants everything on
//// this daemon. It goes to standard output and nowhere else.
////
//// ## Flow
////
//// `main` parses the flags, `run` finds the daemon and reads the file, `plan`
//// decides what is needed, and `serve` asks Tailscale for the machine's name
//// (`tailnet_name`) and publishes the port.

import client/daemon/listen_address
import client/internal/ffi_os
import core/json.{type JsonValue}
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/access
import host/bootstrap
import simplifile
import tom

/// The complete usage, shared with the top-level dispatcher.
pub const usage =
  "usage: loomd pair [--state-dir PATH] [--config FILE] [--https PORT]

Publishes this machine's running daemon on your tailnet with `tailscale serve`
and prints the line to paste into Loom Desktop's Connect a Daemon. The line
holds the owner credential.

To let this machine's sessions use another machine's files and commands, see
`loomd pair hands` and `loomd pair join`."

// The loopback port a configuration file is given when it names none.
const suggested_port = 4100

// The HTTPS port Serve listens on, chosen to leave 443 to whatever else the
// machine serves.
const default_https = 8443

const tailscale_timeout_ms = 30_000

/// What the flags asked for.
pub type Flags {
  /// The daemon's state directory, the configuration file when not the state
  /// directory's own, and the port Serve listens on.
  Flags(state_dir: String, config: Option(String), https: Int)
}

/// What has to happen before the daemon can be published.
pub type Plan {
  /// The file has no `[daemon]` table: append this text, then restart.
  AddBind(text: String)

  /// The owner has to set a fixed port, for this reason.
  SetBind(reason: String)

  /// The file names a port the running daemon is not on.
  Restart(port: Int)

  /// The daemon is on its fixed port and can be published.
  Publish(port: Int)
}

/// Runs the command and exits with its status.
///
/// ## Examples
///
/// ```gleam
/// // loomd pair --https 8443
/// ```
pub fn main(arguments: List(String)) -> Nil {
  // Only the line to paste goes to standard output.
  case run(arguments) {
    Ok(line) -> {
      io.println(line)
      ffi_os.halt(0)
    }
    Error(reason) -> {
      io.println_error("loomd pair: " <> reason)
      ffi_os.halt(1)
    }
  }
}

/// Reads the flags.
///
/// ## Examples
///
/// ```gleam
/// assert pair_cli.parse(["--https", "443"])
///   == Ok(pair_cli.Flags(state_dir: "", config: None, https: 443))
/// ```
@internal
pub fn parse(arguments: List(String)) -> Result(Flags, String) {
  parse_from(
    arguments,
    Flags(state_dir: "", config: None, https: default_https),
  )
}

/// What the configuration file and the running daemon's port allow. `config`
/// is the file's text, or `None` when there is no file.
///
/// ## Examples
///
/// ```gleam
/// assert pair_cli.plan(Some("[daemon]\nbind = \"127.0.0.1:4100\""), 4100)
///   == Ok(pair_cli.Publish(4100))
/// ```
@internal
pub fn plan(config: Option(String), running: Int) -> Result(Plan, String) {
  // A missing file is not created: a daemon given a file takes its models from
  // it and no longer from the environment.
  use text <- result.try(option.to_result(config, Nil) |> or_no_file)
  use document <- result.try(
    tom.parse(text)
    |> result.replace_error("the configuration file is not valid TOML"),
  )
  use bind <- result.try(listen_address.from_document(document))

  // A fixed port is publishable once the daemon is on it.
  case bind {
    Some(address) ->
      case address.port {
        0 -> Ok(SetBind("`bind` asks for an ephemeral port"))
        port if port == running -> Ok(Publish(port))
        port -> Ok(Restart(port))
      }

    // A second `[daemon]` table would not parse, so one is only appended where
    // there is none.
    None ->
      case dict.has_key(document, "daemon") {
        True -> Ok(SetBind("`[daemon]` has no `bind`"))
        False ->
          Ok(AddBind(
            "\n[daemon]\nbind = \"127.0.0.1:"
            <> int.to_string(suggested_port)
            <> "\"\n",
          ))
      }
  }
}

/// The machine's tailnet name in `tailscale status --json`'s output, without
/// the trailing dot it is written with.
///
/// ## Examples
///
/// ```gleam
/// assert pair_cli.tailnet_name("{\"Self\":{\"DNSName\":\"box.ts.net.\"}}")
///   == Ok("box.ts.net")
/// ```
@internal
pub fn tailnet_name(status: String) -> Result(String, String) {
  let refused = "this machine has no tailnet name; is Tailscale signed in?"
  use value <- result.try(json.parse(status) |> result.replace_error(refused))
  use self <- result.try(field(value, "Self") |> result.replace_error(refused))

  // MagicDNS writes the name fully qualified, with a trailing dot.
  case field(self, "DNSName") {
    Ok(json.String(name)) ->
      case string.ends_with(name, "."), string.drop_end(name, 1) {
        True, "" -> Error(refused)
        True, bare -> Ok(bare)
        False, _ if name != "" -> Ok(name)
        False, _ -> Error(refused)
      }
    Ok(_) | Error(Nil) -> Error(refused)
  }
}

fn field(value: JsonValue, name: String) -> Result(JsonValue, Nil) {
  case value {
    json.Object(fields) -> list.key_find(fields, name)
    _ -> Error(Nil)
  }
}

/// Folds the remaining flags into `flags`, so a repeated flag takes its last
/// value, as `loomd`'s own flags do.
fn parse_from(arguments: List(String), flags: Flags) -> Result(Flags, String) {
  case arguments {
    [] -> Ok(flags)
    ["--state-dir", path, ..rest] ->
      parse_from(rest, Flags(..flags, state_dir: path))
    ["--config", path, ..rest] ->
      parse_from(rest, Flags(..flags, config: Some(path)))
    ["--https", port, ..rest] ->
      case int.parse(port) {
        Ok(port) if port > 0 && port < 65_536 ->
          parse_from(rest, Flags(..flags, https: port))
        Ok(_) | Error(Nil) -> Error("--https takes a port from 1 to 65535")
      }
    _ -> Error(usage)
  }
}

fn or_no_file(text: Result(String, Nil)) -> Result(String, String) {
  result.replace_error(
    text,
    "there is no configuration file. Put `[daemon]` with `bind = \"127.0.0.1:4100\"` in one, start the daemon with it and pass it here with --config",
  )
}

/// Finds the daemon, decides what is needed and either publishes it or says
/// what the owner has to do first. The answer is the line to paste.
fn run(arguments: List(String)) -> Result(String, String) {
  use flags <- result.try(parse(arguments))

  // The same private files the other operator commands read: where the running
  // daemon listens and the owner's credential.
  use #(address, token, _epoch) <- result.try(access.discover(flags.state_dir))
  use running <- result.try(port_of(address))
  use path <- result.try(config_path(flags))
  let text = simplifile.read(path) |> option.from_result

  use next <- result.try(plan(text, running))

  // Everything but `Publish` ends in words the owner acts on.
  case next {
    Publish(port) -> serve(port, flags.https, token)

    AddBind(addition) -> {
      use Nil <- result.try(
        simplifile.append(path, addition)
        |> result.map_error(fn(_) { "could not write " <> path }),
      )
      Error(
        "added a fixed port to "
        <> path
        <> ". Restart the daemon, then run `loomd pair` again",
      )
    }

    SetBind(reason) ->
      Error(
        reason
        <> " in "
        <> path
        <> ". Set `bind = \"127.0.0.1:4100\"` under `[daemon]`, restart the daemon and run this again",
      )

    Restart(port) ->
      Error(
        "the daemon is not on port "
        <> int.to_string(port)
        <> " yet. Restart it, then run `loomd pair` again",
      )
  }
}

/// The port in the daemon's own loopback address, such as
/// `ws://127.0.0.1:4100/v2/control`.
fn port_of(address: String) -> Result(Int, String) {
  case string.split(address, ":") {
    [_, _, rest] ->
      case string.split_once(rest, "/") {
        Ok(#(port, _)) -> int.parse(port)
        Error(Nil) -> int.parse(rest)
      }
    _ -> Error(Nil)
  }
  |> result.map_error(fn(_) { "the daemon's address has no port: " <> address })
}

/// The file `loom` itself would read: the one named, else the state
/// directory's own.
fn config_path(flags: Flags) -> Result(String, String) {
  case flags.config, flags.state_dir {
    Some(path), _ -> Ok(path)
    None, "" ->
      bootstrap.getenv("HOME")
      |> result.map(fn(home) { home <> "/.loom/loom.toml" })
      |> result.replace_error("HOME is unset; pass --config")
    None, directory -> Ok(directory <> "/loom.toml")
  }
}

/// Publishes `port` with Tailscale Serve and composes the line another
/// machine pastes: the address Serve answers on, then the owner credential.
fn serve(port: Int, https: Int, token: String) -> Result(String, String) {
  use tailscale <- result.try(
    ffi_os.find_executable("tailscale")
    |> result.replace_error("`tailscale` is not on PATH"),
  )
  use status <- result.try(ran(tailscale, ["status", "--json"]))
  use name <- result.try(tailnet_name(status))
  use _ <- result.try(
    ran(tailscale, [
      "serve",
      "--bg",
      "--https=" <> int.to_string(https),
      "http://127.0.0.1:" <> int.to_string(port),
    ]),
  )

  // Port 443 is written without a port, as `tailscale serve status` prints it.
  let suffix = case https {
    443 -> ""
    other -> ":" <> int.to_string(other)
  }

  io.println_error(
    "Paste this line into Connect a Daemon. It holds the owner credential, so treat it as a password.",
  )
  Ok("wss://" <> name <> suffix <> "#" <> token)
}

/// Runs Tailscale to completion, answering what it printed only when it
/// succeeded.
fn ran(executable: String, arguments: List(String)) -> Result(String, String) {
  use #(status, output) <- result.try(ffi_os.run_capture(
    executable,
    arguments,
    tailscale_timeout_ms,
  ))

  // A non-zero exit carries Tailscale's own words for what was wrong.
  case status {
    0 -> Ok(output)
    _ -> Error("tailscale failed: " <> string.slice(output, 0, 400))
  }
}
