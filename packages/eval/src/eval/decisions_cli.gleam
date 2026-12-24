//// The comparison of two decision services on the command line:
//// `gleam run -m eval/decisions_cli -- [--config <loom.toml>] [--set <file>]
//// [--plain] [--save <file>] [--ask hosted] [--ask local]`.
////
//// Nothing is sent to a service that no `--ask` names, so a run without one
//// says what a run would send and to where, and sends nothing. The hosted
//// service is another company's machine: `--ask hosted` sends it every message,
//// title and note of the set. `--config` is needed for `[jev]`, and with
//// `--ask hosted` for the `[secrets]` entry of its key. Without `--config` both
//// services have their defaults. `--save` writes every answer's probabilities,
//// tokens and time to a file, so a figure can be worked out again without asking.
////
//// ## Flow
////
//// `main` → `options` → `run`
////
//// 1. `options` reads the flags.
//// 2. `run` reads the settings and the set, builds the requests, makes a client
////    for each service that is asked, and prints the report. A key that is
////    missing ends it before any service is asked.

import argv
import client/internal/ffi_os
import client/jev as transport
import client/jev_boot
import client/jev_settings
import client/secrets
import eval/decisions
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import project/jev
import project/model.{type DecisionService}
import simplifile
import tom

/// What the command line asked for.
pub type Options {
  Options(
    /// The daemon's settings, or nothing for the defaults.
    config: option.Option(String),
    /// The labelled messages.
    set: String,
    /// Whether the note and the opening messages are sent.
    variant: decisions.Variant,
    /// Where every answer is written, if anywhere.
    save: option.Option(String),
    /// The services to ask, in the order they were named.
    ask: List(DecisionService),
  )
}

/// The options of an empty command line: the fixed set, and no service asked.
pub const defaults =
  Options(
    config: None,
    set: "decisions/fixed.json",
    variant: decisions.Told,
    save: None,
    ask: [],
  )

/// Runs the comparison. Usage errors exit 2 and a comparison that could not be
/// made exits 1. What the services got wrong is data and never a failure.
///
/// ## Examples
///
/// ```gleam
/// // gleam run -m eval/decisions_cli -- --ask local
/// ```
pub fn main() -> Nil {
  // A request that does not parse is a usage error, distinct from a run that
  // failed.
  case options(argv.load().arguments, defaults) {
    Error(reason) -> {
      io.println_error("eval/decisions_cli: " <> reason)
      io.println_error(
        "usage: [--config <loom.toml>] [--set <file>] [--plain] [--save <file>] [--ask hosted] [--ask local]",
      )
      ffi_os.halt(2)
    }

    Ok(asked) ->
      case run(asked, jev_boot.production(), ffi_os.system_time_ms) {
        Ok(report) -> io.println(report)
        Error(reason) -> {
          io.println_error("eval/decisions_cli: " <> reason)
          ffi_os.halt(1)
        }
      }
  }
}

/// Reads the flags one at a time. The first unknown flag or missing value is
/// named, so a typo is never taken for a default.
///
/// ## Examples
///
/// ```gleam
/// assert decisions_cli.options([], decisions_cli.defaults)
///   == Ok(decisions_cli.defaults)
/// ```
pub fn options(
  arguments: List(String),
  so_far: Options,
) -> Result(Options, String) {
  case arguments {
    [] -> Ok(Options(..so_far, ask: list.unique(list.reverse(so_far.ask))))
    ["--config", path, ..rest] ->
      options(rest, Options(..so_far, config: Some(path)))
    ["--set", path, ..rest] -> options(rest, Options(..so_far, set: path))
    ["--save", path, ..rest] ->
      options(rest, Options(..so_far, save: Some(path)))
    ["--plain", ..rest] ->
      options(rest, Options(..so_far, variant: decisions.Plain))
    ["--ask", "hosted", ..rest] ->
      options(rest, Options(..so_far, ask: [model.Hosted, ..so_far.ask]))
    ["--ask", "local", ..rest] ->
      options(rest, Options(..so_far, ask: [model.Local, ..so_far.ask]))
    [flag, ..] -> Error("unknown or incomplete argument " <> flag)
  }
}

/// Asks each named service about the set and answers the report, or says what
/// would be sent when no service is named.
///
/// ## Examples
///
/// ```gleam
/// // decisions_cli.run(options, jev_boot.production(), ffi_os.system_time_ms)
/// ```
pub fn run(
  asked: Options,
  seams: jev_boot.Seams,
  now_ms: fn() -> Int,
) -> Result(String, String) {
  use document <- result.try(document(asked.config))
  use services <- result.try(jev_settings.services(document))
  use text <- result.try(
    simplifile.read(asked.set)
    |> result.map_error(fn(error) {
      asked.set <> ": " <> simplifile.describe_error(error)
    }),
  )
  use set <- result.try(decisions.decode(text))
  use prepared <- result.try(decisions.prepare(set, asked.variant))

  // Every client is made first, so a missing key costs no request to the other
  // service.
  use clients <- result.try(
    list.try_map(asked.ask, client_of(_, services, document, seams)),
  )

  // With nobody to ask there is no report, only what one would take.
  case clients {
    [] -> Ok(unsent(list.length(prepared), services))
    _ -> {
      let answers =
        list.map(clients, fn(entry) {
          let #(client, model_name) = entry
          decisions.ask(client, model_name, prepared, now_ms)
        })

      // The report is still printed when the file can't be written, since the
      // answers may have been paid for.
      Ok(decisions.report(answers) <> saved(asked.save, answers))
    }
  }
}

/// Writes the answers where `--save` says, and says so under the report.
fn saved(
  path: option.Option(String),
  answers: List(decisions.Asked),
) -> String {
  case path {
    None -> ""
    Some(path) ->
      case simplifile.write(path, decisions.lines(answers)) {
        Ok(Nil) -> "\n\nEvery answer is in " <> path
        Error(error) ->
          "\n\n" <> path <> ": " <> simplifile.describe_error(error)
      }
  }
}

/// The settings file as a document, and an empty one when none was named.
fn document(
  path: option.Option(String),
) -> Result(dict.Dict(String, tom.Toml), String) {
  // The defaults of both services are what an empty document decodes to.
  case path {
    None -> Ok(dict.new())
    Some(path) -> {
      use text <- result.try(
        simplifile.read(path)
        |> result.map_error(fn(error) {
          path <> ": " <> simplifile.describe_error(error)
        }),
      )
      tom.parse(text) |> result.map_error(fn(_) { path <> " is not TOML" })
    }
  }
}

/// The client of a service and the model its requests name. Only the hosted one
/// has a key looked up, the way the daemon does it.
fn client_of(
  service: DecisionService,
  services: jev_settings.Services,
  document: dict.Dict(String, tom.Toml),
  seams: jev_boot.Seams,
) -> Result(#(transport.Client, String), String) {
  // A service is asked as its own table says, whichever is in force.
  case service, services.local.service {
    model.Local, jev_settings.Local(port:) ->
      Ok(#(
        transport.local_with(port, services.local.timeout_ms, seams.fetch),
        services.local.model,
      ))
    model.Local, jev_settings.Hosted -> Error("[jev.local] names no port")
    model.Hosted, _ -> {
      let settings = services.hosted
      use entries <- result.try(secrets.from_document(document))

      // The reason names the variable and never what it holds.
      case jev_boot.resolve_key(settings, entries, seams).0 {
        Some(#(key, _)) ->
          Ok(#(
            transport.client_with(Some(key), settings.timeout_ms, seams.fetch),
            settings.model,
          ))
        None -> Error("there is no key in " <> settings.api_key_env)
      }
    }
  }
}

/// What a run that names a service would send.
fn unsent(messages: Int, services: jev_settings.Services) -> String {
  // The local table always carries a port.
  let port = case services.local.service {
    jev_settings.Local(port:) -> int.to_string(port)
    jev_settings.Hosted -> "?"
  }

  "Nothing was sent. The set has "
  <> int.to_string(messages)
  <> " messages, one request each (request shape "
  <> int.to_string(jev.request_shape_version)
  <> ").\n  --ask hosted sends them, with the set's titles and note, to "
  <> "Jev's service as "
  <> services.hosted.model
  <> ".\n  --ask local sends them to 127.0.0.1:"
  <> port
  <> " as "
  <> services.local.model
  <> "."
}
