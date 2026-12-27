//// `loomd pair hands` and `loomd pair join`: let one machine's sessions run
//// their tools on another.
////
//// The machine that keeps the model loop is the one that dials, over the
//// untrusted executor link (protocol-change/109), so the other machine never
//// joins Erlang distribution. `hands` runs on the dialling machine. It mints an
//// authority and both leaves, writes its own `[executor_link]` and the new
//// `[executors.<name>]` row, and prints one line. `join` runs on the machine
//// that will run the tools, and writes its `[executor_listener]` and the
//// workspaces the owner names on its own command line. Nothing the dialling
//// machine sends chooses a folder.
////
//// The line carries the listening machine's private key, so it is as secret as
//// a password. Both commands only append to a configuration file that exists,
//// and refuse one that already holds a table they would add.
////
//// ## Flow
////
//// `main` routes to `hands` or `join`. `hands_config` and `join_config` decide
//// the text each file gains, and `encode` and `decode` are the line between
//// them.

import client/distribution_bundle
import client/distribution_install
import client/internal/ffi_os
import client/internal/ffi_pki
import client/vm_link
import client/vm_link_pki
import client/vm_spec
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import simplifile

/// The usage for both commands.
pub const usage =
  "usage: loomd pair hands NAME HOST[:PORT] [--state-dir PATH] [--config FILE]
       loomd pair join LINE --workspace NAME=PATH... [--listen IP] [--state-dir PATH] [--config FILE]

`hands` runs on the machine that keeps the model loop, and prints a line.
`join` runs on the machine whose files and commands it should use, with that
line and the folders it may work in. Restart both daemons afterwards. The line
holds a private key."

const line_prefix = "loom-hands:"

/// A folder the listening machine offers, under a name.
pub type Workspace {
  /// The name sessions ask for, and the folder it stands for.
  Workspace(name: String, root: String)
}

/// The flags both commands take.
pub type Flags {
  /// The state directory, the file when not its own, the address to listen on,
  /// and the folders offered.
  Flags(
    state_dir: String,
    config: Option(String),
    listen: Option(String),
    workspaces: List(Workspace),
  )
}

/// What the line carries to the listening machine.
pub type Invitation {
  /// The executor's name on the dialling machine, the authority, the leaf this
  /// machine presents with its key, and the pin of the one caller to admit.
  Invitation(
    name: String,
    ca: String,
    certificate: String,
    key: String,
    orchestrator: String,
  )
}

/// Runs `hands` or `join` and exits with its status.
///
/// ## Examples
///
/// ```gleam
/// // loomd pair hands mac mac.tail0.ts.net
/// ```
pub fn main(arguments: List(String)) -> Nil {
  // Each command answers the text for standard output.
  let outcome = case arguments {
    ["hands", name, address, ..rest] -> hands(name, address, rest)
    ["join", line, ..rest] -> join(line, rest)
    _ -> Error(usage)
  }

  // A failure says what to do and exits nonzero.
  case outcome {
    Ok(text) -> {
      io.println(text)
      ffi_os.halt(0)
    }
    Error(reason) -> {
      io.println_error("loomd pair: " <> reason)
      ffi_os.halt(1)
    }
  }
}

/// Reads the flags that follow the positional arguments.
///
/// ## Examples
///
/// ```gleam
/// // pair_hands.parse(["--workspace", "app=/Users/me/app"])
/// ```
@internal
pub fn parse(arguments: List(String)) -> Result(Flags, String) {
  parse_from(
    arguments,
    Flags(state_dir: "", config: None, listen: None, workspaces: []),
  )
}

/// The dialling machine's file with the link and the new executor added.
///
/// ## Examples
///
/// ```gleam
/// // pair_hands.hands_config(text, files, "mac", "mac.ts.net:4370", pin)
/// ```
@internal
pub fn hands_config(
  text: String,
  files: vm_link.LinkFiles,
  name: String,
  address: String,
  pin: String,
) -> Result(String, String) {
  use Nil <- result.try(plain_name(name))
  use document <- result.try(distribution_install.parse_document(
    text,
    "the configuration file",
  ))
  use Nil <- result.try(absent(document, ["executors", name]))
  let row =
    "[executors."
    <> distribution_bundle.toml_key(name)
    <> "]\ntrust = \"untrusted\"\naddress = "
    <> distribution_bundle.toml_string(address)
    <> "\npin = "
    <> distribution_bundle.toml_string(pin)
    <> "\n"

  use link <- result.try(link_tables(text, document, files))

  appended(text, list.append(link, [row]))
}

/// The `[executor_link]` this file still needs. A daemon has one, so one that
/// names these same files is left as it is, which lets a second machine be
/// added, and any other is refused.
fn link_tables(
  text: String,
  document,
  files: vm_link.LinkFiles,
) -> Result(List(String), String) {
  let ours = string.contains(text, distribution_bundle.toml_string(files.ca))

  // Absent, ours, or somebody else's.
  case distribution_install.lookup(document, ["executor_link"]), ours {
    Error(Nil), _ -> Ok([vm_link.link_table(files)])
    Ok(_), True -> Ok([])
    Ok(_), False ->
      Error(
        "the file already has an [executor_link] from something else, such as `loom vm`, and a daemon takes only one",
      )
  }
}

/// The listening machine's file with the listener and its workspaces added.
///
/// ## Examples
///
/// ```gleam
/// // pair_hands.join_config(text, files, pin, "100.64.0.2", workspaces)
/// ```
@internal
pub fn join_config(
  text: String,
  files: vm_link.LinkFiles,
  orchestrator: String,
  listen: String,
  workspaces: List(Workspace),
) -> Result(String, String) {
  use document <- result.try(distribution_install.parse_document(
    text,
    "the configuration file",
  ))
  use Nil <- result.try(absent(document, ["executor_listener"]))
  use Nil <- result.try(
    absent(document, ["distribution"])
    |> result.replace_error(
      "the file has a [distribution] table, which a daemon refuses beside the listener",
    ),
  )
  use rows <- result.try(
    list.try_map(workspaces, fn(workspace) {
      use Nil <- result.try(plain_name(workspace.name))
      use Nil <- result.try(absent(document, ["workspaces", workspace.name]))

      Ok(
        "[workspaces."
        <> distribution_bundle.toml_key(workspace.name)
        <> "]\nroot = "
        <> distribution_bundle.toml_string(workspace.root)
        <> "\n",
      )
    }),
  )

  let listener =
    "[executor_listener]\nlisten = "
    <> distribution_bundle.toml_string(
      listen <> ":" <> int.to_string(vm_spec.guest_port),
    )
    <> "\nca = "
    <> distribution_bundle.toml_string(files.ca)
    <> "\ncertificate = "
    <> distribution_bundle.toml_string(files.certificate)
    <> "\nkey = "
    <> distribution_bundle.toml_string(files.key)
    <> "\norchestrators = ["
    <> distribution_bundle.toml_string(orchestrator)
    <> "]\n"

  appended(text, [listener, ..rows])
}

/// The line that carries an invitation.
///
/// ## Examples
///
/// ```gleam
/// // pair_hands.decode(pair_hands.encode(invitation)) == Ok(invitation)
/// ```
@internal
pub fn encode(invitation: Invitation) -> String {
  let value =
    json.Object([
      #("name", json.String(invitation.name)),
      #("ca", json.String(invitation.ca)),
      #("certificate", json.String(invitation.certificate)),
      #("key", json.String(invitation.key)),
      #("orchestrator", json.String(invitation.orchestrator)),
    ])

  line_prefix
  <> bit_array.base64_encode(
    bit_array.from_string(json.to_string(value)),
    False,
  )
}

/// Reads a line, refusing anything that is not one.
///
/// ## Examples
///
/// ```gleam
/// // pair_hands.decode("loom-hands:...")
/// ```
@internal
pub fn decode(line: String) -> Result(Invitation, String) {
  let refused = "that is not a line from `loomd pair hands`"
  let decoded = {
    // The prefix tells this line from a pairing line or anything else.
    use #(before, body) <- result.try(string.split_once(line, line_prefix))
    use Nil <- result.try(nothing(before))
    use bytes <- result.try(bit_array.base64_decode(body))
    use text <- result.try(bit_array.to_string(bytes))
    use value <- result.try(json.parse(text) |> result.replace_error(Nil))

    use name <- result.try(string_field(value, "name"))
    use ca <- result.try(string_field(value, "ca"))
    use certificate <- result.try(string_field(value, "certificate"))
    use key <- result.try(string_field(value, "key"))
    use orchestrator <- result.try(string_field(value, "orchestrator"))

    Ok(Invitation(name:, ca:, certificate:, key:, orchestrator:))
  }

  result.replace_error(decoded, refused)
}

/// Refuses text before the prefix.
fn nothing(text: String) -> Result(Nil, Nil) {
  // Only the empty string passes.
  case text {
    "" -> Ok(Nil)
    _ -> Error(Nil)
  }
}

/// A string member of a JSON object, or nothing.
fn string_field(value: JsonValue, name: String) -> Result(String, Nil) {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, name) {
        Ok(json.String(text)) -> Ok(text)
        Ok(_) | Error(Nil) -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Folds the flags into `flags`, keeping workspaces in the order given.
fn parse_from(arguments: List(String), flags: Flags) -> Result(Flags, String) {
  case arguments {
    [] -> Ok(flags)
    ["--state-dir", path, ..rest] ->
      parse_from(rest, Flags(..flags, state_dir: path))
    ["--config", path, ..rest] ->
      parse_from(rest, Flags(..flags, config: Some(path)))
    ["--listen", ip, ..rest] ->
      parse_from(rest, Flags(..flags, listen: Some(ip)))
    ["--workspace", pair, ..rest] ->
      case string.split_once(pair, "=") {
        Ok(#(name, "/" <> _ as root)) ->
          parse_from(
            rest,
            Flags(
              ..flags,
              workspaces: list.append(flags.workspaces, [
                Workspace(name:, root:),
              ]),
            ),
          )
        Ok(_) | Error(Nil) -> Error("--workspace takes NAME=/an/absolute/path")
      }
    _ -> Error(usage)
  }
}

/// The names both daemons' tables accept: a lowercase letter, then lowercase
/// letters, digits, `_` or `-`, at most 32 characters.
fn plain_name(name: String) -> Result(Nil, String) {
  let letters = "abcdefghijklmnopqrstuvwxyz"
  let rest = letters <> "0123456789_-"

  // The first letter is stricter than the rest.
  let fits = case string.to_graphemes(name) {
    [first, ..others] ->
      string.contains(letters, first)
      && list.all(others, string.contains(rest, _))
      && list.length(others) < 32
    [] -> False
  }

  // The refusal states the grammar.
  case fits {
    True -> Ok(Nil)
    False ->
      Error(
        "`"
        <> name
        <> "` is not a name: use a lowercase letter, then lowercase letters, digits, `_` or `-`",
      )
  }
}

fn absent(document, path: List(String)) -> Result(Nil, String) {
  case distribution_install.lookup(document, path) {
    Error(Nil) -> Ok(Nil)
    Ok(_) -> Error("the file already has [" <> string.join(path, ".") <> "]")
  }
}

/// The text with the tables after it, refused if the whole no longer parses.
fn appended(text: String, tables: List(String)) -> Result(String, String) {
  let merged = text <> "\n" <> string.join(tables, "\n")
  use _ <- result.try(distribution_install.parse_document(
    merged,
    "the configuration file with the new tables",
  ))

  Ok(merged)
}

/// The state directory the flags name, or `~/.loom`.
fn state_of(flags: Flags) -> Result(String, String) {
  case flags.state_dir {
    "" ->
      bootstrap.getenv("HOME")
      |> result.map(fn(home) { home <> "/.loom" })
      |> result.replace_error("HOME is unset; pass --state-dir")
    path -> bootstrap.absolute_path(path)
  }
}

/// The configuration file and its text. A missing file is refused, since a
/// daemon given a new one would stop reading its models from the environment.
fn read_config(
  flags: Flags,
  state: String,
) -> Result(#(String, String), String) {
  let path = option.lazy_unwrap(flags.config, fn() { state <> "/loom.toml" })

  simplifile.read(path)
  |> result.map(fn(text) { #(path, text) })
  |> result.map_error(fn(_) {
    "there is no configuration file at "
    <> path
    <> "; pass the daemon's with --config"
  })
}

fn write_config(path: String, text: String) -> Result(Nil, String) {
  bootstrap.atomic_write_private(path, text)
}

/// A bare host takes the port `join` listens on.
fn with_port(address: String) -> String {
  // One with a port is taken as written.
  case string.contains(address, ":") {
    True -> address
    False -> address <> ":" <> int.to_string(vm_spec.guest_port)
  }
}

/// Mints both ends' credentials, adds the tables here and answers the line for
/// the other machine.
fn hands(
  name: String,
  address: String,
  arguments: List(String),
) -> Result(String, String) {
  use flags <- result.try(parse(arguments))
  use state <- result.try(state_of(flags))
  use #(path, text) <- result.try(read_config(flags, state))
  let address = with_port(address)

  // One authority and dialling leaf for this machine, and a leaf for each
  // machine paired with it.
  let home_directory = state <> "/pair"
  use Nil <- result.try(plain_name(name))
  use Nil <- result.try(bootstrap.ensure_private_directory(
    home_directory <> "/" <> name,
  ))
  use home <- result.try(vm_link_pki.ensure_home(home_directory))
  use leaf <- result.try(vm_link_pki.ensure_leaf(
    home,
    home_directory <> "/" <> name,
  ))

  use merged <- result.try(hands_config(
    text,
    home.files,
    name,
    address,
    leaf.pin,
  ))
  use ca <- result.try(
    simplifile.read(home.files.ca)
    |> result.map_error(simplifile.describe_error),
  )
  use Nil <- result.try(write_config(path, merged))

  io.println_error(
    "Added `"
    <> name
    <> "` to "
    <> path
    <> ". Restart this daemon, then run this on the other machine. The line holds a private key.\n\n  loomd pair join LINE --workspace NAME=/path\n",
  )
  Ok(
    encode(Invitation(
      name:,
      ca:,
      certificate: leaf.certificate,
      key: leaf.key,
      orchestrator: home.pin,
    )),
  )
}

/// Pairing a machine that offers nothing would leave nothing to run there.
fn offers_a_folder(flags: Flags) -> Result(Nil, String) {
  // At least one folder.
  case flags.workspaces {
    [] -> Error("name at least one folder with --workspace NAME=/path")
    [_, ..] -> Ok(Nil)
  }
}

/// The owner's choice of address, else the tailnet's.
fn listen_on(flags: Flags) -> Result(String, String) {
  // `--listen` wins.
  case flags.listen {
    Some(ip) -> Ok(ip)
    None -> tailnet_address()
  }
}

/// Stores the credentials the line carries and adds the listener here.
fn join(line: String, arguments: List(String)) -> Result(String, String) {
  use flags <- result.try(parse(arguments))
  use invitation <- result.try(decode(line))
  use Nil <- result.try(plain_name(invitation.name))
  use Nil <- result.try(offers_a_folder(flags))

  use state <- result.try(state_of(flags))
  use #(path, text) <- result.try(read_config(flags, state))
  use listen <- result.try(listen_on(flags))

  // A line that does not hold matching credentials is refused before anything
  // is written for the daemon to read.
  use _ <- result.try(
    ffi_pki.pin(invitation.certificate)
    |> result.replace_error("the line's certificate cannot be read"),
  )
  let directory = state <> "/pair/from-" <> invitation.name
  let files =
    vm_link.LinkFiles(
      ca: directory <> "/ca.pem",
      certificate: directory <> "/executor.pem",
      key: directory <> "/executor.key",
    )
  use merged <- result.try(join_config(
    text,
    files,
    invitation.orchestrator,
    listen,
    flags.workspaces,
  ))

  use Nil <- result.try(bootstrap.ensure_private_directory(directory))
  use Nil <- result.try(bootstrap.atomic_write_private(files.ca, invitation.ca))
  use Nil <- result.try(bootstrap.atomic_write_private(
    files.certificate,
    invitation.certificate,
  ))
  use Nil <- result.try(bootstrap.atomic_write_private(
    files.key,
    invitation.key,
  ))
  use Nil <- result.try(write_config(path, merged))

  Ok(
    "Added the listener to "
    <> path
    <> ", on "
    <> listen
    <> ". Restart this daemon.",
  )
}

/// This machine's Tailscale address, which keeps the listener off other
/// networks.
fn tailnet_address() -> Result(String, String) {
  let refused =
    "could not ask Tailscale for this machine's address; pass --listen IP"
  use tailscale <- result.try(
    ffi_os.find_executable("tailscale") |> result.replace_error(refused),
  )
  use #(status, output) <- result.try(
    ffi_os.run_capture(tailscale, ["ip", "-4"], 30_000)
    |> result.replace_error(refused),
  )

  // Anything but an address on the first line is a refusal.
  case status, string.split(string.trim(output), "\n") {
    0, [address, ..] if address != "" -> Ok(string.trim(address))
    _, _ -> Error(refused)
  }
}
