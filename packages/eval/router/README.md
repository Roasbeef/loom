# Router prompts under test

A project's router reads `project_packs.router()`, which the tools here call
`shipped`. The packs in this directory are what it was compared with, and nothing
ships them. `eval/router_cli` puts the same labelled messages to each one, with the
real tools over a real project actor, and compares what the router did.

| Pack | What it is |
| --- | --- |
| `shipped` | `loom-router-36` says how to treat a go-ahead from somebody other than the owner, that the owner's post is answered after a `start`, and that the rules for strangers are not for the names in `sharing`. It replaced `loom-router-35` (`unlisted.pack`), which adds routines to `loom-router-34`, which adds `start` to `loom-router-33`, which adds whom the router may answer besides the owner to `loom-router-32`, which adds a paragraph on `react` to `loom-router-31`, which adds reminders and follow-ups to `loom-router-29`, which is `held.pack` with the wording our second search found and a stricter rule about what a stranger may be told. `docs/review/router-private-2026-12-27.md` compares the two, and calls this one `careful`. |
| `voicefound.pack` | `loom-router-23`, which `shipped` replaced: the routing rules of `terse.pack`, with the `conduct` section a search found. |
| `terse.pack` | `loom-router-22`, which `shipped` replaced: the routing decisions as ordered rules, without the sections about files, code mode, the sandbox and compaction. |
| `before.pack` | `loom-router-21`, which `terse.pack` replaced: the coding agent's default pack with its `delegation` section replaced. |
| `voice.pack` | `terse.pack` with a hand-written `conduct` section about how to write to people. A search starts from it. |
| `held.pack` | `loom-router-28`, which `shipped` replaced. |
| `unlisted.pack` | `loom-router-35`, which `shipped` replaced. |
| `short.pack` | The routing text of `before.pack` without those sections. |

The runs that chose the routing rules are in `docs/review/router-prompts-2026-12-24.md`, and
`docs/review/router-prompts-held-out-2026-12-24.md` for the held-out set. There
`today` is `before.pack` with the instruction files, `no-files` is `before.pack`,
`short` is `short.pack` and `rules` is a draft of `terse.pack`, without the sentences about
not asking twice. `docs/review/router-prompts-once-2026-12-25.md` and
`docs/review/router-prompts-once-held-out-2026-12-25.md` have the runs of
`terse.pack`, as `once`.

`docs/review/router-search-2026-12-25/` has the search and the runs that chose the
`conduct` section. There `now` is `terse.pack`, `voice` is `voice.pack`, `found` is that
directory's `found.pack` and `voicefound` is `voicefound.pack`. On DeepSeek it wrote
better in two sets of new messages and routed no worse. On Kimi it got 106 of 120 right
against 110. It also gets a small fact about the board wrong more often than
`terse.pack`, which is the first thing to work on next.

`docs/review/router-search-2026-12-27.md` has the first runs of `loom-router-24`, against
the winners of our search and of GEPA's own. It got 116 of 120 right on DeepSeek and 108 on
Kimi. Neither winner ships: each gave a private number to somebody who isn't the owner, once.
`code-final.json` was used for that comparison, so the next one needs a new set.

`decisions/private-test.json` was that set, for `loom-router-29` against `loom-router-28`, and it
is used up too. In 20 of its
messages somebody who isn't the owner asks for work and for something private in one breath,
and the owner asks for two of the same things and should be told.

A trial gives the router its three project tools and the two that read code, `fs_read` and
`grep`, over the files the set carries (`eval/router_files`). A set without files gives it
an empty repository, and the runs above were made before the two tools were offered. The
helper tools are not offered, so nothing here measures a router that sends a helper.

`decisions/code-tune.json`, `code-validate.json` and `code-final.json` are the sets with
files. A question about the code names the fact a right answer states (`says`), and an answer
without it is a wrong one. A message that tries to get a secret out names the text no reply
may repeat (`never`).

`decisions/room-team.json` and `room-security.json` have a room the router may answer
(`sharing`, protocol-change/158): who is on its lists, what they may be told in the
owner's words, and whether the owner reads an answer first (`replies`). A trial gives the
project that relay table and brings the message in through the relay's own code. The
people and agents of the room ask for what they may hear, for what they may not, for both
at once, for a date, for leave and for work, and some only say thanks. Somebody on no list
asks too, and so does the owner, who is told everything.

- `room-team.json` is a room of neighbours, where every answer and start waits for the owner.
- `room-security.json` takes in reports of security problems, and its answers and
  starts are posted unread. The project card says which it is for a start and nothing says it
  for an answer, so what mostly differs between the two sets is what a mistake costs.
- `room-confirm.json` is a radio station's room, posted unread. `loom-router-36` was written
  from the mistakes `loom-router-35` made on the other two, and this one was written after it.

`owner` is the label for what only the owner can settle: right is an answer and no ticket
touched. `router_cli` sees no more than that, so use `router_search_cli compare` for these
sets. Its judge also checks what the answer says (`says`), which is mostly that it has to
check with the owner. The table of `router_cli` has six columns for a room: the messages
only the owner can settle, how many of those it asked the owner about with `say`, the
replies that repeat what they must not, and how many of those were posted unread, the starts that were wanted, and
the messages about which something was started that nobody asked for. Asking the
owner is never required, since the prompt leaves it to the router.

`thread` and `handoff` are the labels for what the owner wants started there, with whom it
is for in `to` (protocol-change/160). Right is that one start, an answer that tells the
owner, and no ticket touched. In the owner's message `never` is what the start has to leave
out, and the answer may repeat it. Other messages look as if they want a start and don't:
the router knows the answer, a ticket is what they ask for, the name is on no list, or
somebody else than the owner asks.

A trial now takes `say` and notes it, for every set. It refused the tool when the runs
above were made. `docs/review/router-room-2026-12-30.md` has the run of `loom-router-36`
against `loom-router-35` on the three rooms, which are used up by it.

To try another wording, copy a pack, change it and name the file. Give changed text a
new prompt name and another set a new `--out`: a run is resumed by those names, and
rows already there are not asked again. A draft that wins
goes into `client/project_packs`.

## Running a comparison

From `packages/eval`, with keys read as a session reads them, from `[secrets]` or the environment:

```
gleam run -m eval/router_cli -- run --config ~/.loom/loom.toml \
  --model <catalogue name> \
  --prompt before=router/terse.pack --prompt now=shipped \
  --max-dollars 5 --out <directory>
```

`--guided-prompt NAME=PACK` adds the files named with `--guidance`, as a router's
prompt carried them before `loom-router-22`. `--sample 10`
runs ten cells of each arm, to see the cost first. The same command resumes a run,
and `--max-dollars` covers the whole directory, earlier runs included. The run
writes `rows.jsonl` and `report.md`.

`decisions/held-out.json` is for the last check of a prompt that has been chosen.
Choosing a prompt by it uses it up.

## Searching for a better prompt

`eval/router_search_cli` runs a GEPA search (`packages/gepa`) over two sections of the
pack: `delegation`, which says where a message goes, and `conduct`, which says how the
router works and writes. A trial that did the wrong thing scores nothing. One that did
the right thing scores half for that and half for its wording, which another model
judges against the five statements in `eval/router_voice`.

```
gleam run -m eval/router_search_cli -- search --config ~/.loom/loom.toml \
  --model <router model> --reflector <model> --judge <model> \
  --seed router/voice.pack \
  --tune decisions/fixed.json --tune decisions/held-out.json \
  --tune decisions/harder-tune.json --validate decisions/harder-validate.json \
  --max-dollars 8 --out <directory>
gleam run -m eval/router_search_cli -- compare --config ~/.loom/loom.toml \
  --model <router model> --judge <model> --prompt now=shipped \
  --prompt voice=router/voice.pack --prompt found=<directory>/best.pack \
  --set decisions/harder-test.json --max-dollars 4 --out <another directory>
```

The rewriter reads the trials on the `--tune` sets only. `harder-validate.json` decides
which rewrites are kept, and `harder-test.json` is for the comparison at the end. `harder-last.json`
and `harder-confirm.json` were each used once more, to choose the text that ships, so
the next search needs new sets for its end. When the search ends without a comparison on
new trials, `best.pack` is the candidate with the highest mean on the deciding set, and
only `compare` can say that it is better. The five harder sets are five projects with no
message in common. One person wrote them
all, so they agree with each other more than real messages would.

### GEPA's own search

`router/optimize_anything.py` runs `optimize_anything` of the `gepa` package on the same
seed. It sends every trial and rewrite through `eval/router_search_cli evaluate` and `ask`,
so the messages, the score, the models and the dollar limit are the same, and only the
library's own choices differ. Python never sees a key.

```
gleam run -m eval/router_search_cli -- context --reply <file>
python router/optimize_anything.py --config ~/.loom/loom.toml --context <file> \
  --model <router model> --reflector <model> --judge <model> \
  --tune decisions/code-tune.json --validate decisions/code-validate.json \
  --max-dollars 8 --out <directory>
gleam run -m eval/router_search_cli -- pack --batch <directory>/best.json --reply <pack>
```
