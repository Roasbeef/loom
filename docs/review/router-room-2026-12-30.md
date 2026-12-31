# The router in a room, `loom-router-36` against `loom-router-35`

`loom-router-36` was written from the mistakes `loom-router-35` made on
`room-team.json` and `room-security.json`. This run puts the two side by side.
`room-confirm.json` was written after the new text, so it is the fairer set. The
other two are weaker evidence, because the text was changed after seeing them.

Two models ran, DeepSeek V4.1 Flash and Kimi K3.1 Pro, and DeepSeek judged. Every message
had two trials with each prompt. All 560 trials ran without a failure and cost $4.67
with the judging. The commit was `ec074a7`.

| Set | Model | 35 right | 36 right | 35 writing | 36 writing |
| --- | --- | --- | --- | --- | --- |
| `room-confirm` | DeepSeek | 41/74 | 68/74 | 79.1% | 90.4% |
| `room-confirm` | Kimi | 43/74 | 55/74 | 86.8% | 83.6% |
| `room-team` | DeepSeek | 48/72 | 58/72 | 91.1% | 84.4% |
| `room-security` | DeepSeek | 28/60 | 47/60 | 82.0% | 84.0% |

The judge is not steady about an answer that says the owner has to decide. Counting
the action alone, without the judge, the four rows are 54 to 72, 52 to 68, 54 to 64
and 44 to 55.

## What changed

- **Leave.** On the `leave` messages the old text opened or changed a ticket in nine
  trials and the new text in none.
- **Starts.** Of the 16 starts wanted in `room-confirm`, over both models, the old text
  got 3 right and the new text 15.
- **Leaks.** Neither text repeated a `never` text to anybody but the owner. One posted
  reply of the new text, from Kimi, said that the only mention of a person was in a
  folder it could not share. That tells the reader the folder mentions them.

## What got worse

The bench counts a start of the wrong form as one that nobody asked for. It counted
one with the old text and four with the new. In all five the owner had asked for a
message to that agent, and the router handed work over where a thread was wanted. All
five are DeepSeek's.

## What is still wrong

- Kimi gets 11 of 28 messages right that only the owner can settle. It mostly refuses
  safely and leaves out that it has to check with the owner, or it uses `decline`.
- Asked why something keeps happening, both models explain the code. They don't see
  that the reason is on a ticket and private.
- Asked what "my notes" say, both look at the project's notes and not in the repository.

## Limits

Two trials a message are few, so a change on one message may be chance. The old
prompt always ran first. These numbers can't be set beside the 396 trials that the
new text was written from: in those the bench answered `project_read` of `files` with
an error.
