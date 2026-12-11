//// The exact values of the secrets a session's daemon holds, which the
//// insights mask removes from a session's text before any of it leaves the
//// machine (protocol-change/135, section 10c).
////
//// ## Flow
////
//// `names` → `server_name` → `auth_name`, then `values`
////
//// 1. `names` collects, once at session assembly, every variable name this
////    session's configuration looks a secret up by: the `[secrets]` entries,
////    each model entry's key variable, each MCP server's key variable
////    (stdio, bearer and macaroon), the `[tools] env` names and the names the
////    daemon adds (the `[jev]` key).
//// 2. `values` closes over the session's secret store and those names, and
////    answers the values held for them each time a request is built.
////
//// # What the closure does and does not do
////
//// It asks `provider/secret.lookup` once for each name. The store of a
//// session was built at its open from the resolved `[secrets]` table over the
//// process environment, so a lookup runs no command, reads no file and takes
//// no lock: a `[secrets]` command ran at the open and is never run again only
//// for masking. A rotated value is masked from the next open on, which is
//// also when the session's own requests start to use it.
////
//// Its result is a list of secrets. A caller keeps it in a local variable
//// until the mask is built, and never stores it, logs it, writes it to a cell
//// or a row, puts it in an error, or passes it to `string.inspect`.
////
//// Not covered, as section 10c states: the Codex grant, MCP OAuth tokens, the
//// daemon's own owner token and browser key, websocket and capability tokens,
//// and the distribution cookie and key. None of them has a variable name that
//// this closure looks up.

import client/catalog.{type Catalog}
import client/secrets.{type Entry}
import gleam/list
import gleam/option.{None, Some}
import provider/secret.{type SecretStore}

/// Every name this configuration looks a secret up by, once each, without the
/// empty ones.
///
/// ## Examples
///
/// ```gleam
/// // secrets.names(entries, catalogue, tools_env: ["GH_TOKEN"], also: [])
/// ```
pub fn names(
  entries: List(Entry),
  catalogue: Catalog,
  tools_env tools_env: List(String),
  also also: List(String),
) -> List(String) {
  let declared = list.map(entries, fn(entry) { entry.name })
  let models = list.map(catalogue.models, fn(entry) { entry.api_key_env })
  let servers = list.filter_map(catalogue.mcp_servers, server_name)

  list.flatten([declared, models, servers, tools_env, also])
  |> list.filter(fn(name) { name != "" })
  |> list.unique
}

/// The variable an MCP server's key is looked up by, when it has one.
fn server_name(server: catalog.McpServer) -> Result(String, Nil) {
  case server.target {
    catalog.McpStdio(api_key_env: Some(name), ..) -> Ok(name)
    catalog.McpStdio(api_key_env: None, ..) -> Error(Nil)
    catalog.McpHttp(auth:, ..) -> auth_name(auth)
  }
}

/// The variable an HTTP server's authorization reads. An OAuth grant lives in
/// a locked file and is not read here.
fn auth_name(auth: catalog.McpHttpAuth) -> Result(String, Nil) {
  case auth {
    catalog.McpBearerAuth(api_key_env:)
    | catalog.McpMacaroonAuth(api_key_env:) -> Ok(api_key_env)
    catalog.McpNoAuth | catalog.McpOAuth(..) -> Error(Nil)
  }
}

/// A function that answers the values `store` holds for `names` now. A name
/// the store does not answer contributes nothing.
///
/// ## Examples
///
/// ```gleam
/// let store = secret.from_list([#("K", "made-up value")])
/// assert secrets.values(store, ["K", "ABSENT"])() == ["made-up value"]
/// ```
pub fn values(store: SecretStore, names: List(String)) -> fn() -> List(String) {
  fn() { list.filter_map(names, fn(name) { secret.lookup(store, name) }) }
}
