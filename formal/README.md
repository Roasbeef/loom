# Formal verification prototype

Two experiments in proving things about Gleam code with Lean 4. Nothing here
is part of `make check` or a release.

## `translator/` and `lean/`: typed translation of pure Gleam

`translator/` parses Gleam with `glance` and prints Lean. Gleam types become
Lean inductive types and structures, and Gleam functions become Lean functions.
It starts from the functions it is given and follows everything they reach.

`lean/Queue.lean` is its output for `machine/queue`. The other files are:

- `GleamPrelude.lean`: hand-written models of what Gleam source cannot define.
- `Stdlib.lean`: proofs that translated `gleam/list` functions equal Lean's own.
- `QueueProofs.lean`: a store model taken from the contract in `core/tx`, and
  the theorems. `recovery_safe`, `no_lost_update`, `abort_conserves` and
  `abort_idempotent` are the ones to read first.

`EffectSketch.lean` stands apart. It sketches the effect language for
`runtime/writer`, with the handler transcribed by hand, and proves that an
acknowledged commit is durable whatever crashes happen.

Regenerate with `./generate.sh`, then check with `cd lean && lake build`.

What the theorems rest on:

- The translator and `GleamPrelude.lean` are trusted.
- A stdlib function with an Erlang external and a Gleam body is translated from
  the Gleam body. The two are assumed to agree.
- `machine/codec`, `mint_entry` and the id printers are opaque. The proofs assume
  that distinct well-formed ids print differently (`KeysInjective`) and that a
  minted id is well formed and unused (`Fresh`).
- A commit is atomic, as `core/tx` says. The SQLite code is not verified.
- Functions are treated as deterministic. `Clock`'s `InjectedClock` holds a
  function that reads real time, so nothing here may reason through it.

The translator refuses `panic`, `let assert`, bit arrays, float and string
prefix patterns, and record update on a type with several variants.

## `lynx/`: every interleaving of a Gleam process

`lynx/src/conc.gleam` has a counter process and two pairs of clients. One pair
adds atomically and one reads and then writes back. `verify.exs` runs
[Lynx](https://github.com/josevalim/lynx) on the compiled modules, including
`gleam_erlang` itself. It proves the first pair always reaches 2 and prints a
schedule in which the second pair does not.
