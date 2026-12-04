//// Made-up catalogues and host calls for the insight tests. No name, host,
//// key or model here is real, and nothing reads the environment.

import client/catalog.{type Catalog}
import client/insight_route
import client/session_insight/host.{type Host}
import gleam/erlang/process.{type Subject}
import gleam/option.{None}
import gleam/set
import session_view/insight/record
import storage/insights

/// A catalogue whose `summarize` role is one OpenAI-compatible entry on a
/// made-up host.
pub fn catalogue() -> Catalog {
  parsed(
    "[roles]\nmain = [\"cheap\"]\nsummarize = [\"cheap\"]\n"
    <> model("cheap", "https://fixture.invalid/v1", "FIXTURE_KEY"),
  )
}

/// The same catalogue with the `summarize` entry on another host.
pub fn moved_catalogue() -> Catalog {
  parsed(
    "[roles]\nmain = [\"cheap\"]\nsummarize = [\"cheap\"]\n"
    <> model("cheap", "https://elsewhere.invalid/v1", "FIXTURE_KEY"),
  )
}

/// A catalogue that routes no `summarize` role.
pub fn unrouted_catalogue() -> Catalog {
  parsed(
    "[roles]\nmain = [\"cheap\"]\n"
    <> model("cheap", "https://fixture.invalid/v1", "FIXTURE_KEY"),
  )
}

/// The route of a catalogue.
pub fn route(of: Catalog) -> insight_route.Route {
  let assert Ok(found) = insight_route.resolve(of, None) as "the route resolves"
  found
}

/// A daemon that knows every principal named, whose session never moved, and
/// that reports each copy it is sent.
pub fn daemon(copies: Subject(insights.Copy)) -> Host {
  host.Host(
    senders: fn(principals) { Ok(record.known(set_of(principals))) },
    custody: fn() { Ok("") },
    write_copy: fn(copy) { process.send(copies, copy) },
    acquire: fn(_) { Ok(fn() { Nil }) },
    secret_names: [],
  )
}

fn set_of(principals: List(String)) {
  principals |> set.from_list
}

fn parsed(text: String) -> Catalog {
  let assert Ok(found) = catalog.parse(text) as "the fixture catalogue parses"
  found
}

fn model(name: String, base: String, key: String) -> String {
  "[models."
  <> name
  <> "]\ndialect = \"openai\"\nbase_url = \""
  <> base
  <> "\"\napi_key_env = \""
  <> key
  <> "\"\nmodel_id = \"fixture-model\"\ncontext_window = 100000\n"
  <> "max_output_tokens = 4096\n"
}
