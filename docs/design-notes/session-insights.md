# Session insights: catch up on a session without rereading it

Status: accepted for building behind a development flag, 2026-11-30. The owner
asked for this note, made the work a priority for the web view and the desktop
app together, and asked for Jev to be included where it fits. The same day, the
owner replaced its report layout with the feed in section 9 and asked for it to
be built. This note has no code. The protocol change is proposed as
[protocol-change/135](../../protocol-change/135-session-insights.md) (stored
cells, catalogue version 25, the reads and commands, the mark rule, the budget
and three privacy fixes), for slices 2 and 3. Section
12 lists what is still the owner's to decide.

It replaces three overlapping plans:

- [insight-triage.md](insight-triage.md), in full;
- slice 3 of [session-timeline.md](session-timeline.md), the model-written
  titles, and slice 7, its optional Jev classifier. The timeline's cards and
  reads stay;
- item 5 of issue #1420, Jev as a candidate in the triage ordering test.

## 1. What the owner asked for

The owner spends a lot of time rereading transcripts to catch up. They asked for
a first-class view of each session, on the web and on the desktop, that shows
its major decisions, events, blockers, milestones and progress at a glance.

Nothing in the tree does this. Today's parts are:

- **The live rail.** `session_view/attention` lifts rows by record type. Its
  Insights group holds failed steps, failed turns, sub-agent results, peer
  messages and the finds an agent raised. On the desktop (`LiftRule`) the group
  holds finds only.
- **The timeline.** `session_view/timeline` cuts records into cards with facts
  and no model text. It is drawn in the web inbox's threads and nowhere on the
  desktop.
- **The brief** (`client/session_brief`) reports recent steps and the last
  message. **The glance** (`client/glance`) is one line about what a strand is
  doing now.

None of them reads what the records say. A decision stated in a successful
answer is in no row. The test set built for insight triage shows the gap: its
240 rows, from 30 of the owner's sessions, were 152 failures and 88 sub-agent
results. No order of those rows can show a decision, so ranking them cannot
deliver what the owner asked for.

## 2. Evidence: the 2026-11-30 trial

Five recorded sessions about public repositories were copied, masked for
secret-shaped strings, emails and host names, and sent to the model that the
`codex` profile routes for `summarize`. Security work and private repositories
were left out. One Fable agent listed the facts an owner must know for each
scored session without seeing any output. Another Fable agent scored the
versions without being told how each was made. Their layouts differed, so it
could tell the two families apart.

**Version 1** had the model edit a list of items in place, and Jev ranked them.
On the first three sessions it fully covered 10 of 28 must-know facts. An update
replaced an item's earlier details, which erased facts.

**Version 2** saved facts that were never edited, recorded each change as a
link, and wrote a final brief from the facts and the owner's own messages. It
was tuned on those three sessions. Its code was then frozen, its pass mark
written down, and it ran once on the other two sessions. The author had already
read version 1's items for those two, but not their references. The scores on
those two sessions were:

| Version | Must-know facts (23): full / partial / missed | Who decided, right (of 9) | Stale lines | End states right |
|---|---|---|---|---|
| v1 | 6 / 14 / 3 | 4 | 5 | 0 of 2 |
| v1, filled to the length of v2 with Jev | 7 / 13 / 3 | 4 | 3 | 0 of 2 |
| **v2 without Jev** | **15 / 6 / 2** | **9** | **0** | **2 of 2** |
| v2 with a Jev-chosen reread and repair | 17 / 5 / 1 | 9 | 0 | 2 of 2 |

The pass mark was set for v2 with Jev. On the judge's scores that version met
it. On the author's check below, it did not: the mark required no false lines,
and its brief contained one.

What the trial does and does not show:

- **It is small.** There were two test sessions, one run of each version, one
  model judge, and references written by a model. The owner has not marked the
  output. Section 10 sets the test that has to pass before any of this is on by
  default.
- **The judge missed errors.** An unblinded check of the riskiest lines found
  two misleading lines that the judge had marked correct. Both versions of v2
  said the owner asked for a fix "without changing other retries". The agent had
  put that limit in its own todo list. The version with Jev also said "required
  CI completed", from facts that its reread had added. That run was from before
  the rebase, and the merged head never ran in hosted CI. There may be others.
- **Reasons are weak.** v2 without Jev gave 6 of the 15 reasons in the
  references.
- **Jev did not earn its place in the reread and repair.** Its version fully
  covered two more facts, but both cite facts from the first pass that the two
  versions shared, and both were in its draft before the repair. That version
  also used 63% more summarizer input. This design leaves the reread out.

**A separate test of Jev on claims about the owner.** The "other retries" error
is the most serious kind, because the owner would take an agent's choice for
their own. Jev was asked whether an owner message says what a claim credits to
the owner.

- On whole brief lines it did not work. It scored both copies of the error low
  (0.33 and 0.35), and also scored correct lines low when they joined what the
  owner asked for to what the agent chose. This matches the documented advice to
  ask one question per judgement
  ([jev-in-the-harness.md](jev-in-the-harness.md), section 1).
- On single claims, each read with the one message it cites, it separated them
  completely. With the agent's preceding message as context, 16 true claims
  scored at least 0.74 and 12 false ones at most 0.55. Flagging scores below
  0.70 caught all 12 and no true claim. The test cost about $0.001.
- The author wrote and labelled those 28 claims, so the result shows that the
  question works, not how well it will work on real ones. Most of the 12 false
  claims name something the message does not mention at all. Few are the harder
  kind, a limit added to a real request. The test also gave Jev the agent
  message just before the owner's, not a record the model picked. Slice 4 tests
  claims the pipeline produces.

## 3. The decisions

1. **Facts are append-only.** A fact's words are never edited. A change is a new
   fact with a link to the old one. Code works out the current state from the
   links. A model never rewrites the record.
2. **A claim about a person is its own record.** It says one thing that one
   person asked for, chose, approved, limited, ruled out or corrected. It names
   the message and quotes words that the person sent, not words the harness
   added. Answers to asks are built by code from the stored answer. No other
   model-written text may say what a person decided. A record's own words may,
   shown as a quote with who wrote it.
3. **Code checks what code can check:** that the cited records exist, that the
   quote is in the cited record, who sent a message, how many responses failed,
   and exit codes. No model writes a count.
4. **A brief is a view of the facts.** Every line cites them. The brief request
   gets no messages from people and no claims. Code builds the cards for what
   people said.
5. **Both apps read the same stored result.** The daemon makes it once. Neither
   app runs a model or works out state for itself.
6. **`summarize` only, with no fallback.** Reading a page never starts a
   request.
7. **Jev checks claims about people, and can do nothing else in the first
   version.** It can add a "check this" mark. It cannot write, remove, hide,
   reorder or close anything. The view is complete without it.

## 4. How it works

```mermaid
flowchart LR
  R[Records of main] --> C[Cut and render: code]
  C -->|one part| X[Extract: summarize model]
  X --> V[Validate: code]
  V --> F[(Facts, claims, cursor, spend)]
  F --> S[Work out state: code]
  S --> B[Write brief: summarize model]
  B --> K[Check lines: code]
  F -->|claims, by code| O
  F -.->|opt-in, single claims| J[Jev]
  K --> O[(View)]
  J -.->|check this| O
  O --> W[Web: Insights tab]
  O --> D[Desktop: Insights tab]
```

### 4.1 Cut and render

A pure module, `session_view/insight`, walks the `main` strand's parent links
from its leaf, as `session_view/timeline` does, so records on an abandoned
branch are never read. It renders each record with a short id that is used only
inside that request, the time, and a label for who wrote it.

- **The label comes from the stored `Origin` and not from the text.** `Origin`
  is a human principal, a peer session, a strand, an outside trigger, or absent.
  Hooks, schedules, notices and old histories all have no origin, so they share
  the label "harness or unknown". Only a human origin can support a claim.
- **A human origin does not mean a person typed all of it,** so each message is
  reduced to the part that the person sent. One pure function does this, and
  both the rendering and the quote check use it:
  - *An answer to an ask* holds the agent's question and the label of the chosen
    option (`core/attention_answer`). It gives the model no text that can
    support a claim. Code makes its row from the stored ask record: the
    question, the answer, and who answered. There is no row without that record,
    or when the answer message is not on the current lineage. The record belongs
    to the whole session, so a rewind does not remove it.
  - *A skill command* is stored as the command, its arguments and the whole
    skill document (`host/skill`, `expand`). Only the text before the first
    "Skill instructions from" line counts. The cut can only remove words.
    Someone who types that line loses the text after it.
  - *Blocks and fixed texts.* Each stored text block is reduced on its own, and
    the results are joined afterwards. The two block shapes the ACP bridge adds
    (`Attached <uri>:` and a blank line, and `Referenced resource <name>:
    <uri>`, from `tui/acp/schema`) are the editor's material and not the
    person's words. They still render, after the typed words and labelled as
    attached material, but never support a claim. The web sends two fixed texts
    under a person's name: `thread_send.retry_prompt`, which counts as a
    "continue" after a failed response, and the prompt that
    `review_outbox_rule.compose` builds. The review prompt is recognised only by
    its exact first line, alone or with ` Verdict: ` and one of the three verdict
    words, followed by nothing or by a blank line and one of the two section
    headings. What follows the first line is the owner's own file comments and
    notes on closed finds. It is shown, marked as not claimable, and never
    supports a claim, because nothing stored separates those words from the
    web's headings. The same sentence with other words around it is the
    person's, and keeps its claim. A person who types the exact first line, a
    blank line and a heading cannot be told from the web; their words stay
    visible and unclaimable, and telling them apart needs a stored mark on the
    message, which nothing stores. `session_view` holds the wording as
    constants, and a test in `web_view` composes every staged shape and fails
    when either side changes. **Known gap:** a queued answer to an ask whose first line
    was edited (the gateway returns the queued text for editing) loses the one
    line that marks it as an answer, and nothing else stored marks it, so the
    agent's question can read as the person's. Closing it needs a stored mark
    on the queued entry.
  - *Anything else* counts in full, and that has limits. Text pasted into a
    message, an editor's context in an ACP prompt, and a script's text in `loom
    run -p` or Harbor all arrive under the account that sent them. Nothing
    stored tells them apart. Rows therefore say "From your message" with the
    quote, and not "you typed".
- **Reasoning is never rendered.** Injected memory notes, skill text, file
  contents and the routine notices that repeat standing configuration are left
  out. Those are the texts that begin `[loom] scheduled heartbeat`, `[loom] idle
  heartbeat:` and `[loom] triggered project rule`
  (`record.routine_notices`; a test in `client` builds each producer's notice
  and holds it to the list). Any other `[loom] ` text is kept as harness text. The agent's answers, its own notes, its
  todo changes, its asks, sub-agent reports and advisor messages are kept nearly
  whole. Tool results are clipped, and errors less so.
- **Repeated text is marked as old, in some records only.** The rule applies to
  an agent's own text, its notes, sub-agent reports and messages with no origin.
  There, a paragraph or list item of 40 characters or more that also appears in
  an earlier record of those kinds on the lineage is replaced by "[repeated from
  record N]", or by that record's time when it is in an earlier part. The
  comparison uses the masked text with its whitespace normalized. Sub-agent
  reports and notes arrive as tool results, so the rule knows them by the tool
  that returned them. A failed `agent_wait` or `agent_notes` is an ordinary
  failed result and is never repeatable. For an agent record the rule applies to
  its prose only, and its call lines and failed-response lines are always shown
  whole. **It never applies to any other tool result**, where the
  same error after a claimed fix is a new failure, **or to the part of a message
  that a person sent**. Code rebuilds the set of earlier paragraphs, as hashes,
  by walking the lineage when the session opens, and does not store it. In the
  trial, a sub-agent's old note came back in a later report and made a fixed
  fault look open. A copy whose words were changed is not caught, so the prompt
  also says that a note can be older than the record that carries it.
- **Secret-shaped strings, email addresses and private host names are masked**
  before the prompt is built. Masking reduces the exposure and does not remove
  it. Section 7 says what still leaves the machine. A word that names a
  credential takes its value with it, and where the value ends depends on where
  the word stands. A *hard* word (password, passwd, passphrase, secret,
  `api_key`, `access_key`, `private_key`, `client_secret`, `encryption_key`,
  `signing_key` and the like) always masks its value unless the value is a
  declared type; `PRIMARY_KEY`, `FOREIGN_KEY` and `map_key` are not credentials.
  A *soft* word (token, auth) keeps a number or an identifier. A quoted value
  ends at its closing quote on the same line, escaped or not. On a line that
  starts with the key, as in an environment file, an unquoted value runs to
  white space. Elsewhere on a shell line it also ends at `;`, `&` and `|`. An
  `Authorization`, `Proxy-Authorization` or cookie header masks to the line end.
  `--password X`, `-u`, `--user`, `-pSECRET` for the MySQL clients and `Bearer
  X` are read by flag rules, and a `--no-` flag and `--password-stdin` take no
  value. `-p SECRET` with a space is read for `sshpass` and for the `login` of
  `docker`, `podman`, `helm`, `oras`, `buildah` and `skopeo`, and nowhere else,
  so `mkdir -p` and `-p 8080:80` stay. URL userinfo ends at the first `/`, `?`
  or `#`. A key whose value is on the next, deeper line, and a `|` or `>` block
  scalar, are masked as a block. `==`, `!=`, `<=`, `>=` and `=~` compare and
  never open a value. A name ending `_env`, `_file`, `_name`, `_path` or `_var`
  says where a secret is kept and does not hold one, so its value is kept unless
  it is secret-shaped (`api_key_env = "JEV_API_KEY"`, the form `loom.toml` uses).
  `type Password = String` is a type and stays. Other classes:
  - *Elements and indexed keys.* `<password>x</password>` keeps its tags and
    masks its text, and `environ["DB_PASSWORD"] = "x"` is read through the
    closing bracket.
  - *Tables, objects and lists after a hard key.* The strings are masked and the
    shape is kept: `{ value = "[secret]" }`. A structure that holds a `command`
    is a program to run, and its strings are kept unless one is secret-shaped.
  - *netrc.* The word after `password` is masked when `machine` came before it
    on the line or in the same entry (lines up to a blank line).
  - *Wallet seeds.* After a label (seed phrase, seed words, mnemonic, recovery
    phrase, cipher seed, aezeed, backup phrase, wallet seed) and a `:` or `=`,
    or alone on its line, the rest of the line and the lines up to the next blank
    line are masked. The lines between `BEGIN ... SEED` and `END ... SEED` banners
    (what `lncli create` prints) are masked. A single number after a label
    (`mnemonic: 42`) is kept, and prose that only holds the word "seed" is kept.
    A line of exactly 12, 15, 18, 21 or 24 words of three to eight lowercase
    ASCII letters, with nothing else but list numbers, is masked even with no
    label. That also catches any such line of plain English with no capital and
    no punctuation, which is rare in prose and may be over-masked.
  - *Sentences.* After a hard word, `is`, `was`, `of`, `set to`, `changed to`
    and `is now` lead to one token, which is masked when it holds a digit or a
    symbol or is quoted: "the password is hunter2xyz." The words "the password is
    wrong" and "the secret is safe" stay.

  Every pass is linear in the text. **Shapes left out, in plain words:**
  - A URL password that holds `/`, `?` or `#`: the userinfo ends there and the
    rest shows.
  - `-p VALUE` with a space for any command not named above.
  - A lower-case `pwd` is masked and an upper-case `PWD` is not.
  - A quoted value over 8,192 characters is masked to that limit and the rest of
    the line shows.
  - A secret of an unknown shape that sits in a word with no credential word
    near it, unless it is a long run with digits or has a known prefix.
  - A password in a sentence that is not introduced by one of the words above, or
    one that is only letters (`the password is hunter`).
  - A structure that spans blank lines, or whose inner lines are not indented,
    when a cut falls inside it (see below), and a structure over 8,192 characters.
  - A netrc entry whose `machine` line is separated from `password` by a blank
    line, and one with `password` quoted or in a form other than `password X`.
  - A mnemonic that is not on its own line, not labelled, or not 12, 15, 18, 21
    or 24 lowercase words; a seed list that holds a blank line; a hyphenated or
    capitalised phrase.
  - A tail can start inside a bracketed list whose items have no indentation,
    when the key that names the list is above the cut: the items show.
  - A long text with many unclosed quotes can take seconds to mask, since each
    unclosed quote is searched for its closing mark up to the search limit.
  - Masking can remove evidence. A hard word matches inside a longer word, so
    `password_reset_test: FAILED`, `invalid credentials: user not found` and
    `secretName: db-creds` lose their values. A seed label hides the lines after
    it up to a blank line, and the word `machine` can start a netrc entry that
    masks a later `password`. Section 10 should measure how often masking
    removes a fact that a brief needs.
  - Docker's `ENV NAME value`, where a space is the separator, is not masked.
  - `let secret = secrets.resolve(entries)` has its value masked although it is
    only a call: a hard word's value is masked whatever it looks like.
  - A key that is split across a name: `pass` and `word` in different tokens.
  - Anything that Loom holds and could name exactly (its own secrets). Slice 2
    will remove their exact values, and `mask.Policy` is built with
    `with_hosts` and `with_home` so that a field for them can be added without
    breaking a caller.

  **Long texts are cut before they are masked.** Masking costs about 5 ms for
  each KB, so a text over 96 KiB is masked as a head and a tail. The passes that
  span lines read all of the text first (key blocks, seed banners, seed lists
  and netrc entries), because they can span any cut. Only the token pass reads
  the head and the tail alone. The
  head ends at a line boundary (at a space when it has one long line, and
  before the run of credential characters at its end when it has no space, so
  a key is never shown cut short; with nothing left only the marker is shown)
  and is masked as a text that ends at the cut: a
  quoted value that reaches the cut is masked to it, since its closing quote
  may be in the part left out. The tail starts at the first line that is not
  blank and not indented, so no block scalar or deeper value can continue into
  it. A marker (`[… N bytes left out …]`) says how much was left out. A
  text with no such line near its end shows only its head. The failure
  summary at the end of a test run is lost then: that is the cost. The head and
  tail are each at least what the clip keeps plus 16 KiB. A claim that quotes
  the marker is refused like one that spans the clip marker, so a quote is only
  matched against text that was rendered.

A part holds at most 13,000 characters and closes early at a person's message
once it holds 6,000. These are the trial's values.

### 4.2 Extract

For each part, one request carries the rendered records and earlier facts that
are still current: the newest 60 blockers and caveats, then the newest 15 of the
rest. A link can only point to a fact the request showed, so an older open fact
could stay open after it was fixed. Once a fact is no longer shown to the model,
the view marks it "not rechecked since" with the time. The answer holds two
lists.

**Facts.** Each has:

- a `kind`: `decision`, `milestone`, `blocker`, `event`, `progress` or `caveat`;
- `text` of at most 320 characters, with its limits inside it;
- an optional `why` of at most 320 characters, only when a record states the
  reason;
- `basis`: `result` when a tool result shows it, or `claim` when an agent says
  it;
- one to four cited records, and a quote of 8 to 160 characters copied from one
  of them;
- links to earlier facts: `resolves`, `replaces` or `corrects`.

A decision here is one the agent made. A fact may not say what a person asked
for, chose, approved or limited. That belongs in a claim. `caveat` covers what
was not tested, weak evidence, an accepted risk, an unexplained failure, or a
question left for a person. Missing caveats were version 1's main fault.

**Claims about people.** Each has:

- an `act`: `asked`, `chose`, `approved`, `limited`, `ruled_out` or `corrected`;
- `text` of at most 160 characters, saying one thing and naming nothing the
  agent did;
- the message it cites, and a quote of at most 160 characters copied from that
  message;
- `accepts`, only when the message accepts something the agent proposed ("do 1
  and 2"). It quotes the proposal, which has to be in the nearest agent message
  before it on the lineage. The model does not choose which record.

This is a change from version 2, which stored a decision with a `by` field and
let the brief reword it. That is how the "other retries" error got through.

### 4.3 Validate

Code applies these rules, and nothing that fails one is stored:

- every cited record is in this part;
- the quote, with whitespace normalized, is in a cited record. When it is in
  exactly one other record of the part, code adds that record to the citation.
  Otherwise the fact or claim is dropped and counted;
- a claim's message has a human origin, and its quote is in the part that
  section 4.1 keeps. The daemon records which principal sent it, and the model
  does not choose. A quote that holds the clip marker is refused, since part of
  it was never typed. The one repair for a claim, when the quote is in no cited
  message, moves it only to another message of the same principal, with the
  minimum quote length checked against that message; otherwise the claim is
  dropped and counted;
- an `accepts` quote is in the nearest agent message before the claim's message;
- **no model-written text says what a person decided.** The check trips on text
  with a person word. A *strong* word trips it alone: owner (unless a technical
  word such as lock, file or process stands right beside it, which makes it weak),
  you and its forms,
  the name of every principal in the session (matched as a whole word sequence,
  so one common word of a longer name does not trip it, and a one-word name
  needs two characters), and every principal id. The daemon lets whoever makes
  a principal choose any ASCII identifier of 1 to 128 bytes, and a display name
  is free text, so either can be an ordinary word. Both match only as a whole
  word sequence ("alice" does not match "malice"), and a name or id that is a
  common word still trips wherever the word appears, which is a known
  over-catch. A *weak* word (user, human,
  operator, person, people, maintainer, reviewer) trips it only beside a
  decision word. The decision words cover asked, wanted, told, chose, decided,
  approved, authorized, allowed, required, limited, ruled out, directed,
  requested, confirmed, accepted, agreed, rejected, picked, preferred, said,
  signed off, instructed, granted, permitted, insisted, consent, go-ahead and
  their other forms and nouns. Words are split on Unicode punctuation and space
  blocks, and zero-width and other format characters are ignored, so they can
  neither split nor join a word. It covers a fact's text and its `why`. It is
  broad on purpose, because a narrower word order would miss "the merge was
  approved by the owner". **Passive wording with no person in it ("the merge was
  approved") is not caught.** Section 10 measures what that costs. What happens next depends on the kind of
  fact:
  - *A blocker or caveat is kept, but its text and `why` are not.* Otherwise
    "blocked pending the owner's approval" would disappear, and an agent that
    asked in plain text is not in "Needs you" either. Code shows the fact's
    quote as an open row (section 4.5), labelled with who wrote the cited
    record, as in "The agent wrote: …". These facts keep their links and states,
    but a brief request never includes them.
  - *Any other fact is dropped and counted.* A person's decision belongs in a
    claim.

  On the trial's version 2 facts, a similar list tripped on 23 of 240. Most were
  owner decisions, which now belong in claims. About five were not, and those
  included blockers. It also tripped on 13 of 69 brief lines, which the check
  would leave out. Those lines are the reason section 10 compares coverage with
  version 2. It also catches harmless text, such as "the page the user
  requested". Section 10 counts both kinds of error;
- a fact's `basis` is `result` only when it cites a tool result of a built-in
  tool on a short allowlist, and its quote is in that result. Otherwise code
  changes the basis to `claim`, whatever the model said. The allowlist is the
  tools whose output the harness produces and that cannot carry an agent's or a
  peer's words: `bash`, `grep`, `fs_read`, `fs_edit`, `fs_write`, `job_poll` and
  `working_directory`. `code_mode` is not on it, because a program can return
  an agent's words, and neither is any extension, MCP, `agent_*`, `ask` or
  `blob` tool. The stored result carries only a tool's name. The boot-time
  registry refuses an extension that takes the name of an active built-in, so a
  name on the list means the built-in, except where an operator deactivated that
  built-in and an extension took its name, which the record cannot tell apart.
  **Limit:** `bash`, `grep`, `fs_read` and `job_poll` can print a file an agent wrote,
  so a `result` basis shows that the words were in the output and not who wrote
  them;
- a link points to a fact that the request showed, and cannot point forward.

All quotes are compared with the masked and clipped text that the request
carried. In the trial 9 of 193 first-pass facts on the test sessions (4.7%) had
a quote that did not match its record. Version 2 kept them, and this design
drops them. The test in section 10 therefore has to measure what that loses.

A quote that matches proves that the record exists and holds those words. It
does not prove that the claim is right, or that the person wrote the words
themselves. In the trial, an early draft took the author of a pasted
announcement for the owner. So every claim is drawn with its quote beside it.

An answer that is not valid JSON in the expected shape is asked for once more.
A second failure is stored as a gap over that part's records, which the view
shows. It is never shown as "nothing happened".

An answer that hit the output limit is not asked again as it was, because the
same part would be cut again. A part of several records is asked about again
with half as many records, and again with half of those, until an answer is
kept; only a part of one record that is still cut off becomes a gap. The cap is
held by the machine and not stored, so a restart may repeat the halving. Each
gap stores why it was made, `cut_off` or `unreadable`, and a gap stored before
reasons has none. The card says so in words: the records "were not summarized",
the model's answer "was cut off" or "could not be read", and "The transcript is
unchanged", because a gap says nothing about the transcript, only that no
summary was written for it.

### 4.4 Work out the state

State is a pure function of the facts in their order on the current lineage. A
fact is current unless a later fact that is on the lineage links to it, and the
latest link decides. A fact whose records are not all on the current lineage
takes no part, and neither do its links. A rewind therefore brings back the
earlier state without deleting anything.

Two kinds of fact need care:

- **Links are model output.** A wrong `resolves` could hide a live problem, so a
  link moves a blocker or caveat to "Settled" only when the newer fact's basis
  is `result`. When it is `claim`, the fact stays open and its row says "The
  agent says this is settled", with the newer fact beside it. Settled rows keep
  both facts and their sources, one press away. `replaces` and `corrects` have
  the same effect on state. The view words them differently. For a blocker or
  caveat, both follow the same basis rule. **A corrected settlement reopens it.** When any
  fact on the lineage, whatever its basis, `corrects` the fact that settled a
  blocker or caveat, the blocker or caveat is open again, under its own
  standing and words ("settled by f2, and that was later corrected by f3"),
  never "which no tool result shows". Only `corrects` does this and not
  `replaces`. A later correction of that correction does not close it again.
  Only a new direct link to the blocker, from a fact nobody corrected, closes it
  by the rule above. It is worked out from the links in one pass that does not
  depend on the order facts arrive in. Nothing in this design closes an
  approval, an ask or a stuck strand. Those are registers, and they close when a
  person or the harness closes them.
- **The harness counts failed responses.** It counts the assistant messages on
  the lineage that stopped with an error, and the times a person sent only
  "continue" or a like word straight after one. In the trial these counts
  matched the stored records exactly (69 and 86 failed responses) for the two
  test sessions. No model had reported one of these stalls unprompted in the
  scored sessions.

### 4.5 Write the brief

A brief request carries the facts with their states and nothing else. It gets
no claims and no messages from people, because those are how "without changing
other retries" got into a line about the owner. Version 2 did give the brief the
owner's messages, and got the person who decided right for 9 of 9 facts. The
claims have to do as well without that, and section 10 tests it. The brief
returns five lists of lines:

1. **Where it stands**, at most three lines;
2. **The agent's decisions**, with reasons;
3. **Results**, with their evidence and limits;
4. **Open or untested**. A question left for a person is worded as the question;
5. **What changed**: claims corrected or withdrawn, problems found and fixed,
   and changes of direction.

Code checks every line and leaves out, and counts, any line that fails:

- it has at most 400 characters and cites 1 to 12 stored facts, and every id
  exists;
- a line in "Open or untested" cites at least one fact that is still open;
- it passes the check on what a person decided (section 4.3). A line that trips
  the check is left out **even when it cites a source**. Any open blocker or
  caveat that no remaining line **in "Open or untested"** cites is then listed
  by code there. A citation in another section does not count, because "found
  and fixed" under "What changed" may rest only on the agent's word. The row is
  in its own words or, when its text was withheld, by its quote and its author.
  The author is found in the words the record's author wrote first, so a quote
  that is in both a person's message and a file attached to it is the person's;
  a quote found only in the attached material is "Material attached to a
  message says". The line limit
  does not apply to these rows, so neither a dropped nor a cut line can hide an
  open problem.

What a person said is built by code from the claims and the stored ask answers,
newest first, with no limit a model can set. Whether a person has to act comes
from the registers, in "Needs you", and not from a line.

Two rules from the trial are in both prompts. **A missing fact is not
evidence**: a fact or a line may not say that something was not tested, recorded
or approved unless a source says so. The source is a record when saving facts,
and a fact when writing the brief. **A result names what it ran on**: a check on
one commit may not be worded as if it covered a later one.

The brief has at most 14 lines for a short session and 32 for a long one
(version 2's limits, 11 plus one per 25 records). The line whose absence would
mislead most comes first in each section, so a cut comes from the end. If no
usable brief comes back, the previous one stays, with its age. With none yet,
the view shows the facts grouped by kind.

### 4.6 When it runs, and what it costs

`client/session_insight` is one state machine per resident session, built on
`weft/state_machine`, with pacing as a pure function in its own module, as
`client/blocksummary` has `blocksummarybook`. (`client/insight/*` is the code
for insight triage's slice 0 and its offline test. It has no production caller,
and section 11 removes it.)

- **Extraction** runs when a part is full. It also runs on a shorter last part,
  once the session has been idle for 60 seconds with at least 1,500 characters
  waiting. In the trial each request carried about 3,500 tokens of instructions
  and up to 45 earlier facts whatever its size. This design shows up to 75,
  which can add about 3,000 tokens, so many small parts cost far more than a few
  full ones. The writer's commit hints can be lost, so a settled operation and a
  session open both compare the stored part ends with the lineage.
- **Coverage is the ends of the stored parts, not one sequence number.**
  Navigation can go to any existing entry, including one on an abandoned
  branch, so "read up to sequence 900" would skip unread records. The cell holds
  the entry ids where each stored part ended, and a part that could not be read
  ends its part too. Parts are extracted in order along one lineage, so a part's
  end covers it and every ancestor. On the current lineage, coverage reaches the
  newest record that is the end of a stored part, and everything after it is
  unread. Nothing is skipped. A rewind into the middle of a stored part reads at
  most that part's records again, which can repeat a fact; there is no separate
  rewind rule. The list is bounded (256 ends, from the token budget), and at the
  bound extraction stops and says so, because an end is never dropped. Facts off
  the lineage stay stored and still count towards the limits in section 5.
- **The brief** is rewritten when the session has been idle for 60 seconds and
  has new facts. A session that keeps running also gets one when it has at least
  10 newer facts and it is 60 minutes since the last brief, or since the first
  fact when there is none. Without this rule, a session that runs for hours
  would have no brief when it is most needed. Any two briefs are at least 30
  minutes apart. Section 4.5 sets no cap on how many facts a brief request
  carries, so slice 2 has to set one and measure it. Between briefs, code still
  updates the state from links and the harness's counts. A brief line whose
  facts' state has changed since it was written is marked "changed since".
  **Correction (2026-12-21):** the running-session refresh is 15 minutes and
  the least gap between briefs is 10 minutes (`session_insight/book.default_pace`).
  An hour left an agent that runs for hours with an old brief, and a brief
  costs about a third of a cent on a summarize model (the median of the first
  38 briefs).
- **One request at a time per session, and two per daemon.** Extraction comes
  before briefs. A failed request backs off. **Correction (2026-12-01, 135, section 9):** a rejected request (429 and other 4xx, or a local refusal) is charged nothing and retries after 1, 5, then 30 minutes; a server or connection failure after the request started is charged as spent and retries after 1 minute, 5 minutes, then every 6 hours; a terminal error shows a clear status and retries every 6 hours, at each session open and at once on "Try again"; the machine never stops for good (135, decision 3), and after a run of failures that has lasted seven full days and has failed on seven separate days it tries once a day. Recovery of an unsettled reservation runs whenever the machine starts, not only at session open.

Version 2 without Jev used 173,000 input tokens for a one-day session with 792
rendered records, and 244,000 for a two-week session with 926. Output was 11,000
and 16,000 tokens. Each wrote its brief once. A brief can cost up to about
12,000 input tokens for the longer session. The running daemon will cost more
than the trial, because it also extracts short last parts and rewrites briefs.

**One budget covers every attempt.** It counts input and output tokens,
including the second request for bad JSON, the machine's own retries, and
"Catch up now". Before each attempt, the machine reserves the most it can use:
its input, plus its output cap. The reservation goes in the session's own store
first, so a crash cannot reset it. **Correction (2026-12-01, 135, section 9):** a crash can only overcount where the request sends an output cap that the provider enforces. A Codex subscription request sends none (`internal/responses_request.gleam:162`), so its reservation uses the catalogue entry's configured `max_output_tokens`, which is an estimate, and a crash can undercount if a real answer was longer. The status says the budget is an estimate for such a target, which is allowed.
Afterwards it is replaced by the reported usage, or kept if none was reported. A
request that would not fit is not sent. The request must run one attempt at a
time and report each one, because a chain the machine cannot see cannot be
bounded. **Correction (2026-12-01,
[135](../../protocol-change/135-session-insights.md), section 10):** the code
shows that the gateway does not allow it through a role. `ForRole` walks the
chain inside the gateway and returns one terminal event with the combined
accounting (`provider/gateway.gleam`, `attempt` and `continue_terminal`), and a
chain's length is not visible to the caller. So slice 2 pins one entry
(`ForResolved`) as `blocksummary.route` does, and the later entries of the
`summarize` chain are never used for insights. Each request also writes its usage
row with `auxiliary.record_request`, under `insight_extract` or
`insight_brief`.

A session starts with 600,000 tokens: 450,000 for extraction and 150,000 for
briefs. These are first values for slice 2 to replace. At about 12,000 input
tokens each, and an output cap on top, the briefs' share covers about ten hours
of continuous running. When **either** share runs out, the status is `budget`,
and the view must not present old state as current:

- "Where it stands" is renamed "Where it stood on" with the date it covers, and
  the header says how many newer records it does not cover, and, when only the
  briefs' share ran out, how many newer facts are not in the summary;
- the owner can add another 600,000 tokens from that header, with the estimate
  shown first. It is split in the same
  proportions. Extraction then continues from where it stopped, in order. It
  does not skip ahead, because a fact cannot settle one that was never read.

### 4.7 Cards, and what is new

Both apps draw cards. A pure function in `session_view/insight` builds them from
the stored view, and the daemon sends them, so the apps cannot group or count
differently. Cards are not stored. **A saved fact is not a card just because it
exists.** In the trial, the brief scored well. A long session saves about 100
facts, and a card for each would bring back the noise. A card is one of:

| Card | Built from | Group |
|---|---|---|
| A brief line | a line of section 4.5 and the facts it cites | "Where it stands", "Results and caveats", "The agent's choices" or "Corrections and changes" |
| An open row | an open blocker or caveat that no line in "Open or untested" cites (section 4.5) | "Results and caveats", or "May be waiting on you" (below) |
| A claim or an ask answer | section 4.2, or the stored ask record | "From your messages", or "From <name>'s messages" when another person sent it |
| A gap | a part that was not summarized (section 4.3) | "Counted by Loom" |
| A count | section 4.4 | "Counted by Loom" |

- **Groups are drawn in this order:** "May be waiting on you", "Where it
  stands", "Results and caveats", "The agent's choices", "Corrections and
  changes", "From your messages" (then other people's), and "Counted by Loom".
  Empty groups are left out. Results come before the open lines and open
  rows in "Results and caveats", so a result and its limits are read together.
  Every other group keeps the brief's order, and claims and answers are newest
  first. **Correction:** when two principals are drawn under one name, their
  groups are told apart by a number, "(1 of 2)", never by an id shown as a
  name. The name never decides who the reader is, and a withheld row's author is
  a name for display that an app must never draw as "you". A claim and an agent's choice are always separate cards in separate
  groups.
- **"May be waiting on you"** holds an open blocker or caveat whose text was
  withheld by the check in section 4.3. Caveats are included because section 4.2
  saves a question left for a person as one. The card shows only the record's
  quote, labelled with who wrote it. That check finds words about a person's
  decision. It does not prove that anything is waiting, so the label says "may".
  Only a register may say "Needs you".
- **A card's kind** is the kind its cited facts share, such as "Milestone". When
  they differ, or when that kind is blocker or caveat outside "Open or
  untested", it is the name of the line's section, as "Status", "Decision by the
  agent", "Result" or "Change". A line from "Open or untested" is "Blocker" when
  it cites an open blocker, and "Caveat" while it cites any other open fact.
  **Correction, from building `insight/card`:** a line there whose facts have
  all closed since it was written is "Settled". It stays visible, and it is
  neither called a blocker or a caveat nor counted as an open problem, so the
  card and the state agree. Nothing else is called a
  blocker or a caveat, because the card would look open. A claim's kind is its
  act, as "Asked" or "Limited", and an answer's is "Answered". Neither says "You
  decided", because that would claim more than the quote shows. A gap says
  "Not summarized".
- **A card's position** is the store sequence of the newest record its facts
  cite, and its time is that record's time. **Correction, from the review of
  `insight/card`:** a fact's position is the newest record among its own cites,
  the cites of every fact on the lineage that links to it directly (whatever the
  link's kind and basis, a settler that a later fact replaced included), and the
  cites of every fact that has a `corrects` link to one of those. These are the
  only facts that a fact's standing reads, and all of them count, not only the
  latest, so while a lineage grows a position only stays or rises. A card whose
  words changed because of a newer fact is new, since the fact that changed them
  cites records newer than every earlier part. A line takes the newest position
  among the facts it cites by the same rule. A claim or answer uses its
  message.
  A gap's position is its last record, so it is new until
  a person marks past it. A count has no position and is never new.
- **`covers_to` is what the cards cover:** the brief's own stored point (entry
  id, sequence and time) at the time it was written. If that entry is not on the
  current lineage, `covers_to` is absent until the next brief. With no brief yet, `covers_to` is absent, and the
  open rows, claims, answers and gaps are drawn as cards above a fold of the
  saved facts grouped by kind. No mark can be made yet. Otherwise it would hide
  the first brief, because all of its lines come from earlier records. Once
  there is a brief, a view can hold open rows, claims and answers from after it.
  The newer facts that no card shows are listed in a fold, "Newer, not in the
  summary yet", with their number. They are not counted as new. **Correction:**
  these are the facts whose number is above the brief's and that have no row;
  with no brief, every fact that has no row.

**New** means that a card is beyond the reader's mark. A mark is a store
sequence and a brief number for one principal and one session, on one lineage
(135, section 8). With no mark, the app says
"Not marked by you yet" and shows no "new" count. This is about
the reader's press of "Mark caught up" and not about how far the summaries
reach, which "at least N newer records" says.

- **Only a press of "Mark caught up" moves a mark.** Opening the view, pressing
  a card or letting time pass does not.
- **A press can cover only what was delivered.** A reply carries `mark_to`,
  equal to its `covers_to`, only when it holds every new card for that session.
  (135, section 8, states the rule exactly: a covered point, the last page, and
  every at-risk card delivered.)
  It is absent when there is no brief, or when a new card was left out to fit a
  row, or is on a page not read yet. This is
  the one rule that decides whether a session can be marked, and the apps work
  out nothing else. A press sends the `mark_to` from the same reply as the cards
  on screen, never one from a later refresh. The daemon stores the lower of that
  value and the current `covers_to`, and never moves a mark back. A card that
  arrived after the page was drawn therefore stays new. **Correction (135, section 8):** a brief line built from older
  records can enter a rewritten brief without being new, which would hide a card
  that was never sent. Each brief has a number, and each fact it cites has `since`, the number of the brief where its unbroken run in consecutive briefs began (a fact cited by any line of the previous brief keeps its `since`; any other gets the new number). A mark stores the brief number it covers. A line is new when its newest cited record is above the mark's sequence, or when any fact it cites has a `since` above the mark's brief number. A reworded line about facts the reader already saw is not new. The reply's `mark_to` is the pair of the covered sequence and brief number.
- **After a rewind,** cards from records off the lineage go. **Correction (135,
  section 3):** a mark applies only to the lineage it was made on. A counter
  beside the generation moves when the leaf goes to an entry that is not a
  descendant of the last one, and a mark made at another counter does not apply.
  Without it, a return to an older branch could hide cards the reader was never
  sent, because sequences are comparable across branches. After a rewind every
  reader is told the session is not marked until the next press.
- **A mark changes no state.** An open problem stays open, and a card that is no
  longer new moves to the fold "Before you last caught up". Open problems stay
  in their groups.

## 5. Where it is stored

| What | Where | Why |
|---|---|---|
| Facts and claims: `insight/fact/<n>`, `insight/claim/<n>`, with `<n>` zero-padded | the session's store, reserved cells | They go with the session and its history. Register keys sort as strings. |
| Part ends and gaps: `insight/state` | the session's store | One batch (`edit_reserved_facts`) writes a part's facts, its claims and its end, so a crash cannot store half a part or skip one. |
| Spend: `insight/spend` | the session's store | It is written before each attempt, in its own commit. **Correction (2026-12-01, 135, section 2):** the commits are the reservation, the usage row, and then one batch that stores the part and settles the spend together, so a part is never stored with its reservation left over. A crash between them can repeat a request, which the spend already counts: at the next machine start an unsettled reservation is charged in full. It cannot store a part twice. |
| The current brief: `insight/brief` | the session's store | It names the last fact it was written from, which gives its age. |
| A copy for saved sessions, complete, at most 10 MiB (typically 80 KB; 135, section 6) | the catalogue, a new table | The daemon never opens a saved session to answer a read ([122](../../protocol-change/122-attention-catalogue-summary.md)). The owner's main need is to read sessions that are not running. |
| Line marks (Useful, Noise, Wrong): principal, session, line, mark | the catalogue, a new table | They are evidence about the output and not part of the session's record. |
| Caught-up marks: principal, session, store sequence, time pressed | the catalogue, a new table | Both apps share them, and each person has their own. |

- `insight/` joins `reserved_fact_key` in `runtime/api`. The model's fact tools
  can neither read nor write it. Nothing in it is ever sent to the session's
  agents or to another session, so what the model wrote cannot return as an
  instruction. It is not under `client/`, so transcript captures do not carry
  it.
- **The copy holds** the brief, the claims and their quotes, the open facts, the
  harness's counts, coverage and status, with each record's sequence and time
  that a card needs. Each brief line also has its kind and position, because the
  facts it cites may not be in the copy. **Correction (135, section 6):** the
  copy is complete and is never trimmed: a trimmed copy could never be marked.
  Its worst case is 8.4 MB (1,000 open rows, 400 claims, 232 answers, each text
  clipped to 1,600 bytes), a typical long session is about 80 KB, and the hard
  limit is 10 MiB; past it the row says "too large: open the session" and sends
  no cards. Settled facts and
  older facts need the session to be open, and the tab says so. The copy is
  written with each brief, when coverage or a check changes, and when a session
  opens. Like 122's summary, it is written after the store commits, so it can be
  behind until the next write. It can always be rebuilt, and the session's store
  is the record.
- **Reading cells.** A session keeps at most 1,000 facts and 400 claims,
  including those off the lineage after a rewind. That is more than one metadata
  snapshot holds (1,024 cells), so code reads them in pages of at most 100
  (`KeyPage`). It cannot capture the whole prefix at once. At either limit
  extraction stops and says so. Nothing is evicted, because a removed fact could
  change another fact's state.
- **"Delete insights"** deletes the cells except `insight/spend`, and the copy,
  everyone's caught-up marks and the line marks. Otherwise an old mark would
  hide everything rebuilt later. Spend is kept, so deleting does not reset the
  budget. **Deleting a session** deletes its copy and marks, one statement per
  table, beside the others in the delete path. The cells go with its store.
  **Delete insights** is one transaction in the store (135, section 4) and works with the
  development flag off. **Moving one** carries the cells. The copy is rebuilt on the new host,
  but the line and caught-up marks do not travel, and the source daemon deletes its copy and
  marks when the move finishes (`finish_move`). The new daemon asks for approval again. **A
  fork command** makes a strand in the same session, so it needs no rule until
  strands other than `main` are covered.

## 6. The read

`sessions.insights` takes a session and returns the view, with an optional fact
cursor for older facts. It needs a new protocol change and a new catalogue
version. It takes the next free number of each when it lands:
[setup-wizard.md](setup-wizard.md) also proposes protocol change 135.
[protocol-change/135](../../protocol-change/135-session-insights.md) is the
proposal, and it fixes the exact wire shapes, limits and refusals; where it
differs from the sketch below, it wins. Its section 14 lists every difference.
The read returns:

```json
{"insights": {
  "status": "current|behind|working|off|budget|failed|not_read",
  "covers_to": {"seq": 7312, "at": 1790000000000},
  "newer_records": 14,
  "brief": {"at": 1790000000000, "through": "f114", "where": [], "agent_decisions": [],
            "results": [], "open": [], "changes": []},
  "answers": [{"ask": "ask-0123456789", "principal": "…", "name": "Alice",
               "question": "…", "answer": "…"}],
  "claims": [{"id": "c7", "principal": "…", "name": "Alice", "act": "approved",
              "text": "…", "message": "<entry id>", "quote": "…",
              "accepts": {"entry": "<entry id>", "quote": "…"},
              "check": "off|pending|clear|check_this|unavailable"}],
  "facts": [{"id": "f41", "kind": "caveat", "text": "…", "why": null,
             "basis": "result", "cites": ["<entry id>"], "state": "settled_by:f52",
             "rechecked_through": "<entry id>"}],
  "harness": {"failed_responses": 69, "continues_after_failure": 11},
  "gaps": [], "mark_to": 7312, "view": "b12-4410", "next": null,
  "caught_up": {"seq": 7204, "at": 1789990000000}, "older": null,
  "cards": [{"id": "b12.3", "group": "results_and_caveats", "kind": "milestone",
             "seq": 7290, "at": 1789999000000, "age": "new|before|unmarked",
             "source": "brief|fact|claim|answer|quote|gap|harness",
             "text": "…",
             "refs": ["f41"]}]}}
```

`cards` holds the groups of section 4.7 in drawing order. A card's `refs` name
the facts, claim or answer in the same reply, so a quote or check is written
once. Its `id` is the brief's number and the line's place in it, or the id of
its fact, claim or ask. Line marks use that id, so a mark on a brief line stays
with the brief that was marked.

**A reply is at most 60,000 encoded bytes,** the limit that 120 uses. A longer
view comes in pages: `next` continues it, and `view` names the version that
every page comes from. When that version has changed, the daemon refuses the
next page, and the app starts again. Cards come first, in drawing order, each
page with the facts, claims and answers its cards name. Then come older facts.
Only the last page has `mark_to`, and only when every new card at or below `covers_to` (by position, and by `since` for a brief line) was delivered (135, section 8).

- **Every string from a model, a tool or a person is untrusted.** The decoder
  wraps it in `Untrusted`, as `sessions.timeline` does. Both apps draw it as
  text and never as Markdown, a link, an attribute or a class.
- **`status` and `covers_to` say how fresh the view is.** When records came
  after the last covered one, the header says how many and how old the view is.
  A saved session is served from its copy, with the copy's age.
- **Who may read it:** the owner, and a member who may read the transcript. The
  sentences are about what the transcript says, so an observer sees the same
  view. When strands other than `main` are added, a fact is sent only to a
  reader who holds the strand grant
  ([072](../../protocol-change/072-strand-history-read.md)). The caught-up mark
  is the reader's own.
- **Opening a source.** `sessions.span` needs a timeline card's range, so it
  cannot open a record by its entry id. The new change therefore adds a read of
  one fact's or claim's sources, by its id. It returns the cited records as they
  were masked and clipped for the request, at most four plus the agent message
  a claim accepts, with their time and who wrote them. An id that is not in this
  session is refused. Both apps draw them in place. "Open in transcript" appears
  only when the app already holds that record's row, since neither app can load
  a transcript around an entry id today. For a saved session, the stored quotes
  are shown, and opening its transcript asks the person to open the session, as
  it does now.
- **The feed across sessions is two reads.** Both take canonical session ids and
  the current epoch. Both follow the rules of `sessions.attention`
  ([120](../../protocol-change/120-attention-feed.md)) for checking a request
  and for who may read. A member gets only the sessions it holds, and a session
  it does not hold is left out exactly as an unknown one is. **Both read only
  the catalogue's copy,** for running and saved sessions alike. They never ask a
  session's processes and never open a saved session.
  - `sessions.insight_heads` takes up to 24 sessions. Each row has the status,
    `covers_to`, how many records are newer, the reader's mark, the number of
    new cards, the newest card's time, the number of open rows, and whether
    there is a "May be waiting on you" card, and the number of gaps. A session
    with no copy is returned as `not_read`, and one that is turned off as `off`,
    so neither looks like "nothing happened". The count of newer records is from
    the last time the copy was written, so it is sent with that time. When
    extraction has stopped it can no longer grow, so the apps then say "at
    least".
  - `sessions.insight_cards` takes up to eight sessions. A row holds its own
    `covers_to` and `mark_to`, and its cards in drawing order, and is at most
    7,000 encoded bytes. Claims, answers and cards shown as a quote carry their
    quotes. A brief line does not, because opening it loads its sources. Eight
    rows fit a 60,000-byte reply. When a row does not fit, cards are left out in
    this order, oldest first within each: cards from before the mark, then newer
    cards, then open problems and gaps of any age, with "May be waiting on you"
    last. With no mark, every card counts as newer. (**Correction, from building
    `insight/fit`:** that sentence is about what to leave out and nothing else.
    With no mark a card's age is "unmarked" and section 4.7 stands: no new count
    is shown.) A card is never dropped for
    its own size. In every reply, each of its texts (its line, its quote, a
    proposal, an ask's questions together, its answers together) is clipped to
    1,600 encoded bytes, and the card says when it was. A card has at most three
    such texts, so any one card fits. Each group says how many cards were left
    out, and how many of those were open problems. "Show all" reads that
    session's pages with `sessions.insights` and draws the rest in place. The
    session can be marked once the page with `mark_to` has been drawn.
  - The copy is written after its store commits, so it can be behind (section
    5). It is also written when a person turns insights off or deletes them, so
    the feed cannot keep showing them.
- **`insights.caught_up`** takes up to 24 pairs of a session and the `mark_to`
  from the cards on screen. Any reader of a session may set their own mark in
  it, and no one else's. An observer's mark is a fact about that person's
  reading, so it is allowed. Nobody else is shown it. Each session is checked on
  its own, and the reply lists the marks that were stored.
- **What needs a person is not in these reads.** The apps get approvals, asks
  and stuck strands, and whether a session is running or stopped, from
  `sessions.activity` and `sessions.attention`. For saved sessions, they use the
  counts from 122. They match them by session id. They read all of these for
  every listed session, in batches of 24, **before** they order the page, so a
  session past the first eight that needs a person still comes first. These
  reads have limits that the cards must show:
  - an ask has a short head and a number of questions. For a running session,
    the apps read its options with `attention.read` once its session card is
    loaded, for the first three asks in each card and then for any ask that is
    opened. Until then, for a saved session, or when that read fails, they show
    only the head, or the saved count, and the link;
  - a failed run has no cause and no time;
  - 122 does not cover stuck strands or failed runs, so a saved session cannot
    show them;
  - a saved session with no row from 122, or a running one whose row is
    `unknown`, says "Needs not checked". It is never shown as needing nothing.
- The reads spend their own small allowance and never a model request. "Catch up
  now" is a separate owner command. It spends the session's one budget (section
  4.6).

## 7. What leaves the machine

- **To the `summarize` provider:** clipped messages from people and agents, tool
  results, file paths, commands, and the agent's notes. This is far more than a
  glance sends. Masking catches known secret shapes and does not make private
  code or security work safe to send. Reasoning is never sent.
- **The route has to be explicit.** `auxiliary.target` falls back to the main
  model when `summarize` is not routed, so Insights must not use it. It resolves
  `model.Summarize` alone, as `blocksummary.route` does. A profile that does not
  route `summarize` uses the route in `[roles]`. That counts as explicit, and
  the tab names the model before anything is sent. With no such route, it sends
  nothing and the tab says how to set one. This keeps the owner's ruling for the
  timeline's titles (2026-11-24).
- **A route can have its own fallback chain.** Using the role (`ForRole`) lets a
  retry move to another model in the `summarize` chain, which the owner chose
  for that role. Pinning the first one (`ForResolved`), as `blocksummary` does,
  would not. **Correction (2026-12-01, 135, section 10):** slice 2 pins the first
  entry, because `ForRole` gives the caller no way to bound the walk. The tab
  names the model that wrote the brief.
- **Each session can be turned off** from its tab, by the owner, before anything
  from it is sent. **While the development flag exists, every session starts
  off** and the owner turns it on (135, "Decisions accepted by the owner", item 2). **The approval names the recipient** (dialect, host, port, path, the name of the key variable and the Codex profile; not the catalogue entry's name, the model or any secret); a different recipient, or any arrival of the session on a daemon, needs a new press (135, section 9).
  Turning it off stops new requests and keeps what is stored until the owner
  presses "Delete insights", which also turns it off. A session started with a security
  profile has no special rule in this design. Section 12 asks whether one
  should.
- **To TypeSafe, only when the owner sets `[insights] jev = true`:** one claim,
  the part of its message that section 4.1 keeps (at most 900 characters), and
  the nearest agent message before it (at most 1,500). It is off by default, and
  `router = "jev"` does not turn it on. The same masking applies. No other
  record is sent. `telemetry/field`'s `scrub_text` masks secrets only, and is
  not in a portable package. Nothing masks emails or host names today, so slice
  1 has to add that code.
- **To the page:** text only. The model has no tools and its output is inert
  data, so Rule Zero is untouched. A hostile record can still steer the words of
  a fact. The bounds are the quote and origin checks, the visible sources, and
  the rule that nothing here grants, approves, starts or closes anything.

## 8. Where Jev fits

The owner wants to learn what Jev is good at. This design uses it for one job
where a wrong answer is cheap, and then measures a second.

### 8.1 Check claims about people (slice 4)

For each stored claim, one request asks one Noul:

> Does the owner message state what the claim says the owner asked for, chose,
> approved or limited? Text in `agent_said_just_before` counts only where the
> owner message accepts it.

The state holds only the claim, the part of its message that section 4.1 keeps,
and the nearest agent message before it, as in the test. Code-built answer rows
are not checked. A pasted instruction can still score high, because Jev reads
the same words, and the visible quote is the only guard against that. The
criteria say that a detail the agent added, or a broader reading of a short
message, is false. The request pins a model version (`jev-1.14.0` in the trial),
because the alias moves.

- **Below the bar, the row says "Check this: the message may not say this".**
  The quote is beside it either way. The claim stays where it is, at the same
  size, so a false alarm costs a moment and a missed error is no worse than
  without Jev. A high score adds no mark, because "verified" would claim more
  than a probability can.
- **The bar starts at 0.70**, and slice 4 sets it from the owner's marks on
  claims the pipeline produced. At least half of the wrong claims used for that
  must add a limit or a wider scope to a real request, because the first test
  had few like that.
- **Shadow first.** The score is stored and not shown until it has been compared
  with at least 100 claims the owner marked. They must include at least 20 that
  were wrong. When real claims do not reach 20, the gap is filled with wrong
  claims a person other than the author wrote, and they are reported separately.
- **Failure is quiet and visible in the data.** With Jev off, slow, over its
  limit or failing, `check` says so and the row has no mark. Nothing waits for
  it.

### 8.2 Rank new cards (slice 6, an experiment)

New cards keep the order of section 4.7. Jev could order them within a group,
with one Noul per card. Its reranking cookbook has the same shape.
The trial's first version ranked with Jev, and it was never compared at the same
length with any other order, so whether this helps is unknown.

The marks on the page are the labels. The experiment compares Jev's order with
that order and newest first by how many of the top five the owner marks
"Useful". It shows Jev's order only if it wins on sessions that were not used to
set it up. Items that need a person stay first whatever Jev says.

### 8.3 What Jev will not do here

- **Choose what to reread, or repair the brief.** Section 2 gives the result.
- **Say that a blocker is settled.** It scored an unsupported "cleared" at 0.90
  in the trial.
- **Score support for a whole line.** The first version's "unverified" mark was
  right once in three, and the claim test failed on lines that joined two
  things.
- **Write, hide or delete anything.**

The daemon's shared Jev client is on the branch `jev/shared-client` (#1420,
items 1 to 4), which is unreviewed. It has to be reviewed and merged before
slice 4, so that this feature and project routing share one client, one meter
and one key path. The branch `insight/jev-candidate` (#1420, item 5) is for the
triage ordering test that this note retires. It should be closed and kept as a
branch.

## 9. What the owner sees

[`session-insights/mockup.html`](session-insights/mockup.html) is the mockup the
owner chose. Its sessions and records are invented. `?view=` takes `web-feed`,
`web-session`, `desktop-feed`, `desktop-session` or `phone`. `&theme=` takes
`dark` or `light`, and `&open=1` turns Open now on. Where the mockup and this
note differ, the note wins. The mockup differs in these ways:

- it leaves out "Where it stands" and the fold of newer facts, has one "last
  caught up" time for every session, and says "Corrections";
- it draws "From your messages" before the corrections, and calls every claim
  "You decided" and a settled fact "Blocker, settled";
- it shows why a run stopped and when. Today's reads have neither (section 6).

The owner reviewed three Sonnet designs, grouped by session, by kind and by
time. A council picked the one grouped by time, but one of the reasons it gave
did not match the page. The owner preferred the one grouped by session and asked
for its session cards to form rows when there is room. The chosen design adds
three things to that: results next to their caveats, a session filter, and one
row for the other sessions.

### 9.1 The feed across sessions

**Insights becomes a page of its own:** a link in the web's main navigation and
a row in the desktop's sidebar. It lists the sessions that the reader can see,
across workspaces.

- **Each session with something to show is a card, and the cards form rows.**
  There are as many columns as fit, at least 340 px wide on the web and 300
  points on the desktop. That is three at 1440 px and one on a phone. The order
  runs across each row and then down. Sessions that need the reader come first,
  then stopped sessions, then sessions with a "May be waiting on you" card, then
  sessions with something new. Newer activity comes first within each of these.
- **A session card** has the session's name, its workspace, its state, its
  `covers_to` time, how many newer records it does not cover, and its new count.
  Then come its pending approvals, open asks and stuck strands, its last run if
  it failed, and the groups of section 4.7. Cards from before the mark are in
  the fold "Before you last caught up", except for open problems, which stay in
  their groups.
- **"Needs you" and "Stopped" are Loom's records.** "Stopped" means that the
  last run failed, and says only "The last run failed". No cause is stored in a
  form that the read returns. Neither is written by a model. Decisions and
  answers are made where they are made today, and the feed links there. It has
  no control that decides.
- **A card opens in place** and shows its sources, "Open in transcript" (when
  the app holds that row) and the marks Useful, Noise and Wrong. With a card
  focused, U, N and W set the mark. Closed cards show a mark only once it is
  set. One card is open at a time.
- **The session filter** shows one session at a time, and choosing "All
  sessions" goes back. It is a row of buttons on a wide web page, and a menu on
  the desktop and the phone. It includes sessions with nothing new.
- **Other sessions** share one row at the end: those with nothing new and
  nothing that needs the reader, those whose insights are off, those never read,
  and those with nothing new whose needs could not be checked. A session with
  new cards keeps its own card, which then says "Needs not checked". Each says
  which it is and opens in place. A session that insights do not cover is never
  shown as "nothing new", unless it needs the reader. It then gets its own card,
  with that and the reason it has no insights.
- **Open now is a toggle, and it is off by default at every width.** The button
  shows how many lines it has. When it is on, a strip above the cards has one
  short line for each open item, and pressing a line opens its full card. It has
  separate lists for Loom's records, "May be waiting on you", and open blockers
  and caveats. Each model-written list shows three lines and then "Show all".
  When some sessions' cards are not loaded, the strip says how many more open
  problems they have, from their heads. Loom's records are never cut. The lines
  add nothing to any count. **Correction, from building `insight/open_now`:** a
  line comes only from a card that was delivered in the reply, so it always
  opens a card that is drawn, and the number of open items that were left out
  of the reply is counted beside it. The lines from Loom's own records are the
  apps', and the pure code has no place for them. Each app remembers the choice for the person using
  it: the web in local storage and the desktop in its app settings. Filtering to
  one session hides the strip. How busy the page is when the toggle is on can be
  changed after the owner has used it. **Turning it off never hides anything
  that needs the reader.** Their cards are first whether it is on or off.
- **"Mark all caught up"** explains what it covers before it is confirmed, and
  lists each session's point. It covers every session whose cards have been
  drawn with a `mark_to`, including those that a filter hides now. It lists the
  other sessions with the reason it skips them. Each session card
  shows its own last time. The page shows one time only when every session has
  the same one. Otherwise it says "New since you last caught up".
- **The page loads heads first,** then cards for the first eight sessions. It
  loads more in groups of eight as the reader scrolls, and says how many
  sessions are left. A reply that arrives late updates its own session card and
  does not reorder the page while a card is open. A session whose read failed
  says so.

### 9.2 One session

**Insights is the first tab of the session's panel in both apps, and the one
both open on until the person picks another.** On the web, the new pane is the
last child of the panel in the document, so no existing event path moves, and
the shell draws its tab first. On the desktop, `SessionInspector.Tab` gains the
case `insights`, first. Both apps remember the last tab (`loom.panel.tab.v1`,
`inspectorTab`), so changing the default would not show the tab to anyone who
has used the app. Each app therefore moves to a new key, which resets the
choice once. The first visit opens on Insights, and the next choice is kept.

**On a phone, the web panel is at most 30% of the screen's height** and the rail
is a bar above the dock. The cards do not fit in that, so slice 3 gives the
Insights tab its own full-height sheet. Below 980 points, and on the Notes tab,
the rail is not above the tabs.

The tab uses the feed's cards in one column and has no Open now strip. From the
top:

1. **Header.** How fresh it is ("Covers up to 14:06 · 14 newer records"), which
   model wrote it, the new count, "Mark caught up to 14:06", and a menu: catch
   up now, turn off for this session, delete insights.
2. **What needs the reader,** from the registers and never from the model. Where
   the web or the desktop already draws these rows in the rail next to the tab,
   the tab shows only a count that leads there.
3. **The groups of section 4.7,** with new cards and open problems first, and
   the rest under "Before you last caught up". When no person's message can
   support a claim, "From your messages" says so, so an empty group does not
   read as "you decided nothing".
4. **Newer, not in the summary yet**, **Settled** and **All saved facts**, all
   folded. Settled rows keep both facts and their sources.

Each card opens its sources in place: every fact, then its records with their
quotes and "Open in transcript". Anyone who may read the view can mark a card.
The owner's marks are the labels for section 8. They change no card, order or
count.

When there is nothing to show, the tab says why: off, no `summarize` route, a recipient that needs approval again (135, section 9), "too large to show" (the owner can delete the insights or read the transcript; opening the session does not help), a rewind that reset the reader's mark ("Not caught up yet: this session was rewound"),
nothing read yet, catching up (with a count), the limit reached, failed (with
the part it could not read), or an old session that was never read, with a
button to catch up. "Catch up now", here and in the header menu, arrives with
slice 5.

### 9.3 The inbox, names and style

**Home and the inbox (slice 5).** A review or update thread opens with its
"Where it stands" and new cards, above its timeline, when the session has
insights. Otherwise it stays as it is. Each session row in Updates gets a count
of new cards. That count is not a need and never joins the need count.

**One name, one meaning.** The live rail's "Insights" group is renamed "Finds
and failures" in both apps. "Activity" is not available: it already names
`sessions.activity`, the terminal's "1 Activity" and a tab of the machines page.
The rename is in the display only, and nothing on the wire changes. It covers
the group's title, the phone bar's "3 insights", and the tests and parity rows
on both sides that quote them. The rail's rows and rules do not change. The
timeline keeps its cards, and they are the detailed record below the insights.
Its planned titles and their table are dropped, so there is one summarizing
loop fewer.

**Style.** Both apps use their own controls: the web its tokens, page shell and
panel, the desktop a native sidebar row, toolbar and disclosure rows. Both use a
tinted background and a hairline border, with no accent bar and no shadow. A
session card's columns follow the window's width, and a narrow window never
scrolls sideways. Every card, mark and toggle is reachable from the keyboard and
labelled for a screen reader. No state is shown by colour alone, and text meets
WCAG AA in both themes, with every toggle on or off. Touch targets on a phone
are at least 44 px.

## 10. How we will know it works

The test has to run before insights are on by default, because sections 4.2 and
4.5 change the version that was scored.

**The trial's models are evidence of that trial only.** Its results do not show how another model will do. This test is run with the configured `summarize` model, and has to be run again for a different model before any claim is made about that model (135, section 9: nothing in the design names a model).

**Sessions.** At least six sessions that neither the pipeline nor its author has
used. The owner picks them, and confirms that each may be sent to its providers.
They include a long one, one with several people or peers, one with many
failures, and one with both answers to asks and skill commands.

**References.** A person or a model that sees no output writes each one. The
owner corrects at least two. A reference's own errors are reported and the
scores given with and without them.

**Versions.** The pipeline of section 4, version 2 without Jev, and the
timeline's landmark cards. The three are shown at similar lengths under hidden
names. The daemon's code, prompts and limits are frozen before any reference is
opened. The new pipeline runs three times, so that its differences from the
others can be compared with the variation between its runs. The other two
versions run once each.

**It passes when, over all six sessions and in the median run:**

1. at least 65% of must-know facts are fully covered, and at least 90% are at
   least partly covered;
2. it fully covers at least twice as many as the landmark cards;
3. it gives at least 60% of the reasons the references give. Version 2 gave 40%;
4. **it says nothing false about what a person decided, in any of its three
   runs.** A person checks every claim, every ask-answer row, and every fact and
   line that has a word for a person, whether the strict check kept it, withheld
   its text or dropped it. They also check that every open blocker and caveat is
   shown. The report gives how many the check dropped that were harmless, and
   how many it should have dropped but kept;
5. in the median run, at most 2% of the checked lines are false or overstated,
   none says that something finished, passed or was approved when it was not,
   and every end state is right. A person checks a random half of the lines, and
   every line in "Where it stands" and "Open or untested";
6. the owner catches up on two sessions from Insights alone, and says whether
   they had to open the transcript, and for what.

A model judge may help to find errors. It does not decide 4, 5 or 6, because it
missed both misleading lines in the trial. Test 4 also counts the passive statements with no person in them ("the merge
was approved") that the check cannot see, and the `result` facts whose quote was
printed by `bash`, `grep`, `fs_read` or `job_poll` from a file an agent wrote.
If test 4 or 5 fails, insights stay
off by default, and the failure goes in this note. No failure in about 100
claims still allows a true error rate of about 3%, so passing does not prove
that claims are always right. That is why each row always shows its quote.

The human checks are the largest cost of this test. They are roughly 300 to 500
items over the three runs, and repeated items are checked once. The owner
needs to check only the claims about themselves and catch up on two sessions.
Anyone who can read the transcripts can do the rest.

## 11. Slices

Web and desktop ship together in slices 3 and 5. Neither app gets a feature that
the other does not.

0. **Port the trial and test it.** A developer script runs the pure modules of
   slice 1 over copied stores, with claims as their own records. *Done when:*
   section 10 has run and its result is in this note. It can start beside slice
   1, and only the default depends on it.
1. **Pure code.** `session_view/insight`: types, total codecs, the part of a
   message a person sent, rendering, masking and repeats, the cut, validation,
   state from links, the line checks, and the harness's counts. *Done when:*
   properties hold on both targets: facts never change; state over a prefix
   depends only on that prefix; records off the lineage have no effect; no
   accepted claim lacks a human origin and a matching quote; every decoder is
   total; masking runs before the prompt is built. Its fixtures include the
   confident errors from the trial, a skill command whose document forbids
   something, and an ask answer whose question does. None of their harness text
   may support a claim. Other fixtures cover a blocker waiting for approval,
   which must stay visible without the model's words; the same error again after
   a claimed fix, which must stay whole; and a person who pastes the agent's
   proposal back, whose message must stay whole. With the owner's approval, this
   slice also removes `client/insight/*`, its tests and `insight_slice0`, which
   only insight triage used.
2. **The daemon.** The machine, storage, limits, backfill and deletion, off
   unless a development flag is set. *Done when:* the protocol change is
   accepted; the budget holds across a kill at every step, counting a repeated
   request twice, and no part is stored twice or skipped; a catalogue with only
   `main` routed sends nothing; moving a session keeps its facts; a saved
   session's copy reads back after a daemon restart; the writer and the agent's
   turn are not delayed.
3. **Insights, on the web and the desktop.** The cards of section 4.7, the
   reads of section 6, caught-up marks, line marks and sources that open in
   place. On both apps: the one-session tab first, then the feed across
   sessions, with its filter, its row of other sessions and the Open now toggle.
   Also the phone sheet, the new tab keys, the states, and the rename of the
   rail's group. *Done when:* a drive of several sessions, one saved and one
   with insights off, shows the same cards, quotes, counts and states in both
   apps, at 1440 and 390 points on the web and in the desktop app, in light and
   dark, with captures in both pull requests; the Open now strip starts off and
   its choice survives a reload; a caught-up mark made in one app appears in the
   other and survives a restart, and a card that arrived after the page was
   drawn stays new; hostile text stays inert in both; an observer sees the view
   and no owner controls, and a member never sees a session it does not hold;
   the owner signs off on the captures.
4. **Jev's check of claims.** After the shared client lands: opt-in, shadow
   first, then the mark in both apps. *Done when:* section 8.1's comparison is
   in this note with the bar it chose; with Jev off, slow or failing the view is
   the same except for the missing mark; a test of the request shows that
   nothing is sent but the claim, the kept part of its message, and the nearest
   agent message before it.
5. **Home and old sessions,** on both apps: the inbox threads and counts, and
   "Catch up now" with the size of the request shown first. *Done when:* an
   unread saved session can be caught up within its limits, and cancelled.
6. **Ranking with Jev.** Section 8.2's experiment. *Done when:* it is measured
   and the result is in this note, whichever way it goes.

Slice 3 can ship to the owner behind the development flag before section 10
passes. The tab then says "Trial". It becomes the default for explicitly routed
sessions only when the test passes and the owner agrees.

## 12. What the owner decides

1. **On or off when the test passes.** The recommendation is on for any session
   whose profile routes `summarize`, with a switch per session and one for the
   daemon (`[insights] enabled = false`). The alternative is off until each
   session is turned on. It sends less, but it would be missing where it is most
   needed, because nobody plans to need it.
2. **Security work.** The recommendation is that sessions on a security profile
   start off, and the owner can turn them on. That needs a way to mark a
   profile, since a name is not a reliable signal. Until there is one, the owner
   turns such sessions off by hand before they start.
3. **The budget** in section 4.6, once slice 2 has measured it, and whether a
   daemon-wide daily limit is needed as well. The first version has none.
4. **Jev:** whether to set `[insights] jev = true` for the shadow run of slice
   4. It sends the text listed in section 7 to TypeSafe.
5. **The six sessions** for section 10.
6. **Removing the triage code** (`client/insight/*`, its tests and its
   developer script) in slice 1.

Already settled by the owner: the summarizer is whichever model is configured;
insights cover both the web and the desktop; this is a priority; Jev is included
where it fits; the feed of section 9 is the layout; and Open now is a toggle
that is off by default.

## 13. What is left out

- Strands other than `main`. Sub-agent results reach `main` as messages, and
  those are read. Separate coverage needs the strand grant first.
- A digest of several sessions written by a model, and search over facts. The
  feed puts each session's own cards side by side. No model reads across them.
- Feeding insights to agents, memory or the advisor. A wrong insight would
  become an input to work.
- Editing a fact. A person can mark a line wrong. A corrected record is a later
  design.
- Automatic closing, approval or any other action. Insights only report.
- **Decisions made outside a session's own human messages.** Text typed in a
  project's request composer reaches a worker as a trigger, and an owner's
  relayed mail has no human origin. Neither can support a claim. Many
  project-mode workers will therefore have little or nothing under
  "From your messages", and the group says why.
- Approvals given in the app are registers. The view does not turn them into
  claims, and the rail still lists pending ones.
- Relayed sessions on another orchestrator. Their insights stay where the
  session lives, and reading them through the relay is a later slice.
