"""Runs GEPA's own `optimize_anything` on the router's prompt, to compare its
search with `packages/gepa`'s.

    pip install gepa==0.1.4
    python router/optimize_anything.py --config ~/.loom/loom.toml \
      --model NAME --judge NAME --reflector NAME \
      --max-dollars 7.5 --steps 24 --out DIR

Run it from `packages/eval`. Every trial, judgement and rewrite goes through
`eval/router_search_cli`, so the two searches share the messages, the score, the
models and the dollar limit, and this process never sees a key. What differs is
what the library decides: which prompt to improve, what the rewriter is asked, and
what is kept. Its defaults stand, but for the size of a minibatch, which is ours.
"""

import argparse
import json
import pathlib
import subprocess

from gepa.optimize_anything import (
    EngineConfig,
    GEPAConfig,
    ReflectionConfig,
    optimize_anything,
)

MINIBATCH = 8


def main():
    asked = argparse.ArgumentParser()
    for flag in ("config", "model", "judge", "reflector", "out", "context"):
        asked.add_argument("--" + flag, required=True)
    asked.add_argument("--max-dollars", type=float, required=True)
    asked.add_argument("--steps", type=int, default=24)
    asked.add_argument("--trials", type=int, default=2)
    asked.add_argument("--concurrency", type=int, default=6)
    asked.add_argument("--tune", action="append", required=True)
    asked.add_argument("--validate", required=True)
    a = asked.parse_args()

    out = pathlib.Path(a.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    context = json.loads(pathlib.Path(a.context).read_text())
    batch, reply = out / "batch", out / "reply"

    def loom(verb, text):
        batch.write_text(text)
        reply.unlink(missing_ok=True)
        flags = ["--config", a.config, "--model", a.model, "--judge", a.judge,
                 "--reflector", a.reflector, "--validate", a.validate,
                 "--trials", str(a.trials), "--concurrency", str(a.concurrency),
                 "--max-dollars", str(a.max_dollars), "--out", str(out),
                 "--batch", str(batch), "--reply", str(reply)]
        for each in a.tune:
            flags += ["--tune", each]
        subprocess.run(
            ["gleam", "run", "-m", "eval/router_search_cli", "--", verb, *flags],
            check=True, stdout=subprocess.DEVNULL,
        )
        return reply.read_text()

    def evaluate(pairs):
        # A batch has one candidate or, when a search compares two, a few.
        results = [None] * len(pairs)
        groups = {}
        for place, (candidate, example) in enumerate(pairs):
            key = json.dumps(candidate, sort_keys=True)
            groups.setdefault(key, []).append((place, example))
        for key, members in groups.items():
            asked_for = {"components": json.loads(key),
                         "tasks": [example for _, example in members]}
            answer = json.loads(loom("evaluate", json.dumps(asked_for)))
            for index, (place, _) in enumerate(members):
                if "refused" in answer:
                    results[place] = (0.0, {"Feedback": "The text was refused: "
                                            + answer["refused"]})
                else:
                    score = answer["scores"][index]
                    results[place] = (score["score"],
                                      {"Feedback": score["feedback"]})
        return results

    def rewrite(prompt):
        if not isinstance(prompt, str):
            prompt = "\n\n".join(each["content"] for each in prompt)
        return loom("ask", prompt)

    def spent():
        cells = out / "cells.jsonl"
        calls = out / "calls.jsonl"
        total = 0.0
        if cells.exists():
            for line in cells.read_text().splitlines():
                cell = json.loads(line)
                total += json.loads(cell["row"])["dollars"] + cell["judged"]
        if calls.exists():
            total += sum(float(line) for line in calls.read_text().split())
        return total

    def tasks(path):
        file = pathlib.Path(path)
        return [file.stem + "/" + message["name"]
                for message in json.loads(file.read_text())["messages"]]

    # One more step can cost two minibatches, a rewrite and the whole deciding
    # set, so the search stops while that still fits under the limit.
    deciding = tasks(a.validate)

    def enough(_state):
        return spent() + context["step_dollars"] > a.max_dollars

    result = optimize_anything(
        seed_candidate=context["components"],
        batch_evaluator=evaluate,
        dataset=[task for path in a.tune for task in tasks(path)],
        valset=deciding,
        objective=context["objective"],
        background=context["background"],
        config=GEPAConfig(
            engine=EngineConfig(run_dir=str(out / "run"), max_workers=1,
                                use_cloudpickle=False,
                                max_candidate_proposals=a.steps),
            reflection=ReflectionConfig(reflection_lm=rewrite,
                                        reflection_minibatch_size=MINIBATCH),
            stop_callbacks=enough,
        ),
    )
    (out / "best.json").write_text(json.dumps(result.best_candidate, indent=1))
    (out / "result.json").write_text(json.dumps({
        "scores": result.val_aggregate_scores,
        "candidates": result.candidates,
        "parents": result.parents,
        "spent": spent(),
    }, indent=1))
    print("best mean", max(result.val_aggregate_scores),
          "first", result.val_aggregate_scores[0],
          "candidates", len(result.candidates), "spent", round(spent(), 3))


main()
