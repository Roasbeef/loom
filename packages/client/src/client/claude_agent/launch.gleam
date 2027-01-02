//// How a Claude agent is started, and everything it is refused.
////
//// The agent is a full coding assistant with tools, settings files and
//// memories of its own. Loom wants only its model: every tool must be Loom's,
//// run under Loom's rules. So a session starts with the agent's own tools
//// off, no settings read from disk, and one tool server, which is the
//// bridge's. The bridge's permission handler then refuses whatever slips past.
////
//// ## Flow
////
//// `spawn` describes the process. `initialize` and `session` are the first two
//// requests it is sent. `credential_name` decides which variable carries the
//// login, and `permit` answers the agent when it asks to use a tool.
////
//// ## The environment
////
//// A child inherits the daemon's environment, which can hold every provider
//// key Loom has. The program is therefore started through a fixed Perl line
//// that deletes every variable not on a short list and then replaces itself
//// with the program. Only names are written on the command line, which any
//// local user can read. The values stay in the environment.
////
//// ## Limits that would break Loom's tools
////
//// Three of the agent's defaults are too small. It cuts a tool's description
//// to about 4,000 characters, and code mode's holds its whole programming
//// interface. It abandons a tool call after five minutes, and a call here may
//// be waiting for a person. It shortens its own conversation, which Loom does
//// itself. Each is set by a variable below.

import client/claude_agent/reply
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam_acp/protocol
import gleam_acp/transport
import gleam_acp/value.{type Value}
import provider/model.{type ResolvedModel}

/// What is needed to start one agent.
pub type Launch {
  Launch(
    /// The program and its arguments, from the model's configuration.
    command: List(String),
    /// The login token or API key. It is never logged.
    credential: String,
    /// The model to ask for.
    target: ResolvedModel,
    /// Loom's instructions.
    system: Option(String),
    /// The most tokens one reply may hold.
    max_output_tokens: Int,
    /// The names of the tools Loom offers.
    tools: List(String),
    /// An empty private directory, which is the agent's home and its working
    /// directory.
    home: String,
    /// The address of the bridge's tool server.
    tools_url: String,
    /// The password for that server, made for this agent alone.
    tools_token: String,
  )
}

/// Host variables the agent may see: where programs are, the language, and how
/// to reach the network.
const passed_through = [
  "PATH", "LANG", "LC_ALL", "HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy",
  "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "SSL_CERT_DIR",
]

/// The variable that carries the tool server's password. The agent is told its
/// name, because the server's settings are written on a command line.
const tools_token_name = "LOOM_TOOLS_TOKEN"

/// Tools of the agent's own that are refused by name as well, so that a later
/// version which ignores an empty list still can't use one.
const denied = [
  "Agent", "Bash", "Edit", "Glob", "Grep", "NotebookEdit", "Read", "Skill",
  "Task", "TodoWrite", "ToolSearch", "WebFetch", "WebSearch", "Write",
]

/// The process to start, or an error when no program is named.
///
/// ## Examples
///
/// ```gleam
/// // launch.spawn(Launch(..launch, command: [])) == Error("no program is named")
/// ```
pub fn spawn(launch: Launch) -> Result(transport.Spawn, String) {
  // An empty name would start the shell's idea of nothing, so it is refused.
  case launch.command {
    [] | ["", ..] -> Error("no program is named")
    [_, ..] -> {
      let own = environment(launch)
      let names = list.append(passed_through, list.map(own, fn(one) { one.0 }))
      transport.spawn("perl", [
        "-e",
        scrub,
        string.join(names, ","),
        ..launch.command
      ])
      |> transport.with_env(own)
      |> transport.in_directory(launch.home)
      |> transport.capture_stderr(launch.home <> "/agent.log")
      |> Ok
    }
  }
}

/// The first argument is the list of names to keep. The rest are the program
/// and its arguments, run without a shell.
const scrub =
  "my %k = map { $_ => 1 } split /,/, shift; delete @ENV{ grep { !$k{$_} } keys %ENV }; exec { $ARGV[0] } @ARGV or exit 127;"

/// The variables set for the agent.
///
/// ## Examples
///
/// ```gleam
/// // list.key_find(launch.environment(launch), "HOME") == Ok(launch.home)
/// ```
pub fn environment(launch: Launch) -> List(#(String, String)) {
  [
    #("HOME", launch.home),
    #("TMPDIR", launch.home),
    #(credential_name(launch.credential), launch.credential),
    #(tools_token_name, launch.tools_token),
    #("CLAUDE_CODE_MAX_OUTPUT_TOKENS", int.to_string(launch.max_output_tokens)),

    // Loom's tools at full size, for as long as a person takes to answer, and
    // as many at once as Claude asks for.
    #("CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH", "2000000"),
    #("MAX_MCP_OUTPUT_TOKENS", "10000000"),
    #("MCP_TOOL_TIMEOUT", held_call_ms),
    #("CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", held_call_ms),
    #("CLAUDE_CODE_MAX_TOOL_USE_CONCURRENCY", "64"),

    // Every tool is listed from the start. A search over them would hide the
    // large ones, and code mode first, until Claude thought to look.
    #("ENABLE_TOOL_SEARCH", "false"),

    // Loom decides when to shorten a conversation and what it remembers.
    #("DISABLE_AUTO_COMPACT", "1"),
    #("DISABLE_COMPACT", "1"),
    #("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1"),
    #("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1"),
    #("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"),
    #("CLAUDE_CODE_THINKING_DISPLAY", "summarized"),
  ]
}

/// A day, which is longer than the bridge keeps an agent waiting.
const held_call_ms = "86400000"

/// The variable a credential belongs in. A plan's login token and an API key
/// are told apart by how each begins.
///
/// ## Examples
///
/// ```gleam
/// assert launch.credential_name("sk-ant-api03-x") == "ANTHROPIC_API_KEY"
/// ```
pub fn credential_name(credential: String) -> String {
  case string.starts_with(credential, "sk-ant-api") {
    True -> "ANTHROPIC_API_KEY"
    False -> "CLAUDE_CODE_OAUTH_TOKEN"
  }
}

/// The opening request. Loom offers the agent no files and no terminal.
///
/// ## Examples
///
/// ```gleam
/// assert launch.initialize().protocol_version == 1
/// ```
pub fn initialize() -> protocol.InitializeRequest {
  protocol.InitializeRequest(
    protocol_version: 1,
    client_capabilities: protocol.ClientCapabilities(
      fs: protocol.FileSystemCapabilities(
        read_text_file: protocol.Unsupported,
        write_text_file: protocol.Unsupported,
        meta: None,
      ),
      terminal: protocol.Unsupported,
      other: dict.new(),
      meta: None,
    ),
    client_info: None,
    meta: None,
  )
}

/// The request that opens a session with Loom's instructions and tools, and
/// nothing else.
///
/// ## Examples
///
/// ```gleam
/// // launch.session(launch).cwd == launch.home
/// ```
pub fn session(launch: Launch) -> protocol.NewSessionRequest {
  protocol.NewSessionRequest(
    cwd: launch.home,
    additional_directories: [],
    mcp_servers: [
      protocol.McpHttp(
        name: reply.server_name,
        url: launch.tools_url,
        headers: [
          protocol.HttpHeader(
            name: "Authorization",
            value: "Bearer ${" <> tools_token_name <> "}",
            meta: None,
          ),
        ],
        meta: None,
      ),
    ],
    meta: Some(meta(launch)),
  )
}

/// What only the Claude agent reads: its instructions, its options, and which
/// of its raw messages to repeat.
fn meta(launch: Launch) -> Value {
  // Loom's instructions replace the agent's own rather than follow them.
  let system = case launch.system {
    Some(text) if text != "" -> text

    // An empty prompt would bring back the agent's own.
    Some(_) | None -> "Follow the user's instructions."
  }

  value.object([
    #("systemPrompt", value.Text(system)),
    #(
      "claudeCode",
      value.object([
        #("options", options(launch.target)),
        #(
          "emitRawSDKMessages",
          value.Array([
            value.object([#("type", value.Text("stream_event"))]),
            value.object([#("type", value.Text("assistant"))]),
          ]),
        ),
      ]),
    ),
  ])
}

/// The options that turn off everything the agent would bring with it.
fn options(target: ResolvedModel) -> Value {
  let model = target.model_id

  // A level is written only when Loom chose one.
  let effort = case effort(target.thinking) {
    Some(level) -> [#("effort", value.Text(level))]
    None -> []
  }

  value.object(
    list.append(effort, [
      // Named here rather than in `ANTHROPIC_MODEL`, which the agent checks with
      // a request of its own before every session.
      #("model", value.Text(model)),
      #("settingSources", value.Array([])),
      #("strictMcpConfig", value.Boolean(True)),
      #("tools", value.Array([])),
      #("disallowedTools", names(denied)),
      #("persistSession", value.Boolean(False)),

      // The model is mapped to itself, so that no alias or later default can
      // put another in its place.
      #(
        "settings",
        value.object([
          #("availableModels", names([model])),
          #("modelOverrides", value.object([#(model, value.Text(model))])),
        ]),
      ),
    ]),
  )
}

/// The agent's word for how hard to think, or none to leave it the model's own
/// level. Current Claude models always think, so there is no word for off.
fn effort(level: model.ThinkingLevel) -> Option(String) {
  case level {
    model.ThinkingOff -> None
    model.ThinkingLow -> Some("low")
    model.ThinkingMedium -> Some("medium")
    model.ThinkingHigh -> Some("high")
    model.ThinkingXHigh -> Some("xhigh")
    model.ThinkingMax | model.ThinkingPersistent -> Some("max")
  }
}

fn names(all: List(String)) -> Value {
  value.Array(list.map(all, value.Text))
}

/// The answer to an agent that asks leave to use a tool. Loom's own tools are
/// always allowed here, because Loom decides about each one when it runs it.
/// Every other tool is refused.
///
/// ## Examples
///
/// ```gleam
/// // launch.permit(request_for("mcp__loom__code_mode"))
/// ```
pub fn permit(
  request: protocol.RequestPermissionRequest,
) -> protocol.RequestPermissionResponse {
  let name = option.unwrap(request.tool_call.name, "")

  // Only a name with the bridge's own prefix changes when the prefix is cut.
  let wanted = case reply.local_name(name) != name {
    True -> protocol.AllowOnce
    False -> protocol.RejectOnce
  }

  // An agent that offers no such choice is told that the call is cancelled.
  let outcome = case
    list.find(request.options, fn(one) { one.kind == wanted })
  {
    Ok(choice) ->
      protocol.PermissionSelected(option_id: choice.option_id, meta: None)
    Error(Nil) -> protocol.PermissionCancelled
  }

  protocol.RequestPermissionResponse(outcome:, meta: None)
}
