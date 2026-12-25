# Router prompts under test

A project's router reads `project_packs.router()`: the coding agent's default pack
with its `delegation` section replaced. The packs here are alternatives to it.
Nothing ships them. `eval/router_cli` puts the same labelled messages to each one,
with the real tools over a real project actor, and compares what the router did.

| Pack | What it changes |
| --- | --- |
| `short.pack` | Drops the sections about files, code mode, the sandbox and compaction. The routing text is the shipped one. |
| `rules.pack` | `short.pack` with the routing text rewritten as ordered rules. |

`short.pack` holds a copy of the shipped routing text, so it goes stale when
`project_packs` changes. Copy the text again before comparing.

## Running a comparison

From `packages/eval`, with the keys the settings file names in the environment:

```
gleam run -m eval/router_cli -- run --config ~/.loom/loom.toml \
  --model <catalogue name> \
  --guided-prompt today=shipped --guidance AGENTS.md --guidance CLAUDE.md \
  --prompt no-files=shipped --prompt short=router/short.pack \
  --prompt rules=router/rules.pack \
  --max-dollars 5 --out <directory>
```

`--guided-prompt` carries the instruction files, as a router's prompt does today.
Give files that fit the set's project: Loom's own describe another one. `--sample 10`
runs ten cells of each arm, to see the cost first. The same command resumes a run,
and `--max-dollars` covers the whole directory, earlier runs included. The run
writes `rows.jsonl` and `report.md`.

`decisions/held-out.json` is for the last check of a prompt that has been chosen.
Choosing a prompt by it uses it up.
