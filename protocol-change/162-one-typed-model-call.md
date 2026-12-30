# protocol-change/162: one typed model call from a program

**Status**: PROPOSED 2026-12-30.
**Affects**: a module `cap/infer` in the capability prelude; one capability, `infer.ask`; the
usage phase `infer`. A routine's permission to start agents (161) also covers it. No Part 1
interface changes.
**Raised by**: the owner, who wants programs that mix code and inference.
**Builds on**: [161](161-code-routines.md).

## Problem

A program that needs one small judgement, such as whether a message is a bug report, has one
way to get it: `cap/strand.spawn`. That starts an agent with a prompt, tools, a strand and a
turn loop, takes a place among the session's children, and answers in prose or under a schema
the program has to write as JSON. It is right for work and heavy for a question.

## What was considered

- **A cheaper kind of agent.** It would still be a strand with a lifecycle, and the cost is
  in the lifecycle.
- **The provider's own structured output.** The providers differ in what they accept, and some
  have none. The answer has to be checked here in any case, so the check is the contract.
- **A schema the program writes.** It could disagree with the decoder beside it. One value
  that is both can't.
- **Asking again when an answer does not fit.** It hides what a call costs. The program sees
  the refusal and decides.

## Decision

`infer.ask(question, about: text, answer: shape)` makes one model request and returns a value
of the shape's type, or an error. The model has no tools, no conversation and no memory of
another call.

**A shape** is what the model is told and how its answer is read, in one value: `choice` (one
of some labels, each standing for a value of the program's own), `yes_or_no`, `whole` (a
number between two bounds), `text` (up to a length), `many` (a list up to a length), and `both`
and `three`, which join named parts. `map` turns an answer into another type.

**The host checks the answer** against the shape before the program sees it: a label that was
not offered, a number out of bounds, a text that is too long, or a part that is missing or was
not asked for is the error `bad_answer`. So a model that was talked round by the text it read
can only pick a wrong answer from the ones the program allowed.

**The text it is about** is data. It goes in the request apart from the question, marked as
such, and a program should pass on what a stranger wrote only there.

**The model** is the `summarize` role, which exists for short cheap answers, or the session's
`main` role where none is configured. A program can't name one.

**Bounds.** A question has at most 4,000 bytes and its text 65,536. A shape nests four deep,
offers at most 64 labels and allows a text of 4,000 characters and a list of 100. One execution
makes at most 64 calls, a call takes at most 60 seconds, and an answer is at most 4,096 tokens.

**Where it is offered.** To programs of the workspace and orchestration seams, as `cap/notes`
is. Not to an installed extension, to a resident hook, or to a trial, which is measured without
side requests. A routine has it only if its owner let it start agents, because the permission
is about spending on the owner's models.

**Accounting.** Each request writes a usage row with the phase `infer`, whether or not its answer
could be used. If the row can't be written, the program gets no answer.

## What it costs

- A program can make 64 requests where an agent would have made several, and nothing sums
  them before the bound. The usage rows show it afterwards.
- The answer has a right shape, which does not make it a right answer.
- A call that is abandoned may already have been billed.
