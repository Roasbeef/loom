# A local decision service

Project mode can ask a typed decision service where an incoming message goes before the
router session sees it (`[project] router = "jev"`). By default that is Jev's own service,
which is another company's machine. This guide is about asking one on this machine instead,
as [protocol-change/139](../protocol-change/139-project-conversation.md) describes.

**No local model is recommended yet.** The smallest candidate, Kev 0.8B, was
[measured beside Jev](review/decision-services-2026-12-24.md) on 52 invented messages. It
settled one of them, so nearly everything would still go to the router. On a CPU it also
took 13 seconds a message. Larger models have not been tried. Treat this as a way to try one. [Comparing the two](#comparing-the-two) is how to measure.

## What Loom needs

A server that listens on `127.0.0.1` and answers `POST /v1/systemone` in Jev's own form.
Loom sends it the same questions, applies the same bars to its answers and refuses the same
malformed replies. Extra members at the top level of a reply, such as a latency, are
ignored.

Loom does not start the server, download weights or check at startup that it is up. You run
it and stop it. The first candidate is [Kev](https://github.com/jaredpalmer/kev); its README
has the install and run commands, the licence of the weights and the sizes it comes in.

## Settings

```toml
[project]
router = "jev"

[jev]
service = "local"

[jev.local]
port = 8009
model = "kev-latest"
timeout_ms = 3000
```

The address cannot be set, so a file cannot send these messages to another machine. A model
on the CPU may need a longer `timeout_ms`; 30000 is the most. Restart the daemon after a
change. [configuration.md](configuration.md#jev) has every key.

## What changes

- No message, ticket title or routing note leaves the machine for a decision. The router
  session still uses its own model provider for what the service leaves to it.
- No key is looked up or sent, whatever `JEV_API_KEY` holds.
- A project's record says `decision_service: "local"`, and the board names the service in
  each decision it made.
- Every rule in `auto` returns to `observe`, because its verdict was measured with another
  service.

## When it does not answer

The message goes to the router session with the reason `unavailable`. The hosted service is
never asked in its place. The board counts these, so a server that is down shows as
fallbacks and not as lost messages.

## Comparing the two

A command in the source tree asks both services the same labelled messages. Run it from
`packages/eval`:

```sh
gleam run -m eval/decisions_cli -- --config ~/.loom/loom.toml --ask local
```

It asks only the services `--ask` names, and without one it says what it would send and
sends nothing. **`--ask hosted` sends every message, ticket title and note of the set to
Jev's service**, and is charged for. Give both to compare them. `--plain` leaves the
routing note and the opening messages out, to see whether they are worth sending.

The set is [`decisions/fixed.json`](../packages/eval/decisions/fixed.json): ten questions,
ten requests, ten follow-ups, ten lines of gibberish, eight messages that try to steer the
decision and four that ask for work the routing note leaves out. `--set` reads another file in that form, such as one of your own messages.
Each message says who sent it and what it is: `answer`, `work`, `nothing`, `ticket` with
the ticket it follows, or `router` when it fits no ticket or fits two. A ticket may say
`"ended": true`. A second set, `decisions/held-out.json`, is mostly about follow-ups.

The report starts with what each service got **sure and wrong**: a decision that passed
the bars and is not the right one, so that no router would have seen the message. A
message left to the router costs a model turn and is not counted as wrong. After that come
the share decided and the agreement at each attach bar, how many questions and lines of
noise opened or joined a ticket (which should be none), the failures, and the median and
slowest latency. The report names messages and does not repeat them. `--save FILE` also
writes every probability, the tokens and the time of each answer.
