# Sign in with ChatGPT

Loom's native subscription provider implements OpenAI's documented
[Sign in with ChatGPT flow for open-source apps](https://developers.openai.com/siwc/token-sharing-open-source/sign-in).
The browser grants an application permission to use ChatGPT plan allowance.
Loom then sends its own history and tool definitions to the public Responses
API at `https://api.openai.com/v1/responses`, with `store: false` and
`stream: true`. Loom owns the conversation, tool execution, policy, and agent
loop. Account model discovery uses authenticated `GET /v1/models` on the same
public API origin.
[Models and inference](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference).

The catalogue keeps `dialect = "codex-subscription"`, `auth = "codex"`, and
the `loomd codex` command spelling for compatibility. The native path uses
Gleam modules in the server's BEAM application. It requires browser PKCE login;
the old Go helper and device grant are outside this authentication path.
Platform API-key inference remains a separately configured `openai-responses`
provider with usage-based Platform billing.

## Sign in

Run the command on the machine that will make subscription requests:

```sh
loomd codex login --profile personal
```

Open its printed `http://127.0.0.1:PORT/auth/start` URL in a browser on that
machine. The listener binds an ephemeral port on literal `127.0.0.1`; it
checks the exact bound Host authority before exposing the authorization
redirect or accepting a callback. The displayed URL contains no credential.
Only the browser receives the issuer redirect, including a returning
profile's signed identity hint. Login expires after ten minutes.
Loom has no device-code flow, so `--device` is refused like any unknown
argument.

Profile names contain 1-64 ASCII letters, digits, underscores, or hyphens,
and start with a letter or digit. Omitting `--profile` selects `default`.
Loom stores native profiles under
`$XDG_CONFIG_HOME/loom/chatgpt-subscription`, or
`$HOME/.config/loom/chatgpt-subscription` when `XDG_CONFIG_HOME` is unset.
Loom doesn't import an installed Codex CLI login or the old helper's grants.
Sign in again to create the native grant.

A new profile sends `client_id=dynamic_agent_client`, a stable
`ext_agent_host_id`, PKCE challenge, state, and nonce. It saves the issued
client ID together with the grant, only after the code exchange and ID token
verification succeed; a callback whose exchange fails leaves the profile
without a registration. Gose validates the ID token's
RS256 signature against the fixed issuer JWKS, its issuer, issued-client
audience, expiry, nonce, and nonempty subject. Multiple audiences also
require the matching authorized party. A returning login reuses the saved
client and host binding; a different account cannot silently replace that
registration.
[Profiles and sessions](https://developers.openai.com/siwc/token-sharing-open-source/profiles-and-sessions).

Identity permission and permission to spend plan allowance are distinct.
An identity-only grant is saved, including when no refresh token was issued.
Inference and model discovery require both `resource.invoke` and
`chatgpt.tokens.use.direct`; otherwise Loom reports
`plan_permission_required`. Sign in again and grant plan usage to enable
those operations. A signed-in status describes the saved grant, and does
not prove that a live request is entitled or that its access token is fresh.

## A browser on another machine

For a headless remote host, start login there and leave it waiting. Read
`PORT` from the printed URL. In a second terminal on your browser machine,
forward that exact port to the remote machine:

```sh
ssh -N -L 127.0.0.1:PORT:127.0.0.1:PORT user@remote
```

Replace both `PORT` occurrences with the printed number, then open the
unchanged printed URL in your local browser. Keep the SSH tunnel open through
the callback. The local and remote ports must match because the selected
callback URI and Host authority belong to that attempt. If the local port
is occupied, free it or start a fresh login attempt. The SSH tunnel carries
the callback to the remote listener; credentials stay with the remote
profile. Copying a token file is unnecessary. This forwarding procedure
has not been tested against a live account.

## Configure Loom

Inspect the account's visible model IDs:

```sh
loomd codex status --profile personal
loomd codex models --profile personal
```

The subscription response contains `models` entries identified by `slug`.
Loom lists only entries with `visibility = "list"`, preserves the server's
order, and emits bounded JSON containing model IDs only. Account
visibility does not establish context windows, output limits, reasoning
capabilities, or successful inference. Configure those properties using the
model's documented capabilities and Loom's local limits.

Create `~/.loom/loom.toml` with a subscription entry and role route. Replace
`MODEL_ID_FROM_MODELS` with an exact visible ID. The numeric limits below
are configuration examples, not metadata returned by model discovery.

```toml
[models.codex-personal]
dialect = "codex-subscription"
auth = "codex"
profile = "personal"
model_id = "MODEL_ID_FROM_MODELS"
context_window = 128000
max_output_tokens = 8192
thinking = "off"

[roles]
main = ["codex-personal"]
subagent = ["codex-personal"]
```

A session reads the configuration when it is created, opened, or resumed.
Stop and reopen an existing session after changing its configuration. The
`[daemon]` and `[peers]` tables require a daemon restart. Several model entries
can use the same credential profile. Keep an existing entry name stable:
that name is Loom's durable provider identity.

### Keep Baseten as the default and select a Codex role profile

There are two separate profiles. `loomd codex login --profile personal`
creates a credential record. `[profiles.codex.roles]` creates a named set of
role routes, selected with `loom --model-profile codex`. A role profile contains
model entry names; each subscription entry points to its credential profile.

Keep your existing Baseten model entry and settings. In the following example
it is called `baseten-oss`; substitute its actual name in each role chain.
Add three subscription entries to the same configuration. Model IDs vary by
account; confirm them with `codex models` before using them. The output ceilings are local choices.

```toml
[models.codex-sol-6-1]
dialect = "codex-subscription"
auth = "codex"
profile = "personal"
model_id = "gpt-6.1-sol"
context_window = 500000
max_output_tokens = 32768
thinking = "low"

[models.codex-worker]
dialect = "codex-subscription"
auth = "codex"
profile = "personal"
model_id = "gpt-6-luna"
context_window = 272000
max_output_tokens = 8192
thinking = "medium"

[models.codex-astra]
dialect = "codex-subscription"
auth = "codex"
profile = "personal"
model_id = "gpt-6-astra"
context_window = 272000
max_output_tokens = 8192
thinking = "medium"

# These are the default routes when no role profile is selected.
[roles]
main = ["baseten-oss"]
subagent = ["baseten-oss"]
summarize = ["baseten-oss"]
advisor = ["baseten-oss"]

# Sol main, Luna children and summaries, Astra advisor.
[profiles.codex.roles]
main = ["codex-sol-6-1"]
subagent = ["codex-worker"]
advisor = ["codex-astra"]
summarize = ["codex-worker"]

# This optional split inherits Baseten main and advisor.
[profiles.codex-split.roles]
subagent = ["codex-worker"]
summarize = ["codex-worker"]
```

The Sol entry uses a 500,000-token local context budget. Loom already takes
this limit from `context_window`; extending an existing entry needs only a
configuration edit. Automatic compaction starts above
`context_window - reserve_tokens`; `LOOM_COMPACTION_RESERVE` controls the reserve
and defaults to 16,384 tokens. Stop and reopen an existing session to load the
new limit.

[GPT-6.1 Sol's API documentation](https://developers.openai.com/api/docs/models/gpt-6.1-sol)
lists a 1,050,000-token context window. The example leaves room below that
maximum; it does not establish a subscription account's inference entitlement.
Model discovery returns IDs only. Platform API-key requests using
`openai-responses` have separate billing, including higher rates above 272,000
input tokens. Check the linked model documentation before raising an API-key
entry's budget.

Merge these role keys into your existing `[roles]` table; do not define that
table twice. Other routes, such as `advisor` and `vision`, are inherited when a
profile omits them. A profile replaces each named chain whole. Its selection
is saved with the session, so resuming that session keeps the same profile.
`/model` changes one strand's selected entry; it does not select a role profile.
`/profile codex-split` (or `/model-profile codex-split`) switches a running
session to a profile, and `/profile default` returns it to `[roles]`. The switch
restarts the session, is refused while a strand runs, and leaves a strand chosen
with `/model` on its own entry.
A sub-agent's explicit model argument can override the `subagent` default.

All three ChatGPT entries share `profile = "personal"`, so one login is sufficient.
Separate credential profiles have independent registration and grant records,
but do not create extra plan allowance for the same account.

The per-session `summarize` route serves structural block summaries and agent
activity descriptions. Current compaction builds local notes and checkpoints;
configuring `summarize` does not add a model call to that compaction path.

Responses requests opt into `reasoning.summary = "auto"`. The readable thinking
blocks contain the provider's reasoning summary; encrypted reasoning remains
opaque replay data. Loom may condense a long provider summary into a short
collapsed-block headline through the `summarize` role. Expanding that block
shows the original provider summary. This headline does not replace encrypted
reasoning or the original summary in conversation replay.

Subscription entries reject `api_key_env`, `base_url`, and custom headers.
To configure Platform billing, use `openai-responses` with `auth = "api-key"`
and an `api_key_env` name. Configured subscription prices are API reference
estimates, not ChatGPT plan credits or account charges. Failed attempts retain
reported usage; missing usage or pricing remains unknown or partial.

## Request Fast mode

Set `service_tier = "fast"` on a specific model entry to request Fast mode:

```toml
[models.codex-sol-fast]
dialect = "codex-subscription"
auth = "codex"
profile = "personal"
model_id = "gpt-6.1-sol"
service_tier = "fast"
context_window = 272000
max_output_tokens = 32768
thinking = "medium"
```

Load the updated configuration, then select `/model codex-sol-fast`. The same
key works for API-key `openai-responses` entries. It sends the request's
`service_tier = "priority"`, OpenAI's compatible Fast-mode wire alias,
independently of reasoning effort and cybersecurity access. The native
subscription endpoint currently rejects the newer `"fast"` wire spelling.
Omitting the key leaves the provider default in place; `"default"` explicitly
requests standard processing. Other values and dialects refuse configuration.
Each fallback entry sends its own selection.

Fast mode is opt-in and can consume more included subscription allowance or
incur higher API charges. The provider decides eligibility and may serve a
standard tier despite the requested tier. Configuration does not establish
that a response was served faster. Loom's configured price estimates are not
an authoritative subscription charge or a confirmation of the served tier.
Use a separate model entry and matching price card when comparing estimates.
See [Codex speed](https://learn.chatgpt.com/docs/agent-configuration/speed) and
[Responses Fast mode](https://developers.openai.com/api/docs/guides/fast-mode)
for current availability and billing.

## Observe the served model and access program

Leave `cyber_access` out of a `codex-subscription` entry. The request then omits
`access_programs`, and the endpoint applies the program the signed-in account
holds for that model. An entry that names a program has it forwarded, and the
endpoint has answered an explicit `daybreak_blue` with `standard`.

Measured on 2026-12-21 through `loom run`, on one account that holds Daybreak
Blue, reading the program the response reports:

| Model | `cyber_access` omitted | `cyber_access = "daybreak_blue"` |
|---|---|---|
| `gpt-6-sol` | `daybreak_blue` (7 of 7) | `standard` (4 of 4) |
| `gpt-6-luna` | `daybreak_blue` (1 of 1) | `standard` (1 of 1) |
| `gpt-5.6-sol` | `daybreak_blue` (1 of 1) | `standard` (1 of 1) |
| `gpt-6.1-sol` | `standard` (7 of 7) | `standard` (3 of 3) |
| `gpt-6-astra` | `standard` (5 of 5) | `standard` (3 of 3) |

`gpt-daybreak-blue-latest` was refused with `model_not_found` on the same day
and is not in the list `loomd codex models` returns. The Codex app offers
Daybreak on `gpt-6.1-sol` and `gpt-6-astra` to this account, and signing in to
Loom again did not change the result, so the program an account gets here can be
narrower than in Codex. The endpoint's rule is not
documented and has changed before: check the reported program, below, after a
model change. Omission does not grant access the account lacks.

API-key `openai-responses` entries can still select `standard`, `daybreak_blue`
or `daybreak_red` with `cyber_access`. Unsupported dialects and invalid values
refuse configuration. A remote permission denial stays a failed request, and a
retryable failure uses the fallback entry's own dialect and options.

A settled stream exposes the configured alias as `AssistantMessage.model` and
the served model as `AssistantMessage.response_model`. The adapter prefers
`openai-model` from HTTP or event headers and falls back to the response
envelope's model when no valid header is available. When the
terminal response supplies a bounded program identifier, it is retained at
`AssistantMessage.diagnostics["loom.openai-responses.v1"].access_programs.cyber`.
Compare that returned value with the expected program to detect a downgrade.
Missing or malformed access metadata is omitted, so absence cannot establish
which program served the request. The response model can itself echo an alias;
that value does not establish the underlying model in that case. These
observations survive the message codec and never become replayed request options. Failed streams have no settled
message carrying them.

The [Daybreak guide](https://developers.openai.com/api/docs/guides/daybreak)
documents eligible models and required approval. A model's self-description
does not prove the selected model or program.

## Test end to end

Build both the server and terminal from your checkout. Use a fresh state
directory and a trial workspace outside `/tmp`, which the jail replaces with
scratch storage. The following commands keep the installed daemon's state
separate. `LOOM_ROOT` names this checkout; `TRIAL_CONFIG` is a copy of your
configuration with the entries and profiles above.

```sh
LOOM_ROOT=<path to your Loom checkout>
TRIAL_CONFIG="$HOME/.loom-codex-e2e.toml"
TRIAL_STATE="$HOME/.loom-codex-e2e"
TRIAL_WORKSPACE="$HOME/loom-codex-e2e-workspace"

cd "$LOOM_ROOT"
make codemode-seed
make release
make tui-shipment
mkdir -p "$TRIAL_WORKSPACE"

LOOMD="$LOOM_ROOT/build/release/loom/bin/loomd"
"$LOOMD" codex login --profile personal
"$LOOMD" codex status --profile personal
"$LOOMD" codex models --profile personal

# Fill TRIAL_CONFIG with your existing Baseten entry and the profile example.
"$LOOM_ROOT/bin/loom" \
  --server "$LOOMD" --state-dir "$TRIAL_STATE" \
  --config "$TRIAL_CONFIG" --workspace "$TRIAL_WORKSPACE" \
  --model-profile codex
```

1. **Native main inference.** Ask for a short explanation. Confirm the main
   strand uses Sol 6.1 and returns an answer. A successful models listing
   alone does not prove inference entitlement.
2. **A real tool round trip.** Ask it to create `hello.txt` containing one line,
   read it back through a tool, and quote the contents. Check the file yourself
   in the trial workspace. This exercises request encoding, tool-call streaming,
   local execution, and the next Responses request with the tool result.
3. **Worker routing.** Ask it to delegate a short, read-only inspection of that
   file to a child without a model override. Inspect the child strand and confirm
   Luna. Check that it returns the result to main. Ask main to use `code_mode`
   to read the same file, so the satellite and capability broker are exercised.
   The automatic advisor should complete its review on Astra; a quiet verdict
   is a successful review and need not produce a visible nudge.
4. **Summaries.** Run enough child activity for an activity description or a
   structural block summary. The `codex` profile routes `summarize` only to
   `codex-worker`, so a summary requested under it can use no other entry.
   Loom does not display which entry served a request; judge the step by the
   summary appearing and by the absence of authentication errors. Normal
   compaction and shared-domain maintenance do not exercise this per-session
   route.
5. **Split profile.** Create another new session with `--model-profile codex-split`.
   Confirm main uses Baseten and an unoverridden child uses `codex-worker`.
   Create a new session without `--model-profile` to confirm the default worker
   and summarizer routes remain Baseten. Existing sessions retain their original
   profile; give each trial its own workspace or choose New session explicitly.
6. **Resume and stop.** Close and resume the trial session. Its saved profile and
   transcript should remain intact. Stop a long native response and check that
   the session accepts another prompt. The local native fixture tests cover
   cancellation custody; this step checks the real account transport.

If status shows an identity-only grant, sign in again and grant plan usage.
`plan_permission_required` is an authorization refusal, not a model-name error.
If discovery works but inference fails, record the exact model ID and the
in-band error; do not infer model support from visibility. API reference costs
in the UI are estimates and do not show actual plan allowance remaining.

`unknown_signing_key` means the ID token named a signing key that the
issuer's published key set did not contain, even after Loom fetched the set a
second time. It points at the issuer's key publication, not at the account or
the saved grant, so signing in again does not help. `invalid_identity_*` codes
identify the refused check without exposing token contents. For example,
`invalid_identity_signature`, `invalid_identity_issuer`,
`invalid_identity_audience`, `invalid_identity_nonce`, and
`invalid_identity_subject` keep those refusals separate.

`invalid_identity_issued_in_future` means the ID token's UTC `iat` is more
than five seconds ahead of the local clock. The same five-second tolerance
bounds `nbf` and expiry; `invalid_identity_not_yet_valid` and
`invalid_identity_expired` identify those failures. Changing the displayed
timezone does not change JWT timestamps. Check actual clock synchronization
when a fresh login fails these time checks. Larger offsets are still refused,
and signature, issuer, audience, nonce and subject checks remain mandatory.
The bound follows the five-second tolerance in
[OpenAI's ID-token verification example](https://developers.openai.com/siwc/website).

## Refresh and logout

Each operation acquires a bounded cross-process lock for its profile, rereads
its protected record, and atomically saves any rotated grant before releasing
the lock. No bearer cache survives across operations. The lock is released
before inference HTTP begins, so status, model discovery, login, and logout
can run while a stream is active. Login holds the lock through its browser
attempt; another operation reports `profile_busy` after a five-second wait.

```sh
loomd codex logout --profile personal
```

Logout attempts revocation of the saved refresh token, clears the local grant,
and retains the host, issued client, and verified subject for returning login.
If revocation cannot be confirmed, Loom still clears the local grant and asks
the operator to review the grant in ChatGPT settings. Logout does not retract
an already-admitted network request. Terminal refresh failures clear the grant
while preserving its registration; temporary endpoint failures preserve the
last durable grant. Tokens belong only in the protected profile and native
HTTP authorization boundary, never in catalogue entries or terminal output.

The prepared operation's surviving Weft scope adopts HTTP and callback
listener owners before admission. Cancellation or consumer loss closes those
owners, and a normal operation-owner exit proves their original drain
witnesses have completed.

## What the fixtures cover

Account model discovery returns `models[].slug` with a `visibility` field,
not the Platform API's `data[].id`. Regressions cover listed-model projection,
metadata omission, malformed entries, and bounds checked before visibility
filtering. Three stream properties of the subscription endpoint are also
covered: the native creator stays alive until its HTTP owner drains, a terminal
response may carry `output: []` after every streamed item has closed, and an
added message may already carry `status: completed` before its content
streams. Content closure, the tool namespace and populated terminal
consistency remain checked.

Native fixtures cover signed identity, PKCE callback binding, actual loopback
Host validation, concurrent refresh, logout, bounded HTTP, CLI rendering, and
cancellation custody. The role-profile regression checks that selected worker
and summary roles reach the shared native credential profile while default
Baseten routes remain unchanged.

Fixtures and release smokes do not establish that an account is entitled to a
model, or that a live login, inference request, or subscription tool turn
succeeds. The operator trial above is the check for those. The
[architecture note](architecture/codex-subscription.md) describes the design
and its custody rules.
