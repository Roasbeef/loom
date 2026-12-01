# Jev in Loom: what is used, what is not, and what to try next

Status: **research, 2026-11-28. Not a commitment, and it writes no code.**
The owner asked how Loom uses Jev today, how Jev is used elsewhere, and for a
ranked list of ways Loom could use it better. This note builds on two earlier
notes and does not repeat them: [project-jev-routing.md](project-jev-routing.md)
(the routing design, now built) and [jev-in-the-harness.md](jev-in-the-harness.md)
(a survey of daemon-side decision points, 2026-11-24). Where a fact comes from
the other repositories or from TypeSafe's documentation, the source is named.

In this note, we record the current integration and its thin spots, list the
capabilities of Jev and its clients that Loom leaves unused, and rank the
proposals by value against size. Section 5 is the list to bring back to the
owner.

## 1. What Jev and its clients are

Jev is TypeSafe's "System One" model. It answers typed questions (Noul,
Choice, Score, and since `jev-1.14.0` Box) about one `state` with
probabilities, and writes no text. [jev-in-the-harness.md](jev-in-the-harness.md)
section 1 has the service facts. The owner maintains three clients beside the
Loom checkout:

- **jevelin** (`../jevelin`, Gleam, sans-I/O, Erlang and JavaScript targets,
  not on Hex). Modules `jevelin`, `jevelin/batch`, `jevelin/question`,
  `jevelin/probability` and `jevelin/content`. Besides `evaluate` and
  `decode_response` it has `evaluate_with_model`, `models()` for
  `GET /v1/models`, `send` (one attempt over the caller's transport), and the
  retry advice helpers `retryable_status` and `header` (Retry-After). The
  batch combinators are `map`, `map2` and `all`. It has no Box, no image
  assets and no long-context header. `main` is `493a1b4`, the merge of PR 1
  (the per-label mass tolerance), which is the commit Loom pins.
- **jevelin-mcp** (`../jevelin-mcp`, Gleam on `gleam-mcp`). Four tools,
  `jev_choice`, `jev_score`, `jev_noul` and `jev_batch`. It serves stdio, or
  loopback HTTP at `/mcp` with its own bearer token (`JEV_MCP_TOKEN`). PR 1,
  the self-contained release and `make install`, is still open since
  2026-10-01, and Loom's guide tells readers to check out that PR's commit.
- **jevlar** (`../jevlar`, Go). The same shape as jevelin, with `Map3`,
  `Map4` and `HTTPError.RetryAfter()`.
- `../jevelin-tol` is a checkout of jevelin on its tolerance branch, which has
  since merged. It has no GitHub repository of its own and holds nothing
  `main` lacks.

One other user is the owner's: `Roasbeef/loom-skill-selector`, a Loom
extension built for the `select_skills` hook of
[Loom PR 486](https://github.com/Roasbeef/loom/pull/486). That PR was closed
as stale on 2026-11-28 with its branch kept, so the extension has no hook to run
against on `main`. Public projects that use Jev are many (the `awesome-jev`
lists name several hundred), and none of them was found to use jevelin.

## 2. How Loom uses Jev today

Loom reaches Jev on two paths.

**Path 1: code mode through MCP** ([jev-mcp.md](../jev-mcp.md), merged in
[PR 682](https://github.com/Roasbeef/loom/pull/682)). An `[mcp.jev]` table
starts `jevelin-mcp`, discovery generates `cap/mcp/jev`, and a model-written
program calls it through the broker. Live inference was verified on
2026-10-01. Nothing in the daemon calls this path; only a model does.

**Path 2: daemon-side project routing**, built in five merged PRs
([1388](https://github.com/Roasbeef/loom/pull/1388),
[1394](https://github.com/Roasbeef/loom/pull/1394),
[1396](https://github.com/Roasbeef/loom/pull/1396),
[1403](https://github.com/Roasbeef/loom/pull/1403),
[1405](https://github.com/Roasbeef/loom/pull/1405), all 2026-11-25).

| Piece | File | What it does |
| --- | --- | --- |
| Pure mapping | `packages/project/src/project/jev.gleam` (1172 lines) | Builds up to six questions (`asks_for_work`, `clear_alone`, `continues_listed_ticket` Nouls; `which_ticket`, `decline_reason`, `agent` Choices) with `batch.all` and `batch.map`, and combines the answers with fixed bars. |
| Verdict report | `packages/project/src/project/jev_verdict.gleam` | Coverage, agreement per attach bar, and agreement with the router, over recorded trials. |
| Transport | `packages/client/src/client/jev.gleam` (259 lines) | `key_from`, `client`, `evaluate`, `pass`. Uses `jevelin.http_request` and `jevelin.decode_response` over `client/codex/network`'s fetch. No retry. |
| Settings | `packages/client/src/client/jev_settings.gleam` | `[jev] api_key_env`, `model` (default `jev-latest`), `timeout_ms`. |
| Verdict candidate | `packages/client/src/client/project_jev_judge.gleam` | The composed decider for `projects.verdict` with `router = "jev"`, three rotations of the ticket order. |
| Wiring | `packages/client/src/client/daemon/main.gleam:4977`, `project_host.gleam`, `project_verdict.gleam` | Builds one client at boot from `config.projects.settings.jev` (before the groundwork below; the client is now `config.jev.client`). |

Loom depends on jevelin at the pinned git commit in `packages/project/gleam.toml`
and `packages/client/gleam.toml`. It calls `evaluate_with_model`,
`http_request`, `decode_response`, `question.noul_with_criteria`,
`question.choice` and the batch combinators. It never calls `models()`,
`send`, `retryable_status` or `header`.

### Where the integration is thin or worked around

1. **The transport's error type is routing's.** `client/jev.evaluate` returns
   `project/jev.Why`, whose variants include `LowClarity`, `LowProbability`
   and `Refused`. Those are routing outcomes, not transport failures. A
   second caller would import project mode's reason type and match variants
   that cannot occur for it.
2. **`[jev]` is held under project settings.** The table is top-level in the
   file, but the daemon reads it as `config.projects.settings.jev`. The
   routing note put the keys in their own table precisely so a second caller
   could share them.
3. **Two ways to find the same key.** The MCP path resolves `JEV_API_KEY`
   through `client/secrets`, which accepts a `[secrets]` command source. The
   daemon path reads only the daemon's environment (`client/jev.key_from`). An
   owner who keeps the key in a secret helper gets code-mode Jev and not
   routing.
4. **No metering.** Jev's latency, input tokens and fallbacks by reason reach
   the ledger per decision, but there is no telemetry counter, and
   `token_ceiling` does not count Jev tokens (routing note section 11).
5. **The alias moves.** The default model is `jev-latest`. Every Jev release
   changes the resolved name, which changes the router pin and demotes `auto`
   rules to `observe`. The daemon does not tell the owner which model the
   alias resolves to until a call returns, and `models()` is unused.
6. **No retry guidance.** `network.Response` carries no headers, so a 429 or
   529 cannot be honoured. For routing this is intended (the model router is
   the fallback). For an offline caller, such as labelling, it would not be.
7. **The MCP path is heavy and partly stale in its guide.** Each session
   runtime starts its own `jevelin-mcp` child, measured at 69 MB RSS
   (`docs/review/daemon-resource-usage-2026-10-01.md`). The install depends on
   an open PR. [jev-mcp.md](../jev-mcp.md) says Loom connects MCP servers only
   over stdio, which is no longer true: `[mcp.<name>] url` with
   `auth = "bearer"` exists (`client/mcp/http.gleam`, 2026-10-23), and
   jevelin-mcp serves loopback HTTP. A model still sees a missing
   `cap://mcp/jev` without the reason.
8. **Stale cross-references.** [jev-in-the-harness.md](jev-in-the-harness.md)
   recommended Jev for insight triage, but the offline ordering harness that
   was then built (`packages/client/src/client/insight/`) asks a model, and
   [insight-triage.md](insight-triage.md) does not mention Jev. The
   [setup wizard note](setup-wizard.md) says the `[jev]` table is not yet in
   `configuration.md`; it is.

## 3. Capabilities Loom does not use

From the clients and TypeSafe's documentation (docs.typesafe.ai; the page
paths are given):

- **Box and images.** `jev-1.14.0` locates a target in an image and returns
  a box with a confidence; it always returns a box, so it is paired with a
  Noul (`/primitives/box`). Images go in a top-level `assets` map, 280 to
  1568 px per side, billed as input tokens, behind the header
  `TypeSafe-Danger-Zone-Images: true` (`/images`). TypeSafe labels it
  unstable. No owner client supports it.
- **A long-context header** that raises both token limits to 262k
  (`/changelog`).
- **`GET /v1/models`**, in jevelin as `models()`.
- **Structured criteria and descriptions.** Objects for Choice descriptions
  (what an option covers and excludes), Score levels and Noul criteria
  (`/primitives/advanced`). Loom's routing already uses objects for state and
  ticket descriptions.
- **Agent-shaped patterns** documented with numbers:
  - a run/review/refuse Choice in front of each tool call, which matched 24 of
    24 labelled calls against 14 of 24 for name rules (`/cookbooks/langchain_safety_gate`);
  - three Nouls that check an answer against its evidence, combined into a risk
    score (`/cookbooks/verify_llm_outputs`);
  - a cheap model drafts, one Noul per rule checks it, and a broken rule
    escalates to the strong model, 94.9 percent accuracy at about a seventh of
    the cost (`/cookbooks/sde_cascade`);
  - a Noul after each turn asking whether the request states a lasting fact,
    which then joins later state (`/cookbooks/basic_memory`);
  - ranking beyond 255 candidates with a Noul per item, then a Choice over the
    top 20 (`/cookbooks/infinite_cardinality_choice`);
  - sending every question that might be needed in one request and ignoring
    the rest (`/patterns/fan-out`);
  - "agent run review" in the use-case map: were irreversible actions
    permitted, was the task done (`/concepts/use-case-map`).
- **Retry advice** in jevelin and jevlar, caller-owned.
- **Question discovery.** A model proposes questions, Jev answers them per
  row, and a question is kept only if a downstream predictor improves
  (`/cookbooks/autoresearch_feature_discovery`).

## 4. What this changes in the earlier survey

[jev-in-the-harness.md](jev-in-the-harness.md) section 5 dismissed a native
`cap/jev` for code mode because "the gain is one fewer child process". Three
facts have changed since. The daemon now holds a Jev client with the key, the
child costs 69 MB per session runtime, and its install still rests on an open
PR. The dismissal is worth revisiting (item 11 below). The same note's
recommendation order (insight triage, advisor screen, failure labelling)
still stands, and the insight harness now exists, which makes the first of
them cheaper than it was.

PR 486 kept Jev out of the trusted harness on purpose: "There is no Jev
dependency in the trusted harness." Since 2026-11-25 `client` depends on
jevelin directly, so that reason no longer separates a native selector from
an extension. Which one to build is the owner's call (item 10).

## 5. Proposals, ranked

Value is what the owner gets; size is S (a day or less), M (a few days) or L
(a design note and several slices). Every proposal keeps the property the
routing work rests on: Jev's output is a closed set the host supplied, and a
wrong answer changes an order, skips an optional step or raises attention. It
never takes an action or grants authority. Every one that sends repository
or transcript text is opt-in, as `router = "jev"` is.

### Groundwork

**1. Make `client/jev` a shared client. (High, S.)** Split the transport's
failure (`NoKey`, `Unavailable`, `Invalid`) into its own type in `client/jev`,
and let `project/jev.Why` wrap it. Read `[jev]` into a daemon-level config
value, not `projects.settings`. Files: `client/jev.gleam`,
`client/jev_settings.gleam`, `client/project_settings.gleam`,
`project/jev.gleam`, `client/daemon/main.gleam`, `project_host.gleam`,
`project_jev_judge.gleam`, and their tests. Done: no non-project module
imports `project/jev` to call Jev, and routing tests pass unchanged. Every
proposal below assumes it.

**2. One key path, and the resolved model at boot. (Medium, S.)** Resolve
`[jev] api_key_env` through the same `[secrets]` sources the MCP path uses,
once. Warn when `[jev] model` is an alias while a rule is in `auto`. (As first
built, this called `jevelin.models()` at boot and guessed what an alias pointed
at from release dates. That was removed: the answer was never used in a
decision, every answer names its model, and startup sends nothing until a
caller asks a question. The key is now resolved at the first use, or at startup
when `router = "jev"`.) Files: `client/jev.gleam`, `client/secrets.gleam`,
`client/daemon/main.gleam`, `docs/configuration.md`. Done: a key held only in
a `[secrets]` command reaches routing; the log names where the key came from;
a test covers each.

**3. Meter Jev. (Medium, S.)** Count requests, latency, input tokens and
outcomes by reason in telemetry, and show the day's counts beside the
project board's fallback count. Files: `client/jev.gleam`,
`packages/telemetry`, `session_view/project_board.gleam`. Done: an operator
can read Jev's spend and failure rate without reading the ledger.

**4. Correct the guides. (Medium, S.)** In [jev-mcp.md](../jev-mcp.md),
replace the stdio-only paragraph with an `[mcp.jev] url = "http://127.0.0.1:…/mcp"`
example against one shared jevelin-mcp, after measuring that it serves
several sessions. Note in [insight-triage.md](insight-triage.md) that Jev is
a candidate; fix the setup wizard note's stale line. Done: `make doc-check`
passes, and the HTTP example was run once.

### Decisions with a measurement already in place

**5. Jev as a second candidate in the insight ordering test. (High, S–M.)**
The offline harness exists: `client/insight/lane.gleam` rebuilds a finished
session's rows, `score.gleam` scores an order against the owner's marks, and
`packages/client/dev/insight_slice0.gleam` runs it. Add a Jev request that asks one Noul per
row ("Should the owner open this row before the others?", the rerank
pattern) over the same row text, and sort by probability. Files: new
`client/insight/jev_request.gleam`, `client/insight/score.gleam`,
`packages/client/dev/insight_slice0.gleam`. Done: the slice report has a Jev column beside the
model and newest-first, with top-three hit rate, cost and latency per
session. This is the cheapest comparison of Jev against a model on a real
Loom task, because the labels and the scorer already exist.

**6. Advisor feed screen, in shadow. (High, M.)** As in the earlier survey,
section 4 item 2: Nouls over the advisor slice ("repeating failed steps",
"claiming completion without evidence") beside the step counter, recorded
but not acted on. Every advisor verdict is the label. Files:
`client/advisor.gleam`, `client/advisorslice.gleam`, a small
`client/advisor_screen.gleam`. Done: after two weeks of shadow records, a
table of how many step-threshold feeds the screen would have skipped and how
many of those the advisor answered Quiet.

**7. A run review at the end of a goal or project ticket. (Medium-high, M.)**
The `verify_llm_outputs` shape: one request with three Nouls over the final
message and the check output ("the output shows the condition met", "the
message claims work the output does not show", "an irreversible step ran
that the task did not ask for"). It may only force one more review in
`client/goalloop` or flag a ticket on the board; it never marks anything
complete. Files: `client/goalloop.gleam`, `client/goalcheck.gleam`,
`client/daemon/project_verdict.gleam` or the ticket record. Done: shadow
records over the goal runs of a week, compared with the owner's own
judgement of which were finished.

**8. Tool-call attention in front of approvals, in shadow. (Medium, M.)** The
run/review/refuse Choice from the safety-gate cookbook, asked when a call
reaches `client/escalate`. It may only raise a call's prominence in the
approval dialog. It never approves and never lowers. Files:
`client/escalate.gleam`, `client/escalation_view.gleam`. Done: shadow
agreement with stored operator decisions. Ranked here and not higher because
the arguments are written by the model that wants approval.

**9. Failure labelling for the evaluation instrument. (Medium, S–M,
offline.)** A Choice over the taxonomy classes in
`docs/review/eval-failure-taxonomy-2026-10.md` plus Nouls per symptom, run by
the eval host and never fed to `evalstat` verdicts. Offline, so it should
honour Retry-After, which needs `network.Response` to carry headers. Files:
`packages/eval/src/eval/` (a new labelling command), `client/codex/network.gleam`.
Done: agreement with 30 owner-labelled failures from the protocol's sample.

### Larger and more speculative

**10. Skill and tool disclosure by relevance. (High if it works, M–L.)**
Redo PR 486 from `main`, natively or as the extension. Before a turn, one
Noul per skill preview against the latest user text, at most three loaded at
0.85 or above. The same request can carry a Noul per code-mode capability
module (`cap/mcp/<server>`, `cap/lsp`, …) to choose which modules the
`code_mode` description expands, the staged disclosure that
[tool-search-and-code-mode.md](tool-search-and-code-mode.md) left open.
Files: `client/skills.gleam`, `client/skill_tool.gleam`, the code-mode
description builder in `packages/tools`, and a protocol change for the hook.
Done: the comparison PR 486 planned (selection recall, false activations,
added tokens, latency) on labelled tasks with near misses, against the
prompt-only baseline.

**11. A native `cap/jev` backed by the daemon's client. (Medium, M.)** A
broker capability that takes the same four operations, sends them through
`client/jev` with the daemon's key, and bounds them per session. It removes
the per-session child, the separate install and the dependence on
jevelin-mcp PR 1, and keeps the key out of every session. It costs a change
to `packages/cap`'s surface, a regenerated prelude (`make gen-prelude`), and
a disclosure rule (code-mode text goes to Jev only when the owner enabled
it). Files: `packages/cap/src/cap/jev.gleam`, the broker's dispatch in
`client`, `packages/tools/src/tools/prelude.gleam` (generated). Done: the
program in [jev-mcp.md](../jev-mcp.md) runs unchanged except for its import,
and the HTTP-fixture test passes. Item 4 is the cheaper alternative and
should be measured first.

**12. A cheap-model cascade for summaries. (Medium, M.)** The `sde_cascade`
pattern applied to the `summarize` role, block summaries and compaction
notes. The cheap model writes; Jev asks one Noul per rule ("the summary drops
a file path the retained tail refers to", "it drops an open question", "it
states a result the transcript does not contain"); a rule above 0.7 sends the
work to the stronger role. Files: `client/blocksummary.gleam`, the compaction
hook in `packages/runtime/src/runtime/hooks.gleam`. Done: an eval comparison
of summary faults and cost against the strong role alone.

**13. Memory worth keeping, and recall order. (Medium, M.)** Two uses for
[memory-recall.md](memory-recall.md). A Noul at session end, "does this
exchange state a lasting fact about the project or the owner?", gates what
becomes a memory candidate (the `basic_memory` cookbook). A Noul per
full-text hit reranks `history_search` and memory recall (the
infinite-cardinality pattern). Files: `client/memory.gleam`,
`packages/tools/src/tools/history.gleam`. Done: relevance labels on 30
queries and a top-three comparison against full-text order.

**14. Box for UI checks. (Exploratory, L.)** The web view and the desktop
client are checked today by screenshots and a human or model critique. A Box
with a companion Noul ("is the approve button visible", "where is the
diff drawer") could turn some of those into checked assertions in
end-to-end tests. It needs jevelin to gain assets, Box and the header, which
is an upstream PR; TypeSafe calls the feature unstable; and images leave the
machine. Files: `../jevelin` (new `jevelin/asset`, `question.box`), a
test helper in `packages/web_view/test`. Done: one end-to-end test that
asserts a control's presence and position from a screenshot, with its flip
rate across ten runs.

**15. Questions that predict an eval failure. (Exploratory, L.)** The
question-discovery cookbook applied to evaluation: a model proposes yes/no
questions about a transcript, Jev answers them for every recorded run, and a
question is kept when its answers improve prediction of the run's outcome on
held-out runs. The kept questions become cheap early-warning signals for the
advisor and a feature set for `gepa`'s reflection prompts. `gepa` stays pure;
the work lives in `packages/eval`. Done: a held-out comparison showing whether
any question set predicts failure better than step count alone.

### Upstream, in the owner's other repositories

- jevelin: `map3` and `map4` (jevlar has them), a `retry_after` reader that
  Loom can use once `network.Response` carries headers, and Box and assets
  for item 14.
- jevelin-mcp: merge or close PR 1, since Loom's guide points at its commit.
- `../jevelin-tol` holds nothing that `main` lacks and can be removed. That
  is a deletion, so it is the owner's decision.

## 6. Recommended order

Items 1 to 4 first, as one or two small PRs: they make the client shareable,
fix the key path, and correct the guides. Then item 5, because its labels and
scorer exist and it gives the first measured comparison of Jev against a
model on a Loom task. Then items 6 and 7 in shadow. Items 10 to 15 each need
their own design note and an explicit opt-in for the text they send.
