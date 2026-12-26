# Router prompts under test

A project's router reads `project_packs.router()`, which the tools here call
`shipped`. The packs in this directory are what it was compared with, and nothing
ships them. `eval/router_cli` puts the same labelled messages to each one, with the
real tools over a real project actor, and compares what the router did.

| Pack | What it is |
| --- | --- |
| `shipped` | `loom-router-22`: the routing decisions as ordered rules, without the sections about files, code mode, the sandbox and compaction. |
| `before.pack` | `loom-router-21`, which `shipped` replaced: the coding agent's default pack with its `delegation` section replaced. |
| `short.pack` | The routing text of `before.pack` without those sections. |

The runs that chose `shipped` are in `docs/review/router-prompts-2026-12-24.md`, and
`docs/review/router-prompts-held-out-2026-12-24.md` for the held-out set. There
`today` is `before.pack` with the instruction files, `no-files` is `before.pack`,
`short` is `short.pack` and `rules` is a draft of `shipped`, without the sentences about
not asking twice. `docs/review/router-prompts-once-2026-12-25.md` and
`docs/review/router-prompts-once-held-out-2026-12-25.md` have the runs of the text that
ships, as `once`.

To try another wording, copy a pack, change it and name the file. Give changed text a
new prompt name and another set a new `--out`: a run is resumed by those names, and
rows already there are not asked again. A draft that wins
goes into `client/project_packs`.

## Running a comparison

From `packages/eval`, with keys read as a session reads them, from `[secrets]` or the environment:

```
gleam run -m eval/router_cli -- run --config ~/.loom/loom.toml \
  --model <catalogue name> \
  --prompt before=router/before.pack --prompt now=shipped \
  --max-dollars 5 --out <directory>
```

`--guided-prompt NAME=PACK` adds the files named with `--guidance`, as a router's
prompt carried them before `loom-router-22`. `--sample 10`
runs ten cells of each arm, to see the cost first. The same command resumes a run,
and `--max-dollars` covers the whole directory, earlier runs included. The run
writes `rows.jsonl` and `report.md`.

`decisions/held-out.json` is for the last check of a prompt that has been chosen.
Choosing a prompt by it uses it up.
