# Claude agent provider

The `claude-agent` dialect answers a model request with a signed-in Claude agent
program in place of an HTTP request with an API key. Loom keeps the loop, the
tools, the broker and the record, as with any other model.
[ADR-024](../adr/024-a-claude-agent-stands-as-a-model.md) says why, and what it
costs. [Configuration](../configuration.md#modelsname) has the keys.

## Setting it up

The program is
[`claude-agent-acp`](https://github.com/agentclientprotocol/claude-agent-acp),
which needs Node.js. The daemon's machine also needs `perl`, which clears the
environment before the program starts. The login is a token from
`claude setup-token`, or an API key.

```toml
[models.opus]
dialect = "claude-agent"
command = ["node", "/opt/claude-agent-acp/dist/index.js"]
api_key_env = "CLAUDE_LOGIN"
model_id = "claude-opus-5-6"
context_window = 1000000
max_output_tokens = 32000
thinking = "high"

[roles]
main = ["opus"]
```

A value that begins with `sk-ant-api` is given to the program as an API key, and
any other as a plan's login token. The two are billed differently. Whether a use
is covered by a plan is between the operator and Anthropic; Loom does not check.

## The path of a request

1. The gateway hands the request to the daemon's one *desk*
   (`client/claude_agent/desk`), through the agent transport that
   `client/daemon/main` gives every session's gateway.
2. The desk looks for an agent at rest that was started with the same program,
   login, model, thinking level, instructions, tools and output limit, and that
   holds exactly this conversation (`client/claude_agent/dialogue`). It lends
   that agent out, or starts one.
3. The agent's *session* (`client/claude_agent/session`) gives it what is new: a
   prompt, or the results of the calls it waits on.
4. The program repeats the model's raw events. `client/claude_agent/reply`
   checks the model's name, takes the tool server's prefix off each tool's name,
   also where a call's arguments name a tool, and passes the events on. The Anthropic adapter folds them.
5. The reply ends with Claude's turn, or with its tool calls. In the second case
   the program has meanwhile called the tool server
   (`client/claude_agent/tool_server`), and those calls are held open.

Loom then runs the tools itself and sends its next request, which finds the
agent again in step 2.

## When an agent is not used again

A new agent is started, with the conversation as lines of JSON, when anything in
it differs from what the agent holds: after compaction, a rewind, a fork, a
change of tools or instructions, a reply from another model, or a daemon
restart. The same happens after a reply that was cut short, refused, or called a
tool that does not exist, because the program goes on from those by itself.

An agent at rest is closed after thirty minutes, and at most twelve rest at once.
A request without tools, such as a summary, gets an agent for that one reply.

## What the program is allowed

- **Tools.** Its own are off. Loom's are listed in full from the start, with no
  limit on a description's length, so code mode's prelude arrives whole. Calls in
  one reply arrive together, and a call may be held for a day.
- **Files.** It has a private empty directory for its home and works in it. The
  directory is under `<state-dir>/claude-agents`, is hidden from jailed commands,
  and is deleted with the agent.
- **Environment.** Only the path, the language, the proxy and certificate
  variables, and what the bridge sets. The daemon's other secrets are not there.
- **Secrets.** The login and the tool server's password are passed in the
  environment, never on a command line. Each agent has its own password, which
  decides what tools it sees and whose calls it can wait on. The server listens
  on 127.0.0.1 only.

## Failures

A failure before the model answers has a status, so the retry ladder and a
role's fallback chain work as with any provider. A spent plan limit is a 429. A
program that does not start is a 502 with its own reason. After the model has
begun to answer, a failure breaks the stream, and Loom's retry starts again.

A request that is cancelled closes its agent. The guard process in the desk ends
only once the reply is over or the agent is gone, which is what the gateway
waits for before it starts other work.

## Usage

Token counts are the model's own. The billing arrangement is recorded as `other`
and not `api`, since a plan's tokens have no price of their own. With a
`pricing` table, costs are reference figures.

## Differences from the API

- After a new agent takes over a conversation, Claude has it as text and without
  its earlier thinking.
- `thinking = "off"` leaves the level to the model, because current Claude models
  always think. `persistent` is sent as `max`.
- The program adds a line that names itself, a note on the machine and the date,
  and one short request for a title.

## Testing

`client/claude_agent_test` covers the rules, and `client/claude_agent_desk_test`
the whole bridge against a scripted agent. With `LOOM_TEST_CLAUDE_AGENT` set to a
command, the second runs the same conversations on a real program. Point that
program's `ANTHROPIC_BASE_URL` at a scripted server to spend nothing.
