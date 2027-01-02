//// Publishing a ticket through somebody else's hands: the change goes to one tool
//// of an MCP server, which pushes it and opens the pull request
//// (`[[project.handover]]`, protocol-change/170).
////
//// `client/project_publish` pushes with the credentials of the person whose machine
//// the daemon runs on. A daemon in a cluster has no such person. A key there that
//// can push would sit beside a router that reads what strangers write. So the owner
//// may name a server that has a key already, and it can check for itself what it is
//// asked to push.
////
//// The host makes the call and no model can. The tool is not offered to the router,
//// and the arguments are what the host's own Git printed and what the ledger holds.
////
//// ## What is sent
////
//// The commit stays here. What goes is the commit it starts from, the diff, and the
//// id of the tree the diff leads to. A tree's id is made from its contents, so the
//// server can tell that what it built is what was vouched for, and it takes over no
//// commit, author or message that a worker wrote.
////
//// ## What comes back
////
//// The number and address of the pull request. The address is shown to people as a
//// link, so it has to be a pull request of the very repository that was asked for.
//// A refusal in the server's words goes to a person, cut and cleaned. A server that
//// can't be reached is a failure that may pass, and the publish is tried again. The
//// same `key` is sent each time, which is how the server knows the repeat.
////
//// ## Flow
////
//// `parse` → `for_workspace` → `publish` → `arguments` → `ask` →
//// `read_answer`

import client/bounded_text
import client/catalog
import client/mcp
import client/project_publish.{type Failure, Failed, Unavailable}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json as gleam_json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam_mcp/client as mcp_client
import gleam_mcp/json
import gleam_mcp/protocol
import session_view/text_hygiene
import tom

/// The most bytes of a diff that is handed over. A larger change is a person's to
/// push.
pub const max_diff_bytes = 200_000

/// How long the server may take. It may have to clone the repository first. The
/// host gives a whole publish five minutes.
const call_wall_ms = 240_000

const max_tables = 16

const max_workspace_bytes = 4096

const max_name_bytes = 64

/// The most bytes of a server's refusal that a person is shown.
const max_reason_bytes = 300

/// One `[[project.handover]]` table.
pub type Handover {
  Handover(
    /// The workspace of the project whose tickets are published this way.
    workspace: String,
    /// The `[mcp.<name>]` server.
    server: String,
    /// The server's tool.
    tool: String,
    /// What happens to a worker's commit when the project has no check.
    unchecked: Unchecked,
  )
}

/// What a project with no check does with a commit, which nothing vouches for
/// (protocol-change/174).
pub type Unchecked {
  /// It waits for a person to publish it.
  HoldUnchecked

  /// The host hands it to the server without a person. For a server that opens
  /// a draft in a private repository and runs nothing of it.
  PublishUnchecked
}

/// A ticket's vouched commit and what is said about it.
pub type Work {
  Work(
    /// The project's host repository, whose object store holds the commit.
    directory: String,
    /// The URL pinned when the project was created.
    url: String,
    /// The project and its ticket, which name the work for good.
    project: String,
    /// The ticket's id.
    ticket: String,
    /// The commit.
    commit: String,
    /// The title, as `project_publish.title` made it.
    title: String,
    /// The body, as `project_publish.body` made it.
    body: String,
  )
}

// --- the table ----------------------------------------------------------------

/// Reads every `[[project.handover]]` table. `servers` is the names under `[mcp]`.
///
/// ## Examples
///
/// ```gleam
/// assert project_handover.parse(dict.new(), []) == Ok([])
/// ```
pub fn parse(
  fields: Dict(String, tom.Toml),
  servers: List(String),
) -> Result(List(Handover), String) {
  // No table is the usual case: the daemon's own credentials publish.
  use tables <- result.try(case dict.get(fields, "handover") {
    Error(Nil) -> Ok([])
    Ok(tom.ArrayOfTables(found)) -> Ok(found)
    Ok(_) -> Error("project.handover must be an array of tables")
  })

  use <- bool.guard(
    when: list.drop(tables, max_tables) != [],
    return: Error("project.handover holds more than 16 tables"),
  )
  use handovers <- result.try(list.try_map(tables, handover_from(_, servers)))
  let workspaces = list.map(handovers, fn(each) { each.workspace })

  // Two would leave it to chance where a change goes.
  case list.unique(workspaces) == workspaces {
    True -> Ok(handovers)
    False -> Error("project.handover names a workspace twice")
  }
}

/// Reads one table. Each key is needed.
fn handover_from(
  fields: Dict(String, tom.Toml),
  servers: List(String),
) -> Result(Handover, String) {
  let place = "project.handover"
  use Nil <- result.try(
    list.try_each(dict.keys(fields), fn(key) {
      case key {
        "workspace" | "server" | "tool" | "unchecked" -> Ok(Nil)
        _ -> Error("unknown key `" <> key <> "` in " <> place)
      }
    }),
  )

  // A project is found by the path its owner gave it, so a relative one is no path.
  use workspace <- result.try(case dict.get(fields, "workspace") {
    Ok(tom.String("/" <> _ as path)) ->
      case string.byte_size(path) <= max_workspace_bytes {
        True -> Ok(path)
        False -> Error(place <> ".workspace is too long")
      }
    _ -> Error(place <> ".workspace is required, an absolute path")
  })

  // A server that isn't configured is a mistake to hear of at the start, not at
  // the first publish.
  use server <- result.try(case dict.get(fields, "server") {
    Ok(tom.String(name)) ->
      case list.contains(servers, name) {
        True -> Ok(name)
        False ->
          Error(place <> ".server `" <> name <> "` has no [mcp." <> name <> "]")
      }
    _ -> Error(place <> ".server is required, the name of an [mcp] table")
  })

  // Left out, a person publishes what nothing checked.
  use unchecked <- result.try(case dict.get(fields, "unchecked") {
    Error(Nil) | Ok(tom.String("hold")) -> Ok(HoldUnchecked)
    Ok(tom.String("publish")) -> Ok(PublishUnchecked)
    Ok(_) -> Error(place <> ".unchecked must be \"hold\" or \"publish\"")
  })

  // The server's own name for the tool. Whether it has one is seen when it is asked.
  use tool <- result.map(case dict.get(fields, "tool") {
    Ok(tom.String(name)) if name != "" ->
      case string.byte_size(name) <= max_name_bytes {
        True -> Ok(name)
        False -> Error(place <> ".tool is too long")
      }
    _ -> Error(place <> ".tool is required, the server's name for it")
  })

  Handover(workspace:, server:, tool:, unchecked:)
}

/// The table of one project, if it has one.
///
/// ## Examples
///
/// ```gleam
/// assert project_handover.for_workspace([], "/work/a") == Error(Nil)
/// ```
pub fn for_workspace(
  handovers: List(Handover),
  workspace: String,
) -> Result(Handover, Nil) {
  list.find(handovers, fn(each) { each.workspace == workspace })
}

// --- a publish -----------------------------------------------------------------

/// Hands a vouched commit over and answers the address of its pull request.
///
/// ## Examples
///
/// ```gleam
/// // let ask = project_handover.ask(handover, servers, options, _)
/// // project_handover.publish(handover, ask, tools, work)
/// // -> Ok("https://github.com/o/r/pull/7")
/// ```
pub fn publish(
  handover: Handover,
  ask: fn(json.JsonValue) -> Result(protocol.CallToolResult, Failure),
  tools: project_publish.Tools,
  work: Work,
) -> Result(String, Failure) {
  use #(owner, name) <- result.try(
    project_publish.repository_of(work.url)
    |> result.map_error(fn(_) {
      Unavailable("the pinned remote URL has no GitHub owner and name")
    }),
  )
  let repository = owner <> "/" <> name
  use change <- result.try(project_publish.take_apart(
    tools,
    work.directory,
    work.commit,
  ))

  // A person gets the reason here, where the server could only say "too long".
  use <- bool.lazy_guard(
    when: string.byte_size(change.diff) > max_diff_bytes,
    return: fn() {
      Error(Unavailable(
        "the change is larger than "
        <> int.to_string(max_diff_bytes)
        <> " bytes, so a person has to push it",
      ))
    },
  )
  use answer <- result.try(ask(arguments(repository, work, change)))

  read_answer(handover.server, repository, answer)
}

/// The arguments of the call. The tool's schema is the server's, and these seven
/// names are what protocol-change/170 asks of a tool that is named here.
///
/// ## Examples
///
/// ```gleam
/// // project_handover.arguments("o/r", work, change)
/// ```
pub fn arguments(
  repository: String,
  work: Work,
  change: project_publish.Change,
) -> json.JsonValue {
  json.Object([
    #("repository", json.String(repository)),
    #("key", json.String(work.project <> "-" <> work.ticket)),
    #("base", json.String(change.base)),
    #("tree", json.String(change.tree)),
    #("diff", json.String(change.diff)),
    #("title", json.String(work.title)),
    #("summary", json.String(work.body)),
  ])
}

/// Starts the one server, makes the one call and stops it. A publish is rare and
/// belongs to no session, so there is no client to keep. Listing the tools is part
/// of the start, and from the listing the client learns which arguments the server
/// wants repeated in headers.
///
/// ## Examples
///
/// ```gleam
/// // project_handover.ask(handover, servers, options, arguments)
/// ```
pub fn ask(
  handover: Handover,
  servers: List(catalog.McpServer),
  options: mcp.Options,
  arguments: json.JsonValue,
) -> Result(protocol.CallToolResult, Failure) {
  let wanted = list.filter(servers, fn(each) { each.name == handover.server })
  let #(layer, _refusals) = mcp.start(wanted, options)
  let answered = {
    use server <- result.try(
      list.first(layer.servers)
      |> result.map_error(fn(_) {
        Failed("the server `" <> handover.server <> "` did not start")
      }),
    )

    // A tool that isn't listed was misnamed, or its server is an older one.
    use Nil <- result.try(
      case list.any(server.listed, fn(each) { each.name == handover.tool }) {
        True -> Ok(Nil)
        False ->
          Error(Unavailable(
            "the server `"
            <> handover.server
            <> "` has no tool `"
            <> handover.tool
            <> "`",
          ))
      },
    )

    mcp_client.call_tool(server.client, handover.tool, arguments, call_wall_ms)
    |> result.map_error(fn(_) {
      Failed("the server `" <> handover.server <> "` gave no answer")
    })
  }
  let _closed = mcp.close(layer, within: 5000)

  answered
}

/// The address of the pull request, or why there is none. Every word of the answer
/// is the server's.
///
/// ## Examples
///
/// ```gleam
/// // project_handover.read_answer("forge", "o/r", found)
/// // -> Ok("https://github.com/o/r/pull/7")
/// ```
pub fn read_answer(
  server: String,
  repository: String,
  found: protocol.CallToolResult,
) -> Result(String, Failure) {
  let said =
    list.filter_map(found.content, fn(block) {
      case block {
        protocol.Text(text:) -> Ok(text)
        protocol.Other(..) -> Error(Nil)
      }
    })
    |> string.join(" ")

  use <- bool.lazy_guard(when: found.is_error, return: fn() {
    Error(Unavailable(
      "the server `"
      <> server
      <> "` refused it: "
      <> bounded_text.clip(text_hygiene.single_line(said), max_reason_bytes),
    ))
  })

  // A server may answer in fields, in text or in both. The fields are preferred.
  let answer = case found.structured_content {
    Some(value) -> json.to_string(value)
    None -> said
  }

  let number = {
    use number <- decode.field("number", decode.int)
    use url <- decode.field("url", decode.string)
    decode.success(#(number, url))
  }

  // The link is built here from the number. The server's own has to say the same
  // in any letter case, so that a wrong repository is seen and not shown.
  case gleam_json.parse(answer, number) {
    Ok(#(number, url)) if number > 0 -> {
      let expected =
        "https://github.com/" <> repository <> "/pull/" <> int.to_string(number)

      // Another repository's pull request is no answer to this publish.
      case string.lowercase(url) == string.lowercase(expected) {
        True -> Ok(expected)
        False -> Error(Unavailable(elsewhere(server)))
      }
    }
    Ok(_) | Error(_) -> Error(Unavailable(elsewhere(server)))
  }
}

fn elsewhere(server: String) -> String {
  "the server `"
  <> server
  <> "` answered with something that is no pull request of this repository"
}
