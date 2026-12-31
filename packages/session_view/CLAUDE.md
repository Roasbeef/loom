# session_view

## Live envelope decoding

`session_wire.decode` parses each bounded frame once, then checks version and
reply identity before calling the package-internal value decoders in `protocol`.
Those helpers retain envelope and event validation; their values already passed
`core/json.parse`, including duplicate-key rejection. Text decoder entry points
remain wrappers around the same value decoders. Pushed traffic and correlated
presentations share this path without changing credit or admission rules.

The TUI's `session_wire_test` compares live decoding reductions with the event
decoder alone, and checks malformed envelopes and forged correlations. Repeating
the JSON parse used almost twice the work and reduced stream drain throughput.

## Operator diagnostic metadata

Protocol 055 adds optional `tool_availability.extension_refusals` to credited
snapshot metadata. `snapshot_view.ToolAvailability` retains at most 32
strings of at most 2048 UTF-8 bytes each. An omitted field decodes to an
empty list for old-daemon compatibility; wrong types, excess count or excess
bytes refuse the entire capture before a host adopts it. The strings are
server-owned startup observations, with no mutation or execution authority.


## Purpose

The part of a Loom client that no host owns: the session lane that speaks
the v2 conversation protocol, the decoders for what the daemon sends, the
projection of a completed capture into a view, and the line builders that
turn that view into transcript lines. It was extracted from `packages/tui`
in phase 4 of issue #530 (ADR-013) so that a second host, the daemon's
web view, can drive the same code the terminal does instead of a
copy of it.

"No host owns it" is literal. The package imports `core`, `machine` and
the standard library and nothing else, and lint R6 holds it there
(`packages/lint/src/lint/portable.gleam` says why it is on the list). A
socket, a recording file, a terminal, a clock and a mailbox all belong to
the host. Where the lane has to name one of them, it takes it as a type
parameter: `session_channel.Channel(socket, recorder)` carries the host's
handles to the outputs that act on them and never uses them itself.

The package holds no process and performs no effect. A host drains its own
inbox, hands each `connection_event.Message` to the lane with the time it
read, takes the lane's outputs and performs them.

Since S4 of `docs/design-notes/step-extraction.md` it also holds the shared
step: the session state every host of a session keeps (`model.Shared`), and
the reducers that take and return it alone, which the S3 slices cut out of
the terminal's step. The terminal runs them over its own binding of the
record's handles and applies what each call records for its surfaces; the
web view runs them through `step.update`, one call per message, and drops
the facts it has no surface for. The terminal keeps its own loop: which
event it is, which command a key means, when to drain the inbox, and the
loop over a drain's updates, one update per call (question 11 of the note).
The web view has no such loop of its own, since `step.update` is that loop
for a host with no surfaces.

`attention` is the pure classifier behind live mode's rail: it reads a lane's
pieces and the register's reviews and lifts what needs the owner. The records the
host hands it (asks, stuck strands, finds) come from the daemon's feed row, which
already leaves out a stuck strand whose failure the owner dismissed
(protocol-change/131), so the classifier has no acknowledgement rule of its own: a
dismissed strand is simply not handed in, and a strand that failed again is.

## Key Types

- `attention.lift(pieces, approvals)`, `pinned(lifted)`, `insights(lifted)`,
  `Lifted(key, kind, hold, head)`, `Kind` (`ApprovalPending(tool)`,
  `FailedStep`, `FailedTurn`, `SubagentResult(child)`,
  `PeerMessage(session, strand)`) and `Hold` (`PinnedUntilAnswered`,
  `FoldsOnceOpened`): the live rail's classifier, pure over `turns.Piece` and
  `approval.Review`. Pending approvals are pinned, keyed `approval:<id>`, in
  the order raised; every other row folds once opened and comes newest first,
  keyed by its piece (a turn with failed steps once, under the turn's key, from its divider's failed count). A child's result head is the outcome word and the first line of the child's report. Failed responses whose rows are adjacent and read the same (equal cut heads) lift as one row under the first response's key, with `· N times` in the head; a non-failing answer, a worked step or an owner prompt ends the run, bookkeeping does not. A child's report line is read with `spoken_breaks` and loses Markdown heading marks. A failed call's line (`Worked.last_failure`) names its result's first line, for a foreground `code_mode` call its card's failure text, and for a program that finished with failed calls its call count. A head carries no identity, and is
  one line of at most 120 graphemes, untrusted text for a text node; a peer
  message's head never claims relevance or that it is unanswered. Stuck
  strands and asks join the pinned group in phase 1.
- `timeline.cut(records, step_limit)`, `Cut(cards, open)`, `Card`, `Facts`,
  `Kind` (`Prompted`, `Worked`, `Ran`, `Reported`, `Asked`, `Compacted`,
  `Answered`): the session timeline's cut (`docs/design-notes/session-timeline.md`).
  It divides one strand's oldest-first records into spans at a prompt, an answer,
  a compaction, an ask, a failed command, a command after file writes, a
  sub-agent's result or the step limit. It is prefix-stable: the cards of a
  prefix of the records are a prefix of the cards of the whole, so a card keeps
  its `from_seq` while the strand grows. A command is kept reduced (executable and
  subcommand, no tail). Every string in a card is session text for a text node.
- `strand_card.status_line(line)`, `status_title(line)`, `glyph(status)`,
  `model_name(model)`, `task_words(title)` (a task, or nothing for the
  roster's placeholders and the advisor's feed prompt; a brief is cut to its
  first sentence and `task_limit` characters), `needing(lines)` and `context_words(tokens)`: the one
  status line under a strand's name on its card (`Needs approval` for a
  strand that waits on a decision, whatever the request was; the state word
  and what the strand is doing after ` · ` for a working one, where the
  engine's phase `assistant` reads `thinking`, a tool is named without its
  command and a state word the activity already says is not said twice;
  `Finished` and how long it ran; a failed remote row includes its nonempty
  activity, while local failure labels are unchanged), the whole activity text
  for a tooltip
  (`status_title`, cut to `title_limit`), the state's one-character glyph,
  a model's last path segment, how many strands wait on a decision (the count
  on the web view's Strands tab), and the words for a strand's context size
  in its own view. Both hosts can read them so the terminal can word a card
  the same way.
- `command.Command`: a parsed draft, `Surface(command.Surface)` for a
  command the host carries out with its own machinery (a panel, the model
  selector, daemon control, a change of strand, the host's exit) or
  `Session(command.Session)` for one the session carries out (a prompt, a
  steer or a follow-up, the goal, schedule, approval and configuration
  commands, `/clear`, and the parse errors). A host routes on the outer
  variant, and the shared dispatch (`commands.submit`) is exhaustive over
  `Session`.
- `session_channel.Channel(socket, recorder)` (opaque): one credited
  conversation lane. `start`, `start_recorded`, `start_resumed` and
  `replay` create one; `receive(channel, message, now:)`,
  `tick(channel, now:)`, `submit`, `close` and `retire` transition it and
  return `Update`s; `take_outputs` hands over the queued `Out`s oldest
  first. `socket` returns the host's handle for liveness checks.
  `next_due` names the earliest reading at which `tick` would act (the
  in-flight deadline, or the idle refresh of a ready lane with a cut), and
  both hosts arm one wake-up for it instead of ticking on a cadence. The
  idle refresh is `polling_refresh_ms` (250) until the lane receives its
  first pushed frame and `pushing_refresh_ms` (5000) after, and the daemon
  pushes the roster at subscribe (protocol-change/054); the private
  `Delivery` field (`Polling`, `Pushing`) records which.
- `session_channel.Out(socket, recorder)`: `Transmit(socket, frame)`,
  `Shut(socket)`, `Note(recorder, attempt.Event)`. The terminal performs
  these in `tui/terminal_lane.perform`.
- `session_channel.Update`: what a transition tells the host. `Captured(cut,
  view, trigger)` is the only update that replaces the visible projection;
  the others are submissions, history pages, lookups, refusals, pushed
  stream fragments and tool tails, commit notices, acknowledgements, lost
  replies and failure.
- `inbox.Inbox(source, a)` (opaque): what a host received from one
  source and has not reduced, oldest first, with the host's name for the
  source. `push` files behind the held messages and `take` returns the
  oldest; reading a mailbox stays with the host (`tui/buffered` over an
  Erlang subject). An adoption replaces the whole value, so a replaced
  source's held messages cannot reach a reducer.
- `connection_event.Message`: `Connected`, `Incoming(text)`,
  `Closed(reason)`, `NetworkFault(reason)`. The host's transport maps its
  own events into these.
- `attempt.Event`, `attempt.Request`, `attempt.Id` and
  `attempt.Trace(recorder)`: the recording vocabulary of one attachment
  attempt, and the recorder and identity a lane records under.
- `snapshot.Captured`, `snapshot.Window`, `snapshot.Item`,
  `snapshot.Attachment`, `snapshot.Expected`: one validated cut and the
  bounded window of records it holds. `snapshot.Transfer` (opaque) is a
  cut still being received.
- `snapshot_view.View`: the presentation decoded from a cut's metadata
  (`snapshot_view.decode`), and `snapshot_view.Branch`, one strand's
  records. `snapshot_view.CellIndex` (`index_cells`, `cell_at`) keys a
  cut's cells by namespace and key. A cut holds up to 1024 cells and a
  strand owns about five, so a projection that describes every strand
  indexes once and reads from the table; a scan of `View.cells` per strand
  made a fold quadratic in the strands (`tui/test/capture_scale_test`
  holds the bound, `scripts/tui_perf.sh scale` measures it).
- `history_view.State`: the bounded, pageable window of a strand's
  ancestry; `capture` folds a cut in and `branch` gives its records.
  `older`, `range`, `sent`, `accept`, `cancel`, `freeze` and `resume` page
  it through the lane's `history` read, for the terminal and the web view
  alike. `retain_from(state, seq)` drops the records older than `seq` from
  a live window with no read owed, for a host that draws only the newest
  rows (the web view). A `capture` into a window that joins it keeps the
  lower `before_seq` an earlier `accept` reached, so a read that found none
  of the strand's records is not asked again. The state also holds a `Scan`
  (`Unscanned | Scanning | Abandoned`), a transient read of one stretch of the
  strand's ancestry beside the window, for a host that draws summaries and
  looks at records without keeping them (protocol-change/071). `scan(state,
  leaf, before_seq, known, view)` starts it at the record `leaf`, seeded with
  the part of `known` and the window that is the leaf's ancestry below
  `before_seq`; `scanned` gives what it holds as a `Branch`. The scan reads the
  strand's own parent links (protocol-change/072): `scan_older` owes a read
  that starts at the parent the scan lacks (`Lineage`: `Idle | Owed(from) |
  Out(from)`), `lineage` names the entry to read when the window has no demand
  of its own to serve first, `sent_lineage` marks it out, and `accept_lineage`
  takes the page that answers it, ignoring a reply to a read the scan did not
  ask for. A page that adds no record the scan did not hold sets
  `Floor` to `Bottomed`, so the same entry is never asked for twice.
  `scan_readable(state, missing)` says whether it can go on (the last read added
  records, it has neither reached its bound nor been cut, and the parent it is
  missing, `missing`, is not a record over the presentation limit that it
  already holds as a descriptor: no read below such a record proves it), and
  `scan_end` drops it. It is bounded at 4,096 records and 32 MiB, private to the
  module, and a page that would take it past the bound is cut at the oldest end,
  so it still ends at its leaf, and the scan is unreadable afterwards. A
  `cancel` abandons it. The window is the same value after a scan as before it,
  and its own interval read (`range`, `sent`, `accept`) is the terminal's.
- `protocol.Event`, `protocol.EntryRecord` and the board types, and
  `session_wire.Reply`: total decoders for the daemon's frames.
- `transcript_line.Line(speaker, text)` and `Speaker`, with the live
  observations that become lines: `Stream`, `ToolTail`, `CacheNotice`,
  `Submission`. Agent traffic has three speakers, `SentMessage`,
  `StrandMessage` and `PeerMessage`, chosen from the `agent_send` call or
  the stored origin and never from the text; the text is a heading, a
  newline and the body. A peer heading ends in
  `transcript_lines.origin_checked`, and every heading in the local clock
  time when `Presentation.clock` (from `Shared.clock_offset`) knows the
  zone. `agent_messages.Item.ts` keeps the send's time for the workspace.
- `transcript_lines.joined` joins every tool result in a compact window to
  its call, for responses whose calls are drawn as narrative: the call is
  drawn with the rows a tool group draws for it (`call_rows`), settled,
  failed with its reason, a send with its admission, a program with its
  value, an image result with its image's row, `absorbed` says which result entries draw nothing,
  `reads_joined` names the responses that bypass the entry cache, and
  `joined_entry_lines`/`joined_block_lines` draw a response with the
  results joined. A compact `code_mode` call is a
  `ProgramRunning`, `ProgramSettled` or `ProgramFailure` block, whose text
  is a title, a foot and a body: the program's opening lines under their
  numbers (`program_body`, shared by running and settled), or the error,
  with a compiler diagnostic cut to its heading (`· line N`) and the
  source it quotes. A settled block's title counts the calls
  (`✓ code_mode · completed · 5 calls`), its foot says how long the program
  ran, and it ends in the `CALLS · …` section a failure shows and a
  `RESULT · …` preview from `value_preview`: an object's first three keys
  with a type or size hint, a list's length and first element, a scalar as
  it is. A result with no record has no calls section or foot, and one with
  no `details` keeps the generic rows. All three block speakers open and
  close bare, like a call.
- `call_tree.{read, summary, CallLog, Call, Status}` (protocol 060): the
  total decoder for the `calls` key of a `code_mode` result's `details` and
  the one-line summary (`7 calls · 1 failed`). An absent key and a
  malformed one both read as `None`, and `transcript_lines` then renders the
  result exactly as it did before the record existed. A `code_mode` failure
  with a readable record shows the summary and rows under the failure text.
  The golden JSON in `call_tree_test` is the same literal `tools` asserts
  its encoder writes.
- `program_card.{read, ProgramCard, State, Source, Chip, CallTable, CallRow,
  Bar, Failure, Diagnostic, Value, Opening, opening, bar, axis, chip_words,
  budget_words}`: a foreground `code_mode` call and the result joined to it as
  typed fields, for a host that draws more than text. The terminal does not
  use it and its rows are unchanged. `read` answers `None` for a launch, a
  call with no program and a result with no readable details, and otherwise a
  card in one of six states (`Running`, `Completed`, `CompileFailed`,
  `Rejected`, `RunFailed`, `ProgramFailed`). The outcome sentence and chips
  come from a closed capability-to-family table (`fs.read` is a file read,
  `fs.write` a write, `proc.run` and `job.start` commands, `net.*` requests,
  `git.add` and `git.commit` repository changes, `lsp.*` code lookups, anything
  else an other call, never a guess), and nothing in the card names a path or
  host the call record does not hold. Each call row carries a `Bar`, whole
  percentages of the program's own span with `offset` in 0 to 99 and `width`
  in 1 to `100 - offset` for any input; an unsettled call's bar runs to the
  end. A compiler's diagnostic is read into its place, quoted source rows and
  caret row, and any text that is not one stays as it came. `Source` says how
  much text the host keeps (`OpeningOnly`, or `Whole(cut)`, which `turns` builds
  from its `Expansion`), and `opening` says which sections a view draws open
  (a failed card opens on its calls or its error, a clean settled one is a
  line). `turns.Step.program` carries the card.
- `ImageRow` is an image's placeholder row under the call or turn that
  carries it, worded by `image_header.describe` (`image 1 · image/png ·
  1200×700 · 84 KB`); `image_header.dimensions` reads the pixel size from a
  PNG, JPEG or GIF header totally, and answers `None` for anything else.
  `ImageRow` carries `image_header.picture`, which is `None` when the header
  cannot be read: a fingerprint (byte count and three 32-byte samples of the
  base64 text, cheap on a large image), the media type, the pixel size and
  the byte count. A line is a cache key, so it never holds the data; a host
  that draws the image finds the data again from its entry by fingerprint.
- `transcript_lines.Presentation`: everything the line builders read of a
  client's state. A host fills it; the terminal does so in
  `tui_model.presentation`.
- `transcript_lines.assistant_terminal_lines` draws an aborted response as
  `Stopped`, with its diagnostic beneath it as dim detail unless it says only
  that the provider's request was cancelled, which is what a Stop or a steer
  does and which the records do not tell apart (F153, protocol-change/071).
- `child_stop` joins captured `child-run/{operation}` facts to exact aborted
  results and assistant entry IDs. `transcript_lines` and `agent_view` show
  the recorded parent completion or child budget expiry beside the provider's
  cancellation diagnostic. Missing, malformed or foreign-strand metadata adds
  no reason. The gateway captures this metadata for each strand's latest
  terminal operation; older history without a captured result stays generic.
- `transcript_lines.collapse_repeats` folds a run of identical consecutive
  items into the newest of them with `×N` on its first row, in compact
  history only. Two predicates say what may fold: `repeated_call` (a call
  that settled successfully on one row, such as an `agent_wait` poll) inside
  a tool group, and `repeated_failure` (an entry that draws only a provider
  error) between items. The terminal's anchor fold in `tui/projection`
  applies the same fold over the same items, so rows and anchors stay
  paired; a folded run anchors to its newest call. A failure row opens bare,
  so it gets a gap under a call's bare last row.
- `transcript_lines.response_awaited(records, operations, stream)` says
  whether a live response is still owed to a host that draws only captures:
  its request's identity names an entry that `records` do not hold and the
  capture still shows its operation running. The web view keeps drawing the
  stream it last saw while this holds (`web_view/component.streamed`), since
  a pushed entry clears the record's streams before the capture that holds
  the row. `transcript_lines.line_count(text)` is the `2 lines` a live
  reasoning row says, for a host that draws the elapsed time itself.
- `transcript.project(cut, view, strand)`: one strand's lines from one
  capture, for a host that keeps no presentation state between cuts.
  `transcript.project_rows` gives the same lines as `Row(key, line)`, each
  keyed by the durable sequence it was drawn from
  (`transcript_lines.keyed_record_lines`), so a view that keys its list
  drops the rows a moving window loses instead of rewriting the rest.
  `transcript.branch_blocks(branch, cut, view, strand, notices)` draws the
  same blocks from a branch a host keeps across captures, and
  `transcript_lines.block_seq(block)` reads a block's sequence back from
  its key.
- `operator`: what an operator's input becomes on the wire, shared by the
  terminal and the web view. `submit(lane, id, strand, text, Delivery,
  now)` sends a `Prompt` or a `Steer`; `decision` and `decide` encode an
  answer (`Choice`: `AllowOnce`, `AllowForSession`, `Deny`) that echoes
  the drawn escalation exactly; `drawn` finds a pending record only by its
  identity and the sequence it was drawn at; `drain(state, budget, take,
  handle)` is the bounded, oldest-first loop both hosts feed the lane
  with.
- `text_hygiene.multiline` and `single_line`: the terminal-safety pass
  every untrusted string goes through. `unchanged_prefix` is how many
  leading bytes the pass leaves as they are, with the guarantee that the
  pass over the whole is that prefix followed by the pass over the rest;
  the terminal's live tail uses it to sanitize a growing answer once
  rather than on every frame.
- `code_tokens.line(language, text) -> List(CodePart)`: the token classes of
  one line of a code fence (`CodeKeyword`, `CodeType`, `CodeString`,
  `CodeNumber`, `CodeComment`, `CodePunctuation`, and a diff's `CodeAdded`,
  `CodeRemoved`, `CodeDiffMeta`). A `gleam` tag is scanned, a `diff` tag
  classifies the whole line, any other tag is one plain run. Total, per line
  (no state across a line break), and the tokens joined are the line
  unchanged. The terminal maps each kind to a style in `tui/markdown`, the
  web view to a `tok-` class in `web_view/code_view`; it holds no
  `@external`, so R6 stays clean.
- `markdown.parse(text) -> List(Block)`: an answer's Markdown as a closed
  tree (`Block`, `Inline`, `Cell`, `Level`, `Align`, `AlertKind`,
  `TaskState`) whose every string is text to show. Both hosts draw it: the
  terminal's `tui/markdown` as etui spans and the web view's
  `markdown_view` as elements. HTML in the source is text and a link keeps
  its destination as a string. Besides CommonMark's core it recognises
  GitHub alerts, task boxes, pipe tables, footnotes, reference links and
  bare `http`/`https`/`www.` links; emoji shortcodes, entities and inline
  footnotes stay text. It is Loom's own parser because mork, which the
  terminal used before, backtracks exponentially on a run of `[`. This one
  is linear in the input and caps nesting at `max_depth` containers and
  `max_emphasis` open delimiters. Reference and footnote definitions are
  collected in a first pass over the lines, into a map, before any block
  is parsed.

- `turns.stamped(pieces, blocks)`: when each row happened, in Unix ms, by the
  key the lane draws it under (a message's entry time, a grouped call's result
  time, a call made inside a response that spoke takes the response's, a turn's
  divider the input's); a row with no record time has no entry. The blocks are
  dropped when a turn is sealed, so `Sealed.stamps` keeps the dictionary.
  `turns.requests(blocks)` is which request of the running turn is generating
  (distinct response times back to the newest user message, plus one). A
  `Step` carries the provider's `call` id, never drawn.
- `turns.pieces(blocks, strands, latest)`: one strand's lane as turns for a
  host that draws more than rows (the web view): `Plain` blocks, `Prompt` for a
  person's message (the sender is a field, not a `name:` line of the text;
  `turns.authors` reads each principal's role from the presence rows and
  `turns.attributed` sets it on that principal's messages, never the reader's), one
  `Work` divider per turn (`Folded`, or `Open` while the strand runs or waits
  on an approval; a host that lets the reader open a fold sets `Unfolded(hidden)`
  through `fold_budget.draw`, and `Work.id` is the sequence of the first record
  the work folds, the number the host names the fold by; its `Worked` figures come from the records, failed calls included, which
  `turns.divider` prints as `· 1 failed`, and `Worked.ending` is `Interrupted` when a response of the turn was aborted (its row leads with `transcript_lines.stopped_words`) or when a command it ran says the broker stopped it on request (`cancelled` without `timed_out` in a tool result's details, which `bash` records), which the divider prints as `· interrupted`; a result whose call lies outside the
  window counts as one step, so a turn cut inside a long run of calls shows a
  figure that grows as older rows load). A fold's steps read by `turn_ledger.steps`
  never hold a result without its call: a read that stopped between a batch's
  calls and its results leaves those results out, and the count of steps not shown
  is the divider's less the steps drawn. A stop's diagnostic is worded for the
  reader (`transcript_lines.assistant_terminal_lines`): nothing beneath `Stopped`
  for a stop the provider confirmed, one plain sentence for a stop it could not
  confirm, and never the harness's note of where it observed the stop. A response that failed says why on a
  `Plain` row beside the divider, never inside the fold. The fold's
  items are `Narrated` blocks (each with `took`, the response's time, which a
  reasoning row reads), `Step`s (`words` from `step_words.of_call`) and
  `Memory`, the memory context the daemon recorded ahead of a prompt: it is no
  input, `split` and `grouped` hold it for the next input, and it is the first
  item of that turn's fold. `Spawned` and
  `Returned` rows for sub-agents, `Nudged` for a delivered advisor frame,
  `Peer` for another session's message, `Sibling` for a message a strand of
  the same session sent (stored origin `StrandOrigin`, framing removed by
  `strand_framing.strip`, a brief's result-contract trailer kept apart; `Peer`
  and `Sibling` keep the whole text and the host shortens it when it draws),
  `Trigger` for outside text delivered through a stored project trigger (stored
  origin `TriggerOrigin`; its fields come from the origin and its text is
  untrusted data; the line is `TriggerMessage`, headed `⚑ from <source> ·
  <actor> · trigger <id>` with no daemon check),
  `Missed` for a cache notice and `Commentary` for the advisor's board (reviews that
  stand next to each other are one piece with a `reviews` count). A feed or goal
  feed sent to the advisor is an input, since the advisor's strand has no other:
  with none its whole history would be one turn with no start, and a host that
  completes a turn by reading back to its input would read all of it. It reads
  `transcript_lines.keyed_record_blocks` (`transcript.blocks`), which tags
  each block with its `Source`. `turns.grouped(blocks, strands)` splits
  the same blocks at their inputs, the lead before the first input and
  then each turn, so a host that holds only the newest turns cuts between
  them. `turns.hue` is a strand's colour from its position, never its
  name. `turns.pieces` takes an `Expansion`: `Skip`, or `Expand(cap)`, where
  the host's `cap` cuts what a reader who expands a row sees, the rows the
  terminal's `Ctrl+g` draws (`transcript_lines.expanded_call_lines`, and
  `assistant_block_lines` at expanded extent for a reasoning row). A `Step`
  carries the cut rows as `full`, and a `Plain` or `Narrated` piece carries
  `thoughts` by row key; both are empty when the expansion equals the compact
  rows, so no piece holds uncapped text. `grouped` skips them. The terminal
  does not call `turns`.
- `step_words`: how one step of a turn reads, shared by every host that
  draws a step. `of_call(call)` turns a tool's name, arguments and (for an
  edit) its diff into `Words(verb, subject, change)`: `Read calc.py`,
  `Edit calc.py +3 −1`, `Ran python3 -m unittest`, `Spawned scan`. A subject
  is tagged `Mono` (a path or command), `Prose` (a name or purpose), `Figure`
  (a count or a time) or `Unnamed`, which only says which face a host uses;
  every subject is session text and is drawn as a text node. A tool the table
  does not list keeps its own name. `failure_sentence(words, engine)` is the
  one plain sentence a failed step opens on (`The edit was rejected: "from" is
  required for this hunk op.`) and `spoken_breaks(report)` reads the two
  characters `\n` of a double-escaped report as line breaks. `memory`, `reasoning`, `worked`,
  `returned` and `duration` word the rows that are not tool calls, `text`
  flattens any `Words` to one line, and `first_call(program)` names the first
  capability a `code_mode` program calls (`fs.read calc.py`) by reading its
  text. That reader stands in for the trace view's fold of a program's calls.
- `diff_view`: a unified diff read into lines a host can colour. `parse(diff)`
  splits on newlines (a CRLF's `\r` is dropped), keeps at most `max_lines`
  (400) and returns `Diff(lines, cut)`; `of_lines` reads lines a host already
  bounded. Each `Line(kind, old, new, text)` has a closed `Kind` (`FileHeader`
  before the first hunk only, `Hunk`, `Added`, `Removed`, `Context`,
  `NoNewline`) and, inside a hunk, the line numbers the header's counters give.
  An added, removed or context line's text has its marker removed. The text is
  session text; the web view draws it as a text node.
- `transcript_image`: the images a lane row carries, which the rows draw as
  `[image <type>]` text. `Image(mime_type, data)` holds the entry's own base64
  text (nothing is copied). `of_entry`, `of_message`, `of_outcome` and
  `of_block` read a user message's `UserImage` blocks or a tool result's
  `ToolResultImage` blocks, and `ref(key)` names a row as one path segment (a
  step key's `/` becomes `-`). `turns.Step` carries `since`, the record time
  of a call still running (from `tool_activity.Call.asked`), so a host can show
  how long it has run, and `turns.abridged(block)` and `turns.abridges(pieces,
  key)` find a user message whose row shows less than it said, with its whole
  text read from the block's entry, so a host opens only a row the lane draws.
  `turns.Step` carries `images`, `turns.pictured`
  lists the rows that carry any by name and `turns.picture(pieces, ref,
  position)` finds one, so a host that serves an image serves only one the lane
  draws. `pasted_image.media_type` (PNG, JPEG, GIF or WebP by magic number, the
  terminal's own sniff, which `tui/image_drop` delegates to) and
  `pasted_image.is_raster` are the allowlist both hosts share.
- `agent_view.Row`, `agent_activity` and `reviewer_status`: each strand's
  status, task, activity and approvals from one capture, shared by the
  terminal's agent rail and strip and the web view's chips.
  `agent_roster.{Roster, Line, Chips}` is which strands a strip lists, in
  what order, with elapsed time and context size (`lines`, `chips`,
  `running_ms`, `context`). A strand that is idle and has no operation has
  never run (a fresh fork waiting for its first prompt), and it is listed
  among the live cards rather than settled; one that ran and is idle again
  has an operation and is settled. `describe` gives any row the same line
  whether or not a strip would list it; the terminal's workspace list uses it.
  `agent_view.catalogue_name(view, strand)` is the catalogue entry a strand's
  configuration names (`ModelIdentity.provider`), the owner's own name for the
  model, where a row's `model` is the upstream identifier; the web header and
  its cards word the model with it.
  Its internal `listed_count` uses the same membership predicate without
  constructing display lines, for hosts measuring geometry. The roster test
  compares that count with `lines` across every status and active-strand choice.
- `notice_words` (`sent`, `outcome`, `done`): the closed table that words a
  command's outcome for the footer, `Goal pinned`, `Denied`, `Queued for the
  next turn`, so no wire name is a notice. `reviewer_status.lines` words the
  advisor row `watching <strand>` and cuts a sub-agent's brief to its first
  sentence; `without_idle_advisor` is the page's filter.
- `decisions` (`from_ledger`, `strands`, `words`): the approval decisions the
  approval ledger holds, with the author, the verdict and the strand the
  request was raised on (from the pending cell the capture held, or the
  record's own scope when the page read `escalations_decided`, whose answer
  arrives as `LookedUp(records, [])`). `turns.with_decisions` places each as a
  `turns.Decided` piece by the register sequence that committed it, which
  storage numbers from the same counter as transcript entries. With no
  decisions to place it preserves the existing pieces and list spine, avoiding
  a full transcript traversal on every render.
- `approval.Review.raised_at` (protocol-change/126): `Option(Int)` Unix ms from
  the local record's `raised_at`; `None` for an older record and for a remote
  child's request, and a negative or mistyped value is `None` and does not fail the review.
- `approval.Review.call`: `Option(String)`, the provider's id of the tool call
  the question was raised for (the escalation scope's `callId`), joined by the
  web lane to `turns.Step.call` so a held call says `needs approval`.
- `approval.wants(tool)`: the fixed words for what a request asks to do
  (`run a command`), shared by the cards.
- `approval.Review.remote`: a child's request on another orchestrator
  (protocol-change/089), decoded from a `remote-escalation/{orchestrator}/{id}`
  cell holding the protocol's record. Its `id` is `<orchestrator>/<id there>`,
  its `seq` is the other orchestrator's, and its permission is only the grants
  the spawner's ceiling admits (`outside` keeps the rest). `approval.asker`
  words `child @ orchestrator` and `approval.outside_lines` the withheld grants
  with their reason; both are session text for the caller to draw as text.
- `snapshot_view.lookup_keys(id)`: the registers an exact `escalations_get` of `id`
  may be answered from. An id holding a slash may be a remote child's request,
  so it names `remote-escalation/<id>` as well as `escalation/<id>`; the daemon's
  gateway reads the same list, and `lookup` accepts a cell under either key. A
  lookup that read only `escalation/` reported every answered remote request as
  missing, which wrote the `Decisions not available` line.
- `cache_miss` (a miss reconstructed from two usage rows, and the TTL
  outlook the rows prove) and `cache_watch.Ledger` (which rows may be
  compared: `admit`, `settle`, `capture`, `observe`, `forget`, and `shown`,
  which suppresses the outlook while a strand runs): the prompt-cache rules
  both hosts draw.

`shared_set`: one setter per `Shared` field that three or more sites set. A
reducer that changes one field pipes the record through the setter instead of
writing `Shared(..shared, f: x)`: `Shared` has about ninety fields, and each
record update cost erlc roughly 10 ms (`tui/CLAUDE.md` has the measurements).

The shared step. Every function here takes and returns `model.Shared` alone
and reads no host state; a host stores each result and applies what it
recorded (the terminal through `tui_model.hold_shared`, `run_shared` and
`inbound.run_settled`).

- `model.Shared(socket, recorder, source, replay_source)`: the session
  state, what a host needs to show a session and act on it (what the daemon
  said, what was sent and not yet committed, the reads in flight, the
  presentation revisions), and four host handles typed by its parameters:
  `channel` is `Option(session_channel.Channel(socket, recorder))`,
  `replay_state` is `attempt_replay.State(socket, recorder)`, `inbox` and
  `replay_inbox` are `inbox.Inbox` values keyed by `source` and
  `replay_source`, and `recorder` is `Option(recorder)`. The inboxes have
  separate source parameters because the terminal reads them from
  differently typed subjects. The terminal binds the four in
  `tui/model.TerminalShared`. Its types are `Peer`, `Interrupt`,
  `SubmissionSource`, `UnconfirmedSubmission`, `ConnectionBacklog`,
  `GoalReport`, `ReturnedDraft`, `GoalObservation` and `SurfaceFact`.
  `Shared.outbox` holds the `step_effect.Effect` values a call decided,
  newest first, and is empty between calls. Four fields record what a call
  means for a host's editors and surfaces, so that the call need not write
  them: `drafts_sent` counts the composer drafts the lane has sent,
  `queue_notices` holds `queue_request.Notice` values (`Refused(reason)`,
  `Dropped(message)`, `Received(owner, namespace, document)`, `Saved`,
  `Unknown`), `goal_observations` holds `GoalObserved(board)` and
  `GoalUnavailable(reason)`, and `surface_facts` holds the `SurfaceFact`
  values the folds and the commands recorded (`WorkspaceSwitched`,
  `SessionSynchronized`, `ModelsListed`, `OutlookCleared`, `NotesArrived`,
  `JobsReplaced`, `LookupAnswered`, `ApprovalSettled`, `ApprovalsPresented`,
  `QueueRowsCaptured`, `HistoryReleased`, `AgentMessagesCaptured`,
  `GoalReleased`, `ConnectionLost`, `ReplayAdopted`, `InterruptRequested`,
  `ReviewAnswered`, `DraftTaken`, `TranscriptCleared`, `LookupRequested`).
  The three lists are empty between calls. `Shared.answer` is the words of
  the daemon's latest reply to a command the lane sent (an acknowledgement,
  a refusal, a lost reply), which `lane_fold.apply_channel_update` writes
  beside `notice`; `notice` is replaced by any event and `answer` only by
  another reply, and a refusal of a read the host issued itself (`session_channel.is_read`,
  `history`, `escalations_get`) is not one. The terminal reads `notice`; the web page reads `answer`.
  `build_notice` is the
  build-mismatch lines the host computed when it adopted a daemon, which a
  cut splices in; the builds themselves are the host's, because
  `host/build_identity` reads the environment. The writers are
  `append_system`, `append_error`, `append_notice`, `invalidate_transcript`,
  `invalidate_frame`, `mark_activity` (bumps `activity_revision` only),
  `hold_channel` (stores the lane, queues its outputs as `Lane(..)`),
  `record_arrival` (queues `Recorded(..)`) and `record_surface`; the
  readers are `queue_owner`, `queue_namespace`, `active_strand_live`,
  `active_strand_phase`, `active_interrupt`, `is_known_strand`,
  `strand_running` and `presentation`, which builds the
  `transcript_lines.Presentation` the line builders read.
- `step_effect.Effect(socket, recorder)`: the two effects the session
  decides, `Lane(output)`, an output of the adopted lane, and
  `Recorded(recorder, message)`, the recording line for a message that
  arrived with no lane. It is a module of its own rather than part of
  `step` because the record holds a queue of these and `step` imports the
  record.
- `msg.Stamp(now_ms, transport_ms)`: the instant an input is applied at,
  stored as `Shared.stamp`. `msg.Command` is what an operator does to a
  session from any host: `Submit(draft, command, delivery)`,
  `Control(command)` (a session command chosen by a button, which has no
  draft), `Interrupt`, `Stop(strand)`, `Decide(review, choice)`,
  `SelectModel(name)`, `Quit`.
  `msg.Msg(source)` is what a host with no surfaces hands `step.update`:
  `Arrived(List(Arrival))`, traffic to file (`Arrival` is `Frame(source,
  message)` or `Replayed(event)`), or `Input(at: Stamp, event: Event)`,
  one event to reduce (`Event` is `Ticked` or `Acted(Command)`).
- `admission.file_frame` and `file_replayed`: a frame is filed into the
  adopted inbox when its source is that inbox's and refused otherwise, and
  a replayed event is always filed. What a refused frame is, the host
  decides; the terminal offers it to its waiting attempt.
- `outbound`: `send_frame`, `send_via`, `apply_submission`,
  `discard_own_turn`, `waiting_notice`, `mutation_refusal` and
  `mutating_submission`. A sent `ComposerSubmission` empties `attachments`
  and bumps `drafts_sent`; a frame the lane did not send appends
  `queue_request.Refused(reason)`.
- `surfaces`: the `service_*` reads (todo seed, notes, queue, worktree,
  jobs, advisor nudges, block summaries, goal, context), the receivers
  (`receive_jobs`, `receive_goal`, `receive_advisor_nudges`,
  `retire_delivered_nudges` for a pushed entry,
  `retire_nudges_delivered_since_board` for a captured cut, `refuse_goal`),
  the `sync_*` edges with
  `context_refresh_due`, `context_usage_due` (a provider usage row landing on the
  live active strand, at most once per `usage_refresh_interval_ms` of the
  selection's `context_view.State.marked_ms`), `advisor_nudges_action` and `goal_action`, which
  compare two records, and the goal commands `submit_goal_action` and
  `confirming`. A dropped queue read appends `queue_request.Dropped`, and a
  goal board or failed goal read appends a `GoalObservation`. The functions
  that open a surface or read its target are the host's
  (`tui/side_surfaces`).
- `event_fold.apply_event`: one pushed event (streams, tool tails, entries,
  phases, usage and the cache watch, the side-surface replies, schedules,
  skills, models, a returned draft), with the functions it reaches:
  `select_workspace` (the session half of a switch, with `leave_session`),
  `select_model`, `settle_pending_cache`, `send_prompt_to`,
  `expect_own_turn`, `settle_own_turn` and `abandon_interjections`.
- `lane_fold`: `apply_channel_update(shared, update, around)` folds one
  `session_channel.Update` (`reconcile_cut`, `render_cut`,
  `receive_history`, the approval lookup, `apply_request_refused`, the
  acknowledgements, a lost lane); `receive_unlaned` applies a channelless
  message; `apply_replay_change` applies one change of a replayed attempt
  event. `tick`, `receive` and `cancel_unsent` hold the lane and return its
  updates, and `take_replayed` returns a replay event's changes, so the host
  keeps the loop. `Surroundings(worktree, notes, reviewing, wanted)` is what
  the host shows that a decision inside an update reads; `nothing_shown()`
  is a host that shows none of it. Also `request_decisions`, `apply_cut`,
  `service_history`, `request_visible_worktree`, `refresh_worktree`,
  `approval_lines` and `retains_history`.
- `commands.act(shared, msg.Command)`: `Submit` runs `submit`, the refusal
  before encoding, the `ComposerSubmission` marker, the image prompt and
  the dispatch exhaustive over `command.Session`, then
  `release_submission`; `Control` runs `control`, the same refusal and the
  same dispatch with no marker and no `DraftTaken`, so a lane that sends
  its frame moves no `drafts_sent` and a host has no editor to empty, which
  is what a button that fires while the operator is typing needs; the others run
  `interrupt_active`, `stop_strand`,
  `decide_review`, `select_model` and `quit`. `decide` (by ID) is the
  `/approve` and `/deny` arm, and `focus` and `load_strand` are the second
  and third units of a strand switch, after the lane's `cancel_unsent`.
- `generation_rate.State` owns one request clock and latest measured rate per
  strand in `Shared.generation_rates`. Live phase events and coherent captures
  observe every strand, including background agents. A first capture or fragment
  of an already running request opens a partial window, which can show elapsed
  observation time but cannot divide the full output count. Settlement consumes
  that strand's clock; late fragments and repeated captures cannot restart it.
  Stream identity survives active-only transcript projection, so a lagging
  capture cannot upgrade a partial window. Fresh captures observe phases after
  retiring recorded streams. Focus only selects the reading through
  `model.generation_started_ms` and `model.output_rate_tps`. Roster replacement
  prunes removed strands, and session replacement discards the ledger.
- `step.settle(before, after)`: the shared step's own settle after every
  event, `sync_context`, `sync_advisor_nudges` and `sync_goal` in that
  order. Beside it are a tick's two session units besides the lane's:
  `service_reads`, the eight side-surface reads in the order they share the
  lane's command slot, and `advance_activity_clocks`, which moves the
  activity and generation clocks to the stamp. The terminal imports the
  module as `session_step`.
- `step.update(shared, msg.Msg(source))`: the whole-event entry for a host
  with no surfaces of its own, which is the web view (S5, question 12 of the
  design note). `msg.Arrived([Frame(source, message) | Replayed(event)])`
  files through `admission` and reduces nothing. `msg.Input(stamp, Ticked)`
  runs the terminal's tick less its surfaces, in its order: the activity and
  roster clocks, the drain of every held frame (each lane update applied on
  its own with `nothing_shown()`), `service_reads`, and the lane's tick with
  its history read; it then settles against the record it started from and
  drops the facts such a host has no surface for (`forget_surfaces`: the
  surface facts, queue notices and goal observations; a returned prompt is
  the prompt's last copy, so it stays in `returned_drafts` for the host to
  take and empty, as the web view does for the composer's element). The
  terminal's block-summary read is left out, because the daemon may run a
  summarizer for a label. `Input(stamp, Acted(command))` runs `commands.act`
  and settles, and leaves the command's facts for the host to read
  (`DraftTaken`) before it calls `forget_surfaces`. A tick with no lane
  drains nothing. The result is the record and the effects, oldest first.
  The terminal does not call it; `step_test` holds it to the terminal's
  order. `step.new(strand, session, stamp, inbox, replay_inbox)` builds the
  record such a host starts from, with no lane and `peer: Disconnected`;
  the host adopts a lane with `hold_channel` and sets `peer` to `Attached`.
  `step.focus(shared, strand, stamp)` is the same host's change of strand:
  the terminal's `switch_active_strand` less its surfaces (`cancel_unsent`
  with each update applied, `commands.focus`, `commands.load_strand` with
  `nothing_shown()`), settled against the record it started from and with
  the surface facts dropped, returning the effects. The caller checks that
  the strand is listed and not already active.
  `Shared.ended` is why the adopted lane failed, set by the lane fold; the
  terminal never reads it and clears it when it adopts a lane. The step's
  functions are `@internal`, so they are not in `gleam export
  package-interface`; the hosts in this repository call them, and R6's check
  of the imports is what covers them.
- `queue_request.State` (the queue editor's lane correlation),
  `agent_messages` (provenance-checked inter-agent sends),
  `attempt_replay.State(socket, recorder)` (the two-slot replay of recorded
  lane updates) and `completion_summary.State` (an operation's completion
  evidence) are the pieces the record holds that came with it from the
  terminal.

- `trace_view.fold(records)` folds a strand's records, as a branch holds
  them newest first, into the session's `code_mode` programs, oldest first:
  each with a closed `State` read from the result's `status` word (`Running`
  while it has no result), a label (the `program_path`, else the text of the
  program's leading `//` comment after any imports, else `Program N`), a result
  excerpt, the `within_ms` the call named, a closed `Vetting`, `detail` (the
  result's own `detail`, the compiler's diagnostics or a run's reason, kept
  apart from the excerpt, which for a failed build is the sentence written for
  the model; the web Trace tab draws `detail` and `budget_words`, the terminal
  keeps `excerpt` and `budget_line`), and `calls`, the
  rows of the protocol-change/060 call record the result carries (`CALLS · …`
  and one row per call, from `transcript_lines.call_section`; nothing for a
  running call or a result with no readable record). `newest(records, strand)`
  is the terminal's form: one strand's newest program from a window that holds
  several strands, in entry order whatever order the records arrive in, with
  `source`, the program's opening twelve lines numbered. `state_title` words a
  state as the transcript's failure block does (`compile error`, `refused by
  vetting`), and `state_word` is the web's. `first_call` is a program's first
  call row, else its label. Bounded: `max_programs` 12 (older ones counted in
  `omitted`) and `max_characters` 160 per label and excerpt, both single-line
  and free of control characters. Both hosts draw it: the web view's Trace pane
  from `fold`, the terminal's Trace tab from `newest`. Portable, no externals.
- `changes_view.fold(records)` folds a strand's records, as a branch holds
  them newest first, into the board of the session's own edits: the files
  the successful `fs_edit` results named, each with the diff the result
  reported as rows of a closed `Kind` (`Hunk`, `Added`, `Removed`,
  `Context`) and the `+` and `-` totals, and the successful `fs_write` calls:
  a write reports no diff, so its file is one hunk whose every line is added,
  from the call's `content` argument, with `origin: Written` and the words
  `written · 23 lines` (`counts_words`) in place of counts. A file that was
  also edited is `Edited` and counts both. It reads no worktree, so it is what
  the agent wrote in the window and not the state of the tree, and it says so
  (`label`). It is bounded (`max_files` 24, `max_file_rows` 200, `max_rows`
  600, `max_row_characters` 240) and every cut is counted. The web page's
  Changes section draws it; the terminal's `/diff` still reads the worktree.

- `session_summary.jobs(board, strand)` and `session_summary.viewers(captured)`
  are the Session summary's two rows that a read or the presence roster
  supplies. Jobs are the `live_jobs` board for the strand asked about, its
  lines cut to `max_job_rows` with the rest counted, or `Unread` when there is
  no board or it names another strand (never a count of zero). Viewers are the
  cut's presence rows grouped by principal, at most `max_viewer_rows`, each
  with its role words, how many pages (attachments) it holds and whether one is
  the host's own; `total` still counts attachments. Whether a host shows the
  viewers is the host's choice: the web page shows them on an operator's page
  only.

`turn_ledger` keeps a closed turn as what a page draws of it instead of its
records (protocol-change/071). `seal_all(groups, after, records, strands)`
closes the turns a host holds whole into `Sealed`: the pieces with the fold
closed, the `fold_budget.Weight` (the fold's rows capped at `fold_rows`), the
first record's sequence and parent, the last record (`end`, an `Anchor` of
identity and sequence, which is the next turn's first record's parent, or the
newest record when no open turn follows, so `after` names the turns that stay
open) and the `changes_view`, `trace_view` and newest tool result the turn's
records carried, and `bytes`, about how many bytes of text the summary holds
(`fold_budget.sealed_bytes`, 16 MiB, is the budget a host holds closed turns to
beside its rows). A lead's divider is keyed `work:<first seq>.0`, not by the
window's start. A turn is sealed once nothing more will be added, which the
records cannot always say (an operation can lag the record that opens its turn,
and a turn can go on with no new input); records that arrive after a sealed turn
with no input of their own are read as the end of a turn whose start the host
does not hold and the whole turn is sealed again in place of the partial one
(module doc, "When a turn is sealed"). `older`, `completed` and `steps` take what a scan has read so
far and a `Source` (`Readable | Exhausted`) and say whether it is enough:
`older` for ten whole turns below the host's oldest, `completed` for the turn a
window began inside (`Whole(sealed)`, or `Partial` when the scan ended before the
turn's input, which closes nothing), `steps` for the newest `fold_rows` rows of one turn's
steps (`Steps(items, unread)`; `unread` is the cut's and, when the read stopped
before the turn's input, the divider's count less the steps shown). `lead_end`
is where the blocks before a window's first input end, which a read of the rest
of that turn starts from. `changes_view.append` and `trace_view.append` join the
boards of two stretches so a host can fold each turn once. `turns.Reading` is a
fold the reader opened whose steps are not here yet.

`fold_budget` decides how many rows a host that retains what it draws spends on
turns: `weigh` costs one turn's blocks (its closed rows, and the rows its fold
would add), `fit` takes the weights newest first with the open folds and the
limit and says how many turns fit and which open fold must draw fewer steps, and
`draw` empties a closed fold's items and cuts an open one's to the newest that
fit. It is pure and portable, and the web view's `component.held` is its one
caller (protocol-change/070); `newest` and `item_rows` are public so a host that
reads a fold's steps keeps no more than a page draws.

`block_summary.has_labels` distinguishes presentation from read bookkeeping:
stored or live values count, while wanted/asked keys and refused reads do not.
Empty text and unbound live generations still count. When it is false,
`turn_labels.apply` returns the original pieces without UUID lookups or rebuilding
the lane. With labels present, the existing replacement path runs unchanged.

`turn_labels` draws the summarizer's labels on the finished pieces
(`apply(pieces, labels)`): each reasoning row of a `Plain` block or a `Work`
item whose content block has a label (`transcript_lines.labels_for`: the stored
label, or the live label carried over to the entry's first long reasoning block)
becomes a `SummarizedReasoning` row, with the row's key and the block's full
text (`thoughts`) unchanged. It is applied when the lane is drawn and never
stored in a piece, so a label that arrives after a turn was sealed
(`turn_ledger`) or after a fold's steps were read shows with nothing re-sealed.
`keys(pieces)` lists the long reasoning blocks of the same pieces for
`block_summary.want`. `step.update`'s tick runs `surfaces.service_block_summaries`
for a host that has marked blocks wanted.

The remaining modules are the pieces those decode or fold through:
`approval` (exact escalation decisions), `advisor_history` and
`advisor_pending`, `block_summary` (summarizer labels), `command` and
`skills`, `composer` (the rules for showing pasted text, and the composer's
attachment list; it also recognises the memory context the daemon attaches to
a run, `memory_context_lines`, and folds it in `transcript_text` to `memory
context (n lines)` beside the `[loom]` injection collapse, and owns the
attribution lead and fence `client/memory` builds its text from), `context_view`, `file_read_view`, `goal_view`,
`live_jobs`, `notes_view`, `pasted_image`, `queued_input`, `remembered` (what
the session remembers for its operator, protocol-change/073: the board's total
decoder, the words both hosts use for a row and `Forget`, the request a forget
becomes; `Shared.remembered` holds the last board and `remembered_refresh` is
the page's owed read, serviced by `surfaces.service_remembered_read`;
`remembered.row_words` numbers a board's rows for the terminal's `/permissions`
listing and `remembered.at` resolves a row to the `Forget` it names);
`Shared.remembered_listed` is the board the last typed listing printed, the one
a typed `forget <row>` names a row of, so a page's silent poll can never move
the rows under a number the operator typed; only a `conflict` refusal of a
forget owes a fresh listing, and leaving or adopting a session clears both
boards through `shared_set.remembered_reset`),
`stream_identity`, `text_hygiene`, `todo_board` and `tool_activity`, and
`worktree_view`.

## Relationships

- **Depends on**: `core` (json, codec, entries, messages, ids, todo_list),
  `machine` (`codec`, `operation`, `strand` for decoding register cells),
  `gleam_stdlib`. Nothing else, by R6.
- **Depended on by**: `tui`, the terminal host, and `web_view`, the second
  host: the Lustre server components the daemon serves with `loomd --ui`,
  which run the shared step (`step.update`, `commands`, `model.Shared`) and
  draw from its record with `transcript.branch_blocks`, `turns` and
  `agent_roster` (ADR-014 and its addendum). `client` depends on it at
  runtime too, for the
  `connection_event.Message` its web-view relay sends and the
  `snapshot.Expected` its page socket builds, and its tests drive both
  hosts' lanes.
- **No module here imports `tui`**, and none may: the package is below the
  terminal in the dependency graph. A terminal type the shared step would
  need is cut at a type parameter (the four handles) or left in the
  terminal, with the step receiving it as data (`Shared.build_notice`) or
  from the host at the call (`lane_fold.Surroundings`).

## Traffic

None of its own. The package defines no actor, message or register. It
decodes the ClientGateway protocol (spec Part 1.6, `docs/client-protocol.md`)
frames a host hands it, and the frames it asks the host to write are
`subscribe`, `snapshot_next`, `catch_up`, `history`, `escalations_get`,
`escalations_decided` (`session_channel.decided`, sent only to an idle lane) and,
through `submit`, the session's mutations. A read-only host never calls
`submit`; the web view's operator page reaches it through `commands.act`,
with any session command a draft names except adding a directory, and its
observer's page holds no command.

## Invariants

- **No host in the package.** No `@external`, no `gleam_erlang`, no
  `gleam_otp`, no transport, file or terminal. R6 gates it at error level.
- **A shared call writes no host state.** Where a fold or a command used
  to write a host's editor, overlay or footer, it records a fact
  (`surface_facts`, `queue_notices`, `goal_observations`, `drafts_sent`,
  `returned_drafts`), and the host applies the facts after the call, in the
  order recorded, before the next update. A host that holds a result
  without applying its facts leaves them for a later call to apply against
  the wrong earlier state; the terminal's `tui_test/stepping.step` checks
  that every list and `Shared.outbox` are empty after each step.
- **Every output names the handle it acts on.** A frame decided against
  one socket is written to that socket even if the host has replaced the
  lane since; a note goes to the recorder it was decided under (ADR-013,
  phase 1 and phase 2 S3).
- **The lane reads no clock.** Every transition that sets or checks a
  deadline takes `now` from its caller.
- **One request owns the wire.** A mutation is issued at most once and a
  lost reply becomes `UnknownOutcome`, never a retry (the protocol model in
  `protocol/models/terminal-attachment/` checks this).
- **`step.update` runs the terminal's units in the terminal's order.** The
  terminal does not call it, so nothing in the terminal's tests would fail
  if the two compositions drifted; `test/step_test.gleam` spells the
  terminal's tick over the shared record (the activity and roster clocks,
  the drain with each update applied on its own, `service_reads`, the lane's
  tick with its history read) and holds `update` to the same record and the
  same effects, and pins the drain before the reads. A change to the
  terminal's tick order (`tui/tick`) is a change to `update` and its test.
  Its tick leaves out the block-summary read, and a tick with no adopted
  lane drains nothing and keeps the frames, because the terminal's tick
  would read them as the preview peer's traffic.
- **`next_due` is exact.** A `tick` before the reading it names changes
  nothing and a `tick` at it acts; a host that sleeps until it can never
  miss a refresh or a deadline. The property test in
  `packages/tui/test/session_channel_property_test.gleam` checks it after
  every generated step (N1).
- **`Captured` is the only update that replaces the projection.** A host
  that draws anything else from a partial transfer is drawing a cut that
  was never validated.
- **The line builders read a `Presentation`, never a host's model.** A
  new input to a line builder is a new field on `Presentation`, filled by
  every host.
- **`markdown.parse` is total, linear and shallow.** Every input yields a
  tree, no character is scanned more than a fixed number of times, and
  the tree's depth is bounded, because both hosts parse every answer the
  agent writes and the terminal parses a live answer again on every delta.
  A new lookahead scan must say why the text it reads is text no other
  scan reads, as the label, reference and bare-link scans do in their
  comments. `markdown_test` holds hostile inputs sized so that a quadratic
  parser would miss EUnit's time limit.
- **Agent prose renders as Markdown in both hosts.** An answer, reasoning,
  a `ToolDetail` row, a sub-agent's report, an advisor's body and a peer's
  message are Markdown wherever their body is shown; prompts, tool calls,
  results and patches are not. The line builders put agent prose in
  `ToolDetail` rows (a peer message, an expanded `agent_wait` report) so
  the terminal's rule is one speaker set; the web view's result, nudge
  and peer cards draw their bodies as Markdown too.
- **`strand_framing` owns the Agency's framing strings, and `strip` runs only
  for a stored `StrandOrigin`.** `client/agency` builds `frame_message`,
  `frame_brief` and `child_notice` from them, because `client` depends on
  `session_view`. `strip` compares exact strings built from the origin's own
  strand, anchors a brief's trailer on the last foot plus opening line and the
  closing marker at the end, and returns any text that is not exactly the
  framing whole. Text never selects the strand rendering: a framed text under
  origin `None` or in a tool result stays ordinary input.
- **`turns` keys a turn's work by its input.** `Work.key` is
  `work:<input key>`, or `work:window-start` for the turn the window opens
  inside, never the key of the work's first item. The window drops its
  oldest records as new ones arrive, and a key naming the first item would
  change on each such capture, which makes a keyed host replace and redraw
  the whole turn (`web_view`'s `lane_memo_test`).

`protocol.GoalChanged` invalidates the goal's auxiliary observation
(protocol-change/056). `session_channel` retains one owed goal read separately
from transcript capture debt and queued operator intent. It clears the debt
when it issues `goal_get`, so a change received during an older read survives
that reply and causes a subsequent read. Both hosts use this lane, and the
result is a correlated `Auxiliary(GoalSnapshot)`; it requires no host timer.
An automatic read also emits `Submission(Sent)` after the older reply's
updates. The shared surface records its request ID so a correlated refusal
clears the retained goal and marks an open inspector's board as stale, while
the automatic read stays silent in the transcript.

`snapshot_view.queue_halted(view, strand)` derives a known idle strand with
pending rows from one authoritative cut. Ordinary input drains before the
idle cut is exposed (protocol 033), so retained rows wait for an explicit
submission. The helper says nothing about whether a composer may submit.

`GoalReport.ConfirmGoal` carries the mutation's issued request ID, absent
while the command waits behind a read. `outbound.record_sent` binds it
only on the mutation's `Sent` disposition. A board or refusal from an older
background or explicit goal read can update the observation and retire that
read's slot, but cannot consume the queued mutation's report. Success and
refusal settle that report only on its own correlated command reply.

`model.active_queue_halted` derives held input for the active composer while
excluding a prompt already submitting or a running strand. The terminal
wrapper calls this shared decision.

`recall_view` is the single reader of a `history_search` result's `details`.
The decoder is total, a malformed hit voids the record, and the hit text is
drawn with the result speaker, never the Markdown detail speaker. `step_words`
and `transcript_lines` both consume it.

`composer.memory_context_lines` recognises two injectors, the notes index
(`notes_attribution_lead` with `notes_fence`) and the digest a past release
attached (`memory_attribution_lead` with `memory_fence`), which nothing writes
now but sessions saved by that release still hold. A lead and a fence must be
from the same injector.

`proposals` decodes the `proposals_get` and `proposal_decide` board totally.
The push `proposals_changed` only sets `Shared.proposals_refresh`, and
`surfaces.service_proposals_read` sends the read on the next tick. A refusal is
`proposals_notice`, never a transcript row.
A row's `Kind` is `Rule`, `Config` (protocol-change/092, whose `target` is the
configuration's absolute path) or `Unrecognized`, and `decidable` is false for
an unrecognized kind whatever its state. `approve_words(row)` and
`settled_words(row)` word a row by its kind and target; both hosts call them.

## Model test of the history window

`test/history_view_property_test.gleam` drives `history_view` through `statem`
over a store of one strand's records among other strands' (long runs of foreign
sequences, so a page can find none of the strand's records). The model is the
window and the scan as runs of sequences, advanced by a pure prediction; each
primitive step is checked against it field by field and against laws read from
the real states alone (a frozen reader's capture changes nothing, a late reply
changes nothing, an accepted page lowers `before_seq`, a scan never touches the
window, the real bounds of 600 records, 16 MiB, 4,096 records and 32 MiB hold).
A light world reaches the record bounds and a heavy one the byte bounds, and
scripted witnesses show that each bound is reached. `statem` is a dev
dependency here; the source stays portable (`gleam build --target javascript`
succeeds), but tests that mint entry ids with `core/ids` already fail under
`--target javascript` (70 failures before this test, which fails there too; the
cause was not investigated).

## Goal and held-input source navigation

The scoped modules' `## Flow` comments name the local entrypoints and helper
order. `surfaces` declares `NudgeAction` and `GoalAction` before the reads and
reducers that return them. `session_channel` places `flush_queued` before
`flush_queued_read` and `read_changed_goal`, matching their priority in
`send_queued`, and documents the actual private `Phase` constructors and
guards beside that type.

A frame the lane cannot send yet waits in the slot for its kind:
`Channel.queued` holds one operator mutation and `Channel.queued_read` one
read. Automatic reads overlap the first capture after an attach, so a shared
slot let one refuse the operator's prompt (ADR-010's addendum). `has_unsent`
and `cancel_unsent` concern the mutation only.

Keep the field owners explicit: `Channel.goal_refresh` is `Idle | Due`
invalidation debt; `Shared.goal_refresh` is `worktree_view.Requested | Settled`
surface scheduling. `Shared.goal_request` names an issued command, while
`ConfirmGoal.request` names the mutation that may settle the pending report.
The [delivery reading guide](../../docs/architecture/delivery.md#reading-the-held-input-and-goal-paths-in-gleam)
explains the relevant Gleam idioms and traces an older reply, a later notice,
a queued mutation and a correlated automatic read refusal in both hosts.

## Session insights (slices 1 and 2 of `docs/design-notes/session-insights.md`)

`session_view/insight` and its submodules are the pure part of session
insights: records in, prompts out, model answers checked, facts and state worked
out, brief lines checked. Slice 2 added to them the changes that
`protocol-change/135` section 12 lists as D1 to D12: the spend rules, the brief's
number, model and `since` map, the shared bound for ends and gaps, the cap on
what a part adds, the exact-value mask, the set of known principals and the byte
limits. The daemon's machine (slice 2) calls these and stores what they return. Nothing in them reads a clock, a store or a socket, or
starts a model request. The machine, the storage, the read, the pacing and the
views are later slices. The modules hold no `@external`, as R6 requires, and
their suites run on both targets except `insight_entry_test`, which mints entry
ids. `scripts/session_view_insight_js.sh` runs every other `insight_*` suite on
JavaScript from `scripts/check.sh`, in a throwaway package under the ignored
`build/` directory (removed on exit, interrupt and termination, and not read by
`make doc-check` or `make lint`), because the rest of this package's suite does
not run there and gleeunit has no filter. With no JavaScript runtime it prints a
`SKIP` line, which `.github/scripts/skip_census.sh` turns into a failure in CI.
`insight_json_strings_test` lives in this suite for a reason: the cells are read
back with `core/json`, whose own test package has no JavaScript gate, and it holds
strings with 20,000 escapes of each kind on both targets, because the parser's
string scan has to be one self-recursive function to run in constant stack on
JavaScript. The worst fact is read back on both targets for the same reason.

- `insight` holds the limits the submodules share (13,000 and 6,000 characters
  for a part, 60 and 15 facts shown, 320, 160 and 160 characters for fact text,
  claim text and quote, the line limits, the budgets).
- `insight/record`: `Record(id, parent, seq, ts, body)`, `Body` (`Said(source,
  blocks)`, which keeps the stored text blocks apart,
  `Responded`, `Returned`, `Compacted`), `Source` (`Human`, `Peer`, `Strand`,
  `Trigger`, `Unknown(Frame)`) and `Frame`. `routine_notices` lists how the
  notices that repeat standing configuration begin (`[loom] scheduled
  heartbeat`, `[loom] idle heartbeat:`, `[loom] triggered project rule`); a test
  in `client` holds it to their producers. `lineage(entries, leaf, known)` walks
  parent links from a leaf, so an abandoned branch is never read, and returns
  `Lineage(records, walked, reach)`: the records, the id of every entry it
  passed (including the kinds that make no record, which is what tells whether
  a stored leaf is an ancestor), and `ReachedRoot` or `Cut` (a missing parent
  or a loop). A `Cut` walk is not a lineage and the machine uses none of it.
  `of_entry(entry, known)` reduces one entry. `known` is a `record.Known`, built
  by `record.known(set)` from the principals this daemon holds
  (`access_principals`), and it never holds the empty id or an id over 128
  bytes. A human origin makes a `Human` source only for a principal in it, and
  any other becomes `Unknown(PlainFrame)`, so no claim can rest on it. A relayed
  session passes `record.no_one()`. The same `Known` goes to
  `assemble.Stored`, because a session that moves here carries the first
  daemon's claims. It is a type of its own so that it cannot be swapped for the
  set of lineage entry ids. The author comes from the stored `Origin` and never
  from the text.
  The frame is read only for a message with no origin (memory and notes
  context, a `[loom] ` rule or heartbeat, an advisor frame, a job notice).
  Reasoning blocks and images do not exist in a `Record`.
- `insight/sent`: `of_blocks(blocks)` is the one function that reduces a
  human-origin message to `Words(part the person sent)`, `AskAnswer` or
  `FixedText(RetryRequest | ReviewVerdict)`. Each block is reduced on its own
  and the results are joined. An answer to an ask has no words, a skill command
  keeps only the lines before the first `Skill instructions from ` line, the
  ACP bridge's `Attached` and `Referenced resource` blocks are set aside
  (`attached`), and the web's retry text is recognised by its stored wording. The
  web's review prompt is recognised only by its exact first line (`review_rest`:
  alone, or with ` Verdict: ` and a verdict word) followed by nothing or a blank
  line and a section heading. What follows is `ReviewPrompt(rest)`: rendered,
  marked, never claimable. `web_view/test/insight_stored_text_test` holds the
  constants to the web's. Render and the claim check both call it. A queued
  ask answer whose first line was edited is a known gap.
- `insight/mask`: `text(policy, s)` masks vendor-prefixed keys, URL userinfo
  (one linear pass, ending at the first `/`, `?` or `#`), every credential value
  to its own end, any private-key block including PGP, 32-character runs with
  digits (not a UUID, not a 40- or 64-hex digest unless a hard word precedes
  it), emails (not `git@` or `pkg@1.2.3`), private IPv4 ranges, private suffixes
  and the host labels the `Policy` names (never hard-coded). A word is *hard*
  (`password`, `api_key`, `encryption_key`, `signing_key` and the rest of
  `hard_parts`; `PRIMARY_KEY`, `FOREIGN_KEY` and `map_key` are not), *soft*
  (`token`, `auth`: a number or an identifier is kept), a header
  (`Authorization`, `Proxy-Authorization`, cookies: to the line end) or the
  `Bearer` scheme. A quoted value ends at its closing quote on the line, escaped
  or not. A key at the start of a line takes an unquoted value to white space; on
  a shell line it also ends at `;`, `&` and `|`. Flags (`--password X`, `-u`,
  `--user`, `-pSECRET`; never `--no-`), a key with its value on the next deeper
  line and `|` or `>` block scalars are handled. A hard value that is a declared
  type is kept, a name ending `_env`, `_file`, `_name`, `_path` or `_var` is a
  pointer whose value is kept unless secret-shaped, and `==` and `=~` compare.
  Also read: an element named by a hard word, an indexed key, a table or list
  after a hard key (strings masked, shape kept), `sshpass -p` and a registry
  `login -p`, a netrc `password`, wallet seeds (labels, `lncli` banners, a bare
  line of 12 to 24 short lowercase words) and "the password is x". `without_keys`
  and `without_banners` read the whole text, `line_rules` reads lines, and
  `secrets` reads tokens. `bounded(policy, text, head, tail)` is what `render`
  calls: a text over 96 KiB has the whole-text passes run, is cut to a head (at
  a line boundary, at a space, or before its trailing run of credential
  characters, masked as a text that ends there, with `cut_mark` standing for the
  rest) and a tail (from the first line that is neither blank nor indented, or
  none), and is joined with `omitted_marker_start` and a count of bytes. `Policy` is built from `default` with
  `with_hosts`, `with_home` and `with_secrets`. It masks before the clip.
  `with_secrets(policy, values)` adds the exact values the daemon holds
  (`insight/exact`): `known_values` is the first step of `text` and of
  `bounded`, before `at_home` and before any cut, so no shape rule has changed
  a value before it is matched and no cut splits one. It removes each value
  raw, JSON-escaped (with and without `\/`), percent-encoded (both hex cases,
  space as `%20` or `+`) and as base64 (both alphabets, three alignments, the
  fixed characters of each, and the padded and unpadded end), as one
  Aho-Corasick automaton over bytes that is built once, so the work is linear
  in the text. Matches that overlap are joined, so nested and overlapping
  values leave nothing. A value is matched without the whitespace around it and
  as it is. A value under 8 bytes or of one repeated character is
  counted (`secrets_skipped`, `skipped`) and not matched. More than 128
  distinct values (`TooManyValues`), a value over 4,096 bytes (`ValueTooLong`)
  and values over 16,384 bytes together (`ValuesTooLong`) are refused with a
  number and never a value. The one total is over the distinct patterns the
  values are matched as, checked before any form is written: a value with
  whitespace around it is two patterns (without it and as it is, both kept: a
  space at the start or at the end shares a base64 character with the value and
  the trimmed pattern leaves it, and a newline at the end adds only the `o` and
  `=` of the newline and the padding), a value and the same value with a newline share the trimmed one, and a
  value that is not matched (too short, one repeated character, only whitespace)
  has none and counts nothing. A `[secrets]` command's output loses one trailing
  newline, so its value is normally one pattern. Text with no match is returned
  as it was.
  **`mask.sending(hosts, home, values)` is the one function that makes the mask
  a request is built under**, a `mask.Sending`, and it returns `Error` when the
  values are refused, so there is no weaker mask to fall back on. `render.parts`,
  `coverage.unread_parts` and the prompts accept only a `Sending`, never a bare
  `Policy`; `mask.policy_of` gives the `Policy` to `text` and `bounded`.
  `Policy.secrets` holds the automaton in a closure, so printing a policy shows
  a function and never a value; nothing reports a value or a form. Not matched:
  values split across lines or part of a longer secret, shell, hex and HTML
  forms, non-ASCII written as `\u` escapes, a percent-encoding that writes `/`,
  `+`, `=`, `:` or `@` bare, the base64 characters that are partly the bytes
  outside the value (at most four bits of the value at each edge, never a
  whole character), and a value that itself contains `[secret]`. Shapes left out are
  listed in section 4.1 of the design note, among them Docker's `ENV NAME value`
  (a space as separator, not masked) and `let secret = secrets.resolve(entries)`
  (a call whose value is masked). A tail can start inside a bracketed list whose
  items have no indentation, when its key is above the cut; a long text with many
  unclosed quotes can take seconds; and masking can remove evidence (a hard word
  matches inside a longer one, so `password_reset_test: FAILED`, `invalid
  credentials: user not found` and `secretName: db-creds` lose their values, a
  seed label hides the lines after it up to a blank line, and `machine` can start
  a netrc entry), which section 10 of the design note should measure.
  `rpcpass` is a hard word. Tests: `insight_mask_examples_test`,
  `insight_mask_classes_test` (through `mask.text`), `insight_mask_generated_test`,
  `insight_mask_bounded_test` (every shape at every line around both cuts) and
  `insight_mask_test`.
- `insight/render`: `parts(records, covered, policy)` returns `Part`s of
  `Rendered` records with request-local ids (`r1`, restarting in each part), the
  `Label` from the origin, clipped and masked text, `claimable` (the sent part
  of a person's message, or the agent's prose; attached blocks render after it,
  marked, and are never claimable) and `before` (the nearest agent
  prose before a person's message, with its entry id). A covered record that
  nothing later needs is not drafted. A part closes before a
  record that would pass 13,000 characters, and before a person's message once
  it holds 6,000. `line`, `label_words` and `clip` are the pieces a request
  uses.
- `insight/repeat`: the repeated-paragraph rule. Units are paragraphs and list
  items of 40 or more normalized characters. It applies only to the agent's
  text, saved notes, sub-agent reports and messages with no origin. It never
  applies to another tool result or to a person's message. The seen set is exact
  text and is rebuilt from the lineage.
- `insight/fact`: `Fact`, `Claim`, `Kind`, `Basis`, `Rel`, `Link`, `Says`
  (`Says(text, why)` or `Withheld(author)`), `Author` (`ByAgent`,
  `ByPerson(name, principal)`, `BySubagent`, `ByTool`, `ByAttachment`,
  `ByOther`; `bounded` holds the byte limits), `Act`, `Accepts`.
- `insight/answer`: the model's answers, kept as strings, never stored:
  `parse_extract`, `parse_brief`, `extract_of_json`, `brief_of_json`. They are
  total, skip and count malformed items, and refuse an answer of the wrong
  shape.
- `insight/validate`: `extract(answer, part, context)` gives `Validated(facts,
  claims, drops)`. A withheld fact's author is found in the words the record's
  author wrote first, then in the rest of the rendered text (a person's message
  holding the quote only there means `ByAttachment`). `quoted_author(record,
  quote)` is the same reading for one record, with no byte limit applied. It enforces the section 4.3 rules and sets the basis from
  the records: `result` only for the `evidence_tools` allowlist (`bash`, `grep`,
  `fs_read`, `fs_edit`, `fs_write`, `job_poll`, `working_directory`; not `code_mode`
  or any extension tool). A claim's repair stays within one principal. `cited` is the citation repair. `drops.Drops` has one counter for
  each reason.
- `insight/state`: `work_out(facts, lineage)` gives `Derived(fact, Standing)`
  with `Current`, `Closed(rel, by)`, `ClaimedClosed(rel, by)` and
  `Reopened(rel, by, corrected_by)`. A link closes a blocker or caveat only when
  the newer fact's basis is a tool result, and a blocker whose settler any fact
  on the lineage `corrects` is `Reopened`.
  `shown_for_request` picks the newest 60 open blockers and caveats and the
  newest 15 other live facts, `not_rechecked` keeps "not rechecked since", and
  `counts(records)` counts failed responses and a bare "continue" straight after
  one.
- `insight/prompt`: `extraction(part, earlier, sending)` and `brief(facts, lines,
  sending)`, each taking the `mask.Sending` of a request. The brief request
  takes `Derived` facts only, so it has no slot for a claim or a person's
  message, and it skips a fact whose words were withheld. A withheld fact in the extraction
  request names its author as "A person wrote" for every person, never by the
  stored name, because after a move that name can be of someone this daemon does
  not know. The extraction request
  carries `part_limit_rule`: save at most 60 facts and 30 claims, blockers and
  caveats first.
- `insight/brief`: `check(answer, facts, names, at, records)` checks every
  line and applies the line limit. The stored brief holds only lines the model
  wrote (no row that code adds, no `from`), and the cards build a row for every
  open blocker or caveat that no line cites, so a cut or dropped line cannot
  hide one. `changed(line, facts)` is "changed
  since". `line_limit` is 11 plus one per 25 records, from 14 to 32. A line is
  also refused over 1,600 bytes or holding a control character that JSON writes
  as six bytes (`line_too_long`; `insight.long_escapes`). The longest a line is
  written is 2,399 bytes (399 CR LF pairs and a quote with marks), and the worst
  brief is 119,558 bytes in a cell of 122,880. A `Brief` holds `number`,
  `model` (1 to 128 bytes) and `since`. `stamp(checked, previous, number,
  model)` sets them and is the one place `since` is computed (`since_map` is
  private): for each fact a line cites, the previous brief's value when a line
  of the brief numbered `number - 1` cited it in the same standing
  (`Line.states`, compared in full), else `number`. A missing or
  differently numbered previous brief makes every fact new, and more than 384
  facts are refused (`TooManyFacts`, unreachable from `check`). `line_since`
  is a line's largest value. The rule and its
  induction are `protocol-change/135` section 8; `insight_since_test` keeps an
  independent oracle and a model test of readers marking at any time, and counts
  that its histories produce lines that are not new.
- `insight/spend`: the one owner of the budget's arithmetic. `reserve(spent,
  limits, share, cap, prompt_bytes, configured_output)` makes the one opaque
  `Reservation` a request may be sent under, or refuses with a typed reason
  (`PromptBytesOutOfRange`, `ConfiguredOutputOutOfRange`, `ExceedsCeiling`,
  `AlreadyReserved`, `OverLimit`; nothing is clamped). `Cap` (`CapSent |
  CapNotSent`) is the dialect's; for `CapSent` the output is the smaller of the
  share's insights cap and the entry's own maximum, and `send_limit` is that
  number, which is also what `tokens` reserves. The machine stores
  `stored(reservation)` and sends with `send_limit(reservation)`.
  `settle(spent, reservation, attempt)` takes the share and the amount from the
  reservation and refuses (`NotHeld`) a `Spend` that does not hold it. The
  charge is as reported for an answer with a complete report, but the
  reservation for a complete report of zero or less (a figure below zero counts
  as zero), at least the reservation for a `Partial` report (counts the provider
  did not mark complete) or `Unreported`, nothing for a request proven not billed
  (`Rejected`), and `max(reported, reservation)` for any other failure.
  `recover(spent)` charges each reserved share in full at every machine start.
  `Basis` (`Enforced | Estimate`) says whether the reservation is an upper bound;
  only an `Estimate` can undercount. `start_limits(cap, output)` refuses an output
  below 1 for either dialect, as `reserve` does, and adds twice the configured
  output for an estimate; `grant` adds the standard amount and both refuse past
  20,000,000. `insight_spend_test` runs histories of one configured output (below
  1, around both caps, around the ceiling, and 32,000, 64,000 and 128,000 often)
  and works every reservation, refusal, cap sent and starting limit out from the
  design's numbers alone, never from `spend`; its census counts, over the same
  generator, seeds and histories, which cases they reach, and a count of zero
  fails it.
- `insight/coverage`: `covered_through(records, ends)`, `unread` and
  `unread_parts`. Coverage is the list of entry ids where stored parts ended
  (`progress.End`, a gap ends its part too; ends and gaps share the bound of 256,
  and `add_end` and `add_gap` refuse at it), and on the current lineage it reaches the newest record that is a part
  end. A rewind into a stored part reads its records again and can repeat a
  fact.
- `insight/progress` (`Progress`, `End`, `Gap`, `Spend`) and `insight/codec`
  (`*_to_json`, `*_of_json`, `*_to_string`, `*_of_string` for fact, claim,
  progress, spend and brief) hold the stored cells. `encode_part(facts,
  claims)`, `encode_brief`, `encode_state` and `encode_spend` are the only way
  to make an `Encoded` cell to write (its `key` and `text`): each checks the size
  and that the text reads back as the value, a fact or claim that fails is left
  out and counted (`refused.too_long`) without stopping the others, and a brief
  or a state that fails is refused whole. Every decoder is total, each
  cell carries `v: 1`, an unknown version is refused, and a decoder keeps the
  invariants validation set (one to four cites, no forward link). `Progress`
  holds `briefs`, the count that gives the next brief its number
  (`next_brief`, `with_brief`), and `Spend` a reservation for each share. No
  released code wrote a cell, so slice 2 changed the v1 form in place and these
  fields are required. A decoder refuses a text over its byte limit by field
  (`TooLong`: fact text and reason 1,280, a quote 640, a claim's text, quote and
  accepts quote 640, a name 160, a principal 128, a tool or other author 128, a
  line 1,600; at most 12 links) and a cell over the size of its kind
  (`TooLarge`: 20,480, 14,336, 131,072, 122,880 and 1,024 for fact, claim, state,
  brief and spend) before it parses; `insight_cells_test` encodes the worst case
  of each kind. A stored brief must be stamped: a
  number, a model, and a `since` map that names exactly the facts its
  lines cite. `Drops` has `over_part_cap`: `validate.extract` keeps the first 60
  facts and 30 claims that pass and counts the rest without reading them.

- `insight/copy`: the codecs of the saved copy's two read columns
  (protocol-change/135, section 6). `encode_view(View)` and `decode_view(text)`
  are the `view` column: the brief with its lines, `cited`, `open`, `claims`,
  `answers`, `gaps`, the harness's counts and the budget, with `v: 1`. A
  decoder refuses an unknown version, a string over `string_bytes` (1,600), a
  list over its bound and a text over `view_limit` (10 MiB) with a typed
  `codec.Refusal`, and never cuts; the encoder refuses a value that would not
  read back as itself. `encode_cards` and `decode_cards` are the `cards` column,
  `[kind, pos, since, at]` entries (`Entry`, `EntryKind` l/o/w/c/a/g), at most
  `cards_most` entries and `cards_limit` bytes; `entry_of_card` makes the entry
  of a built card (a count has none), and `bases` gives the `card.Basis` values
  that `card.count_new` reads, so the heads and the builder cannot disagree. The
  field readers are the public ones of `insight/codec`. An `open` entry may hold
  `author`, left out when there is none. **`shared_author(records, quote)`** is
  the one writer of it: the single author that every cited record shares, none
  when they differ, when no record holds the quote, or when the member is over
  `insight.open_author_bytes` (850). The decoder refuses a longer member
  (`TooLong`), a value that is not an author, and an `author` on a withheld row,
  whose author is in `withheld`. `assemble` applies the same limit again
  (`codec.recordable_author`) to whatever `Stored.authors` holds, so one
  over-long entry costs only its row the author. Tests: `insight_copy_test`,
  `insight_open_author_test` (which also encodes large views with 1,000
  authors).

- `insight/read`: the stored copy back into the cards' input, and the writer's
  projection the other way, both pure. **`input_of(copy.View) ->
  Result(Input, List(Damage))`** builds a row from each `open` entry that no
  stored line under "Open or untested" cites, sorted by number, by
  `brief.covered`, the one function `assemble` also applies. A line's cites keep
  their stored order: a number in `open` is `Cite(Blocker or Caveat, StillOpen)`,
  one in `cited` is `Cite(its kind, NotOpen)`, and a number in neither or both
  lists is damage. The stored line kind is not read (`card.build` recomputes
  it). A line's index is the digits after the section letter of its id, and the
  id must equal `card.ref_key(LineRef(brief.at, section, index))`, so indexes are
  never renumbered and the id grammar has one definition. `Damage`
  (`UnknownCite`, `BothLists`, `BadLineId`, `RepeatedOpen`) names the line id or
  the fact number, and any damage fails the whole read. A position is the stored
  `pos` with the stored `at` (a claim's is its own `at`). `Input.newer` is
  empty. An open row keeps the author the copy records (`Row.author`, from
  `assemble.Stored.authors`, where a person this daemon does not hold is not
  named), and a waiting row the author in its words, so `reply.by_of` names
  both. **`view_of(assemble.Stored) ->
  Result(copy.View, List(assemble.Failure))`** is the projection the daemon
  writes: it runs `assemble.assemble` and `assemble.open_rows` (every open
  fact, covered or not), stores the cites of each line that are on the lineage,
  and leaves `unseen_since` and the budget empty. Tests: `insight_read_test`
  runs a table of sessions through `view_of`, `encode_view`, `decode_view` and
  `input_of` and compares `card.build` with `assemble`'s for three places.

- `insight/reply`: the replies of the Insights reads as the JSON both apps
  decode (protocol-change/135, section 7 and the addendum of 2026-12-01).
  `heads_json` (at most 24 heads), `rows_json` (at most 8 rows) and
  `source_json` (at most 5 records, texts cut at 1,600 bytes) refuse a longer
  list with `TooMany`. `build_row(Given)` fits a session's built cards to
  `row_bytes` (7,000) with `fit.fit`, counts what left each group in `left` (one
  entry for each group and for each person in `people`, `open` being what
  `card.pressing` calls `OpenProblem`), and asks `card.mark_to` for `mark_to`
  from the cards delivered, so a press never passes a card that was not sent.
  `Row.reset` (`Rewind`) is the `mark_reset: "rewind"` member and is `None` from
  `build_row`; only a caller that read the reader's stored mark sets it, and
  `row_json` writes the member only then.
  A card's `by` comes from `by_of` for a waiting row, an open row that records
  an author, a claim and an answer, and from the caller's `Extras` otherwise. The byte
  measure `fit` uses is the one `shown_json` writes (`measure`, `text_size`).
  Tests: `insight_reply_test`, `insight_reply_property_test`, and
  `web_view/test/insights_reply_test`, which reads every reply back through the
  page's decoders and pins the golden files in `test/golden/` that the desktop
  decodes.

- `insight/assemble`, `insight/input`, `insight/mark`, `insight/card`,
  `insight/fit` and `insight/open_now` are the cards of note 4.7 (slice 3's pure
  part). **`assemble.assemble(Stored) -> Result(Input, List(Failure))` builds the
  cards' input in one place from slice 1's own values**: the stored brief as
  `brief.check` stored it (the model's lines only), `state.work_out`'s facts,
  the claims, gaps, harness counts, the lineage's entry ids and stamps, the
  `record.Known` principals, and the
  ask answers from `asked.of(asks, records, strand:)`, the daemon's one choice
  (below), whose `records` must come from `record.lineage(entries, leaf,
  known).records` with the same `known` as `Stored`. The
  daemon chooses nothing else.
  `assemble` builds a
  `Row` from the current state for every open fact that no line under
  "Open or untested" cites, works out every position, every cited state and the
  `newer` list, drops a card whose record is off the lineage (a rewind), leaves
  out, with no failure, a claim, an answer or a withheld author whose principal is
  not in `known` (the empty one never is), and
  fails the whole view with typed `Failure`s (`NoStamp`, `NoSuchFact`,
  `Duplicate`) rather than leave a card out. A fact's position
  is the newest record among its own cites, those of every fact on the lineage
  that links to it directly (any rel or basis) and those of every fact with a
  `corrects` link to one of those: the facts `state.work_out` reads for its
  standing. All of them count, so a position only stays or rises while a lineage
  grows, and a line takes the newest position of the facts it cites.
  `Stored.facts` is every stored fact (`assemble` runs `state.work_out`), and a
  fact number that a stored brief line cites and that was not given fails the
  view with `NoSuchFact`, while one given and off the lineage is left out. `input` holds the types (`Position` has no
  unknown case; `Principal` is never empty) and the list of what its types cannot
  enforce. `mark.Mark(seq, brief)` is a reader's mark, and `mark.Place` is the
  reader's three states: `NoMark`, `Rewound` (a rewind reset the stored mark) and
  `Marked(mark)`. `mark.is_new_by_position` (an open row, claim, answer or gap)
  and `mark.is_new_line` (a line: position, or `since` above the mark's brief) are
  the only two functions that ask whether a card is new, and `card.age(place,
  basis)` is the one place that turns a place and a `card.Basis`
  (`OnlyPosition(seq)` or `PositionAndSince(seq, since)`) into an age. A reader
  with no valid mark has every card `Unmarked` and no count. `input.Line.since` is
  `brief.line_since`, set by `assemble`, and `input.Written.number` is the brief's
  number; a `Row` has neither, so a brief number cannot make an open row new.
  `card.build(input, reader: Principal, place)` returns
  `Built(cards, covers, number, place, counts)`. `Card` is `Dated(position, age, content,
  clipped)` or `Tally(count)`, which has no position or age. `Content` is
  `LineCard` (kind `Blocker`, `Caveat` or, once its facts closed, `Settled`),
  `OpenCard`, `WaitingCard` (no field for model text; its author is a name for
  display that an app must never draw as "you"), `ClaimCard` (the whole stored
  claim), `AnswerCard` and `GapCard`; `card.pressing` is the one definition of
  what presses (an open problem or an unread stretch). A card's `Ref` and
  `ref_key` are its stable identity for a reader's own mark. Principals decide
  who a message is from (`Reader` or `Person(principal, name, same)`), a name is
  only drawn, and two principals drawn under one name are numbered
  (`Numbered(number, of)`, "(1 of 2)"). Names order by code point
  (`card.compare_text`), so both targets agree. `Counts` come from the finished
  cards in one pass: `open_problem_cards` (rows and open lines) and `open_rows`
  (rows only, what the feed's heads call open rows) are different numbers, and
  `NewCount` is `NotMarked` or `NewCards(n)`. `fit.fit(cards, measure, limits)`
  takes the size function as an argument, clips each text by its encoded size
  (ids and names are not clipped; their size is assumed short), and returns the
  delivered and left-out cards and what was left out of each group. It does not
  compute `mark_to`. `card.at_risk(view)` picks the cards that a press of the
  view's `mark_to` must not pass unless they were delivered, in drawing order:
  under a valid mark `(m, mb)` with the view's covered point `c` and number `b`,
  a dated card with `m < pos <= c`, and a line also when `mb < since <= b`
  whatever its position, each read from `card.basis_of`; a count never; and
  nothing when the view has no covered point or no number. With no valid mark it
  is every dated card with `pos <= c` and every line with `since <= b`, so a
  count and a card above the cover hold nothing back (135, section 8, the
  addendum of 2026-12-03), decided in the one private function
  `unmarked_at_risk`. It is not a third rule for newness; it asks what a press
  must not pass.
  `card.mark_to(view, delivered, page)` is a function beside `build`, never a
  field of `Built`: it takes the references (`card.Ref`) of the cards delivered
  by the reply and the earlier pages of the read, and a `card.Page` (`LastPage` or
  `EarlierPage`), and gives `Some(#(seq, brief))` (the covered point
  `Built.covers` and the brief's `Built.number`) or `None`. It is all or nothing:
  `None` unless the view has a covered point, this is the last page and every card
  of `at_risk(view)` was delivered, so a mark never goes past a card that was not
  delivered. The caller cannot choose the at-risk cards, and the daemon adds
  `at`. For the feed's heads,
  `card.basis_of(card)` gives the way a card is asked and `card.count_new(place,
  bases)` counts new cards over stored `Basis` values through the same `card.age`
  as `build`, so the heads and the cards cannot disagree. `open_now.of_fitted(fitted)` builds the short lines from the
  delivered cards (three of each list), with each list's total and how many were
  left out; the lines from Loom's own records are the apps'. Tests:
  `insight_assemble_test` (facts through `state.work_out`, `brief.check`,
  `assemble` and `card.build`), `insight_card_test`, `insight_card_property_test`
  (with the independent oracle in `insight_card_support`), `insight_card_fit_test`
  and `insight_card_scenario_test` (the 18 items of the owner's feed brief),
  `insight_mark_test` (each reader state against each kind of card, and decision
  6's four reasons and the reworded line through real briefs),
  `insight_mark_to_test`, `insight_heads_count_test` and
  `insight_mark_history_test` (histories of briefs, presses and rewinds), all
  with the model and the seeded cases of `insight_mark_support`.

- `insight/source`: `wanted(Stored, id) -> Result(Wanted, Nil)` reads an id (`f<n>` fact, `c<n>` claim, `a:<ask>` answer, `b<at>.<w|d|r|o|c><index>` brief line) from the stored values and names the entries to show (at most 4 cited, plus the entry a claim accepts); `sources(wants, rendered)` keeps them in the order named, with `Cut` when the text was clipped, and answers `Error(Nil)` when no named record is on the branch. Pure; the daemon renders under its mask. Tests: `insight_source_test`.
- `insight/asked`: `of(asks, records, strand:) -> Asked(chosen, open, unmatched)`
  is the one place that decides which message answered an ask, and so who is
  credited with the answer. Only an ask whose `header.strand` is the lineage's
  `strand:` and whose routing is `ToOwner` counts. A sub-agent's ask and a
  `ToStrand` ask give no row and are in neither count, so answers on other
  strands are not covered until insights read those strands. An id that more
  than one ask carries, on any strand, is ambiguous: a relevant ask with it is
  never credited, an answered one is counted unmatched once and an open one open
  once. For an answered ask it takes the newest record that is a user
  message from a `Human` origin whose principal equals the stored answer's `by`
  (never a display name, never empty) and whose stored blocks are exactly one
  text block equal, byte for byte, to `attention_answer.prompt_text(ask,
  values)`, where the ask id has the shape of `attention.is_ask_id` (checked
  directly, since `sent` reads only a first line). Delivery sends one text block
  and nothing else, so a second block, an attachment or a skill expansion is
  refused, and an image (which `Record` does not keep) cannot be told apart.
  The stored values must pass `attention_answer.check` over
  `attention.answer_object(values)` with one value per question. Everything
  else (look-alike, edited text, another principal, an unknown, agent or peer
  origin, a removed or never delivered answer, an ask id that two asks share,
  values the questions do not allow) gives no row and is counted in `unmatched`
  without a reason. "Newest" chooses between messages that match what the
  record holds: when two people answer at once, the row shows what the record
  says, not necessarily the last prompt the agent read. The caller passes
  D8's `lineage(entries, leaf, known).records`, the list claims use, never calls
  this when the walk is cut short, passes no human origins for a relayed
  session, and never falls back to the stored answer. `Chosen.question` and
  `Chosen.answer` are `attention_answer.question_words` and `answers_words`:
  each question and each answer numbered as `prompt_text` numbers them, so one
  answer cannot be read as another question's. Both turn every mandatory break
  of Unicode (UAX 14: LF, CR, NEL, VT, FF, LS, PS) into a newline before
  indenting and change nothing else a person sees, and `prompt_text` is not
  changed. A client must keep the leading spaces of a line (in HTML,
  `white-space: pre-wrap`), because the indent is what separates a person's
  text from the numbers. The result is ordered by ask id; only matched asks are
  ordered and their ids have the fixed ASCII shape `is_ask_id` checks, so
  `string.compare` agrees on both targets. Limit: a later change to
  `prompt_text` or `check` makes older answers stop matching, and they go
  missing and are counted, never shown wrongly. `is_prompt` and `is_answer_to`
  answer other questions (does this text have the shape of an answer for
  hiding or reminding?) and loosely, and `sent` answers whether a message holds
  words of the person; none of them gives credit. Tests: `insight_asked_test`,
  `insight_asked_property_test` (a separate oracle over raw records).

Invariants worth keeping when this changes:

- Only a `Person` label, from a human origin, can support a claim, and the quote
  is checked against `sent.of_text`. Do not read the origin anywhere else.
- A blocker or caveat that trips the person-decision check is kept and withheld.
  It is never dropped, and a brief request never carries it.
- A claim-based link never closes a blocker or caveat.
- A row for an open blocker or caveat is built by `assemble` from the facts, so
  no dropped or cut line can hide one. Only a line under "Open or untested"
  counts as citing it, and the brief stores no row.
- Coverage is by part ends on the lineage and never by a sequence number.
- A card is never dated by a guess: `Position` has no unknown case, and a
  record with no stamp fails the whole view in `assemble`. A card is never left
  out for it.
- Only a line the model wrote is stored in a brief. A row is built from the
  current state, so no row can say "found settled" about a fact that was
  reopened since.
- Only an open problem is called a blocker or a caveat. A line in another
  section that cites one is named by its section, and the open fact still has
  its own row. A line under "Open or untested" whose facts all closed is
  `Settled`, and counts as no open problem.
- A card that says something new is new: a position is the newest record among
  the fact, its direct linkers and the correctors of those.
- A withheld open row has no model text, and a claim or answer card is the only
  card that credits a person. A count has no position and is never new.
- `fit` never drops a card for its own size and never decides `mark_to`.
- Newness is asked by `mark.is_new_by_position` and `mark.is_new_line` and
  nowhere else, and the heads' count (`card.count_new`) and the cards (`card.age`)
  both go through them. `mark_to` is withheld whole unless every at-risk card was
  delivered on the last page of a view with a covered point.
- A human origin is a person only for a principal in `known`, and `known` is
  the daemon's own `access_principals` set, or `no_one` for a relayed session.
  The same value goes to `record.lineage` and to `assemble.Stored`.
- `mask` runs the exact pass first and over the whole text, and nothing may
  return or print a secret value; the policy reports counts. A request is built
  only under a `mask.Sending`, which `mask.sending` makes and refuses to make
  when the values are refused.
- A cell is written only as an `Encoded` from `codec.encode_*`, and every value
  has a byte limit that keeps it inside its cell (`insight_cells_test`).
- A reservation is stored before a request is sent and is never made while one
  is held; the output cap sent is the one the reservation holds; recovery runs
  before any request.
- `insight_support` is a test helper with no `_test` suffix. The Erlang-only
  suite is `insight_entry_test`.

## Deep Docs

- `docs/adr/013-tui-effects-as-values.md`: why the lane's effects are
  values; its phase 3 addendum, "What phase 4 extracts", set this
  package's scope.
- `docs/adr/014-second-runtime.md`: one engine, two views, and why
  session logic lives here rather than in a host; its addendum on the step
  says how the four blockers to moving it were closed.
- `docs/architecture/client.md`, "The client engine and its hosts": the
  layering this package sits in, and where each host performs effects.
- `docs/architecture/terminal.md`: the terminal host that drives it.
- `docs/architecture/web-view.md`: the web host that drives it.
- `docs/design-notes/step-extraction.md`: how the step moved here, the
  field split, the facts, and the rulings on the host's loop.
- `docs/design-notes/session-insights.md`: the design the `insight` modules
  implement (slice 1), with its trial evidence and the test it must pass.
- `docs/architecture/delivery.md`: how both hosts deliver traffic to the
  lane and wake for `next_due`, traced from the socket to the screen.
- `docs/client-protocol.md`: the protocol the lane speaks.
- `protocol/models/terminal-attachment/`: the P model of the lane, the
  attachment worker and the gateway.

## Exact-action watcher approval

`approval.rememberable` admits a singleton public wall-seconds-zero grant for
session consent, in addition to the existing filesystem/full-network forms.
Other limits and mixed requests remain unavailable. `remembered_authority`
states that this consent permits only the captured action on its strand; the
wire still echoes the exact action, grant subset, and displayed sequence.
The client gateway owns persistence and matching; this pure UI grants nothing.

## Remote spend (protocol-change/084)

`remote_usage.RemoteUsage` is the spend of the settled children of one other
orchestrator, as the full snapshot's optional `remote_usage` list carries it.
`decode_all` reads an absent field as no entries and refuses a malformed one;
`protocol.FullSnapshot` and `model.Shared` keep the list beside `usage`, and
`event_fold` replaces it with each full snapshot. `remote_usage_words` words an
entry for a status bar and sits apart from `remote_usage` because it needs
`agent_roster.count_label`, which is above the protocol in the import graph.

## Remote children on the strip, and their transcripts (protocol-change/090)

`remote_agent.RemoteAgent` is one child on another orchestrator as the
`remote_children` snapshot carries it: id (its strand name there), parent,
orchestrator, `Standing`, title, summary, tokens, model and `age_ms`, and
(protocol-change/107, "Return") the optional `commits` and `returned_ref` of a child
whose work came back to the parent's repository. The two members are encoded only for
such a child and decoded as a pair: both present and well formed (a nonnegative count,
a ref under `refs/loom/children/` within the name bound) or neither, so a client built
before them reads every entry unchanged.
`decode_all` is bounded (64 entries, 256 bytes for a row's words and 512 for
its names) and total, and `within_bound` cuts a list to the 60,000 bytes one
pushed frame may carry.
`protocol.RemoteChildrenSnapshot` is pushed and lane-routed as `Auxiliary`, and
`event_fold` folds it into the roster with `agent_roster.observe_remote`, which
keeps the list and the host clock at its arrival. `agent_roster.remote_rows`
turns each entry into an `agent_view.Row` whose new `placement` is the
orchestrator (`remote_row`); a placed `Line` carries the glance's tokens and
`age_s`, and `placed_name` and `seen_words` are the words both hosts draw
(`<child> @ <orchestrator>`, `seen 2m 05s ago` from `stale_after_s`). A placed
`Line` also carries `returned: Option(Returned)`, the commit count and the
`refs/loom/children/<child>/<tip8>` ref of a child whose work came back, made
one line, with `returned_words` for the count (`1 commit returned`); a line
without it is drawn as before. A refused spawn's reason is already the
`summary` of its entry, which `strand_card.status_line` words as
`Failed · <reason>`. The reason of a failed `agent_spawn` call that names no child
is `turns.Spawned.refusal`, read from the failed result's `reason` detail, made
one line and cut to `turns.refusal_limit` characters.
`remote_named` finds a child by its short or whole name.

`remote_transcript` is a page of a remote child's branch: `page_of` (the box
cuts it after `without_reasoning`, at most 50 entries and 49,152 bytes of
encoded entries, under the gateway's 64 KiB push bound, an oversized entry
omitted, `next` the cursor), `encode` and `decode` (total, both hops),
`decode_observation` for the `child_history` board, the host's one peek
(`State`: `Closed`, `Loading`, `Shown`, `Unavailable`; `open`, `sent`,
`receive`, kept as `Shared.peek`), and `said`/`lines`, the words drawn as plain
text. `strand_framing.transcript_head`/`transcript_foot` frame a page.
`command.Peek(child)`/`PeekClose` (`/peek`, `/peek close`) and
`commands.peek` open one and send `protocol.child_history`; `session_channel`
treats `child_history` as a read. Tests: `agent_roster_test`,
`remote_transcript_test`.

## Usage projection (protocol 081)

`protocol.UsageChanged` separates aggregate usage from `last_usage`. The
aggregate contributes to cumulative consumption; cache watches, output rate,
and context observations use the final attempt. A present malformed final
observation is refused, while a historical omitted field describes its
single usage observation. Captures own network cumulative totals; a pushed
observation is never another adder.

`usage_display.estimate` supplies the same words to conversation bars and
goal inspectors. Unavailable pricing shows `est —`, partial estimates name
their coverage, and ChatGPT plan rates show `API ref`. The goal board carries
`cost_evidence` beside `cost_used`, preserving uncertainty through restart
and replay without introducing a ChatGPT allowance counter.

## Immutable result identities

`turns.Item.Step.result_source` retains the result entry identity independently
of its host-capped expansion. Narrative joins keep the identity alongside the
exact joined outcome; compact groups already carry it in `tool_activity.Call`.
`turns.block_result` reads an orphan result identity from its existing source.
These are portable, pure projection facts and contain no I/O or result reader.

## Profile commands (protocol 082)

`command.ProfileShow` and `command.ProfileSelect` are session commands for
`/profile` and its alias `/model-profile`. `commands.dispatch` sends
`protocol.profile_get` and `protocol.profile_set` (an absent `profile` is the
default roles). The lane classifies `profile_get` as a read and `profile_set` as a
mutation, and both are answered by `protocol.ProfileSnapshot`
(`session_channel.matching_presentation`). `event_fold.append_profile` writes the
current profile and the names, with `default` first, or the switch confirmation
that says the session is restarting. `attempt` accepts both names in a recording.

## Held-input withdrawal (protocol 088)

`protocol.remove_queued_input` names one strand, opaque input identity and
expected revision. `session_wire` accepts the `removed` mutation outcome.
`outbound` correlates its request through `queue_request`, and `lane_fold`
reports acknowledgement, refusal or uncertain delivery to the host. The queue
editor consumes these notices before `step.forget_surfaces` clears them; the
web host now uses the same full-document read and replacement correlation as
the terminal. No process, I/O or foreign binding is added here.

`queued_input.Document` carries `lock` (`Unlocked`, or `Locked` when the read
says `"locked": "yes"`): the daemon refuses an edit of a locked input with
`queued_input_locked` (protocol-change/135, section 10a).

## Explicit surface custody

`step.update_retaining_surfaces` runs the shared step while leaving its surface
facts for a host to consume. The web notes browser adopts the existing
`NotesArrived` board before calling `step.forget_surfaces`. The ordinary
`step.update` drops unshown surface facts while retaining queue notices until
the host consumes them. Both entries return the same effects; explicit cleanup
retires both kinds of reply after adoption. `step_test` pins custody for notes
and queue replies together.

## Private side conversations (protocol 087)

`btw.Action` names Read, Ask, Refresh, Clear and Cancel. `btw.Board` is bounded
attachment-local presentation data; `btw.State` keeps visibility, its owning
connection incarnation, exact pending request, refresh time and terminal scroll.
The slash parser maps `/btw` and its actions to session commands; `/btw close`
hides only the panel. Every ask remains explicit, independent of Send/Steer mode.

The slash parser maps `/permissions` to `command.PermissionsShow`,
`/permissions forget <row>` to `PermissionsForget` and `/permissions
forget-all` to `PermissionsForgetAll`; any other word is refused as
`PermissionsArgument`, so `clear` never reads as a wildcard. `Shared.remembered_ask`
(`model.RememberedAsk`) says which of them is outstanding, which is what tells
`event_fold` to write the board a reply carries to the transcript and
`lane_fold` to show the daemon's refusal of a typed read, where a page's own
periodic read of the same board stays silent. A forget resolves its row against
the board as it was listed and echoes that board's sequence; a refused forget
marks `Relisting`, so the fresh listing that follows is printed too.

`protocol.BtwSnapshot` is a correlated presentation event. `attempt` and
`session_channel` classify its short command exchange as an auxiliary read;
the daemon separately requires operator authority for every action. The event
fold replaces only side state, never transcript rows. `surfaces.service_btw`
polls a running request at most once per second through the ready lane, and
`btw_due` supplies the web host's timer deadline. Connection changes clear the
old board. Refusals retire its pending correlation without closing the lane.
Both hosts draw `btw.lines`, which sanitizes terminal control characters.

## Launch words (protocol-change/085)

`launch_words.launch_line(address, session)` is the command that reaches a session
on another orchestrator: `loom --addr <address> --session <id> --token-file <owner
token file on that host>`, with `unknown_address` when the configuration gives none.
The terminal's `not_owner` words and the web home's "Where" detail both use it, so
the two say one thing. It is pure and names the token file with a placeholder, since
the file is on the other machine.

## Move candidates (protocol-change/085)

`move_candidates.choose(offers, executor)` is the rule for which orchestrators a
session on `executor` can move to: the asking daemon reached it (`Silent` is not),
it gave a report (`Unreported` is not), it accepts moved sessions (`Receiving`), and
the executors it serves include the session's. Each offer comes back as a
`Candidate(name, Eligible | Ineligible(Reason))`, with the first reason that applies
(`Unreachable | NoReport | NotAccepting | NotServing`) and fixed words for it
(`reason_words`, `no_executor_words`, `local_session_words`, `none_words`). `eligible` lists the names that can
be asked for. The module is pure, and `client/deployment.candidates`, the terminal's
`tui/deployment_view.candidates` and the web home's chooser all use it, so the three say
one thing. The caller gives `serves` and `executor` in one vocabulary, keys or node
names.

## Memory overview (protocol 087)

`session_view/memory_overview` is the total board decoder and the words both
hosts share. `Shared` carries `memory`, `memory_refresh`, `memory_notice`,
`memory_read_ms` and `memory_watch`. `surfaces.service_memory_read` is the 11th
read in `service_reads` and re-reads a watched board once it is `backstop_ms`
old.

## Governed evolution (protocol-change/099)

The lane reads and drives the evolution catalogue so the web view and the
terminal draw one board in one set of words. Two pure modules and the lane
wiring.

`session_view/evolution` is the total decoder and the words. `decode_board`
reads the `board` reply: a row of an unknown kind, scope, purpose, verdict,
phase or event is kept as `UnknownKind(..)` and the like, and a row that cannot
be read is left out and counted in `Board.unread`. A nested row that fails
(an approval, a piece of evidence) fails its candidate rather than being drawn
as absent, because "not approved" read from a broken approval invites a second
one. Only a body that is not an object is an error. `Freshness`, `Liveness`,
`Surface` and `Phase` stand where a `Bool` would. `Request` is what a person
asks (`Approve | Revoke | Select | Rollback | Inspect | ReadEvidence |
CoreStatus`); `arguments` encodes it, and a `Select` or `Rollback` carries the
`expected_generation` the host drew, so a stale board is refused by the
daemon. `read(action, body)` is the one reader of a reply and never fails:
`BoardReply`, `ProgressReply(Report)` for `select`, `rollback` and `status`
alike, `ApprovalReply`, `RevocationReply`, `PageReply(Whole | Large)` and
`Unreadable`. The offers a host draws are `approval_target`,
`selection_target`, `rollback_choices` and `awaiting_approval`; each returns
nothing for a row of a kind this client cannot name.

`session_view/evolution_pending` is the pending-request machine. `begin` mints
the request identity (`ui-<session>-<clock>-<candidate>-<count>`) and tracks a
`Submitted` request; `answered` applies a reply to `Tracker.awaiting`, the one
request whose reply the lane expects (the lane has one command out at a time);
`poll` names the next request whose `status` is due (every `poll_ms`) and marks
it awaiting; `expire` ends a wait at `window_ms`, the deadline the lane also
asks the daemon for; `restore` repairs the tracker from a board; `reset` is a
reconnect, which forgets the requests and keeps the counter. The transition
table is in the module doc and `evolution_pending_test` holds it to a `statem`
model.

The wire names no action in an evolution reply, so `session_channel` names a
request by its action, `evolution:<action>`, for the reply pairing
(`matching_presentation`), `RequestRefused`, `is_read` and the recording
(`attempt` accepts exactly the actions `evolution.is_action` lists, and
`replay_frame` rebuilds the frame). The wire decoder yields
`protocol.EvolutionSnapshot(body)`, which the channel replaces with
`EvolutionAnswered(action, body)` before a fold sees it. An `evolution_changed`
push becomes `protocol.EvolutionChanged` and sets `Shared.evolution_refresh`.

`Shared` carries `evolution`, `evolution_refresh`, `evolution_notice`,
`evolution_open`, `evolution_pending`, `evolution_read_ms`, `evolution_watch`
and `evolution_via`. `surfaces.service_evolution_status` (expire, then poll) and
`surfaces.service_evolution_read` (a requested read, or a watched board older
than `evolution.backstop_ms`) are the last two reads in `service_reads`.
`msg.Evolve(request)` reaches `surfaces.evolve`, which refuses a change the
attachment may not make, tracks a `Select` or `Rollback` before sending it, and
leaves the footer's `notice` alone: evolution reports in `evolution_notice`,
which a board arriving does not clear. A lost lane resets the tracker and
clears `evolution_read_ms`; the next board restores the selections the daemon
still holds. A refused `board` read does not ask again, and the backstop
retries it once a minute. `Shared.evolution_via` is `ClaimsTerminal` for the
terminal, which sends `via: "terminal"` so the audit entry says so.

`restore` also settles a request from the board: one in `Staging` that the
board no longer lists has left the queue, and if its candidate is now the
selected one it becomes `Landed` (the board's selection is live) or
`Publishing` (it is not yet), so a row never reads "staging" above a live
generation. `approval_target` offers a prompt only an `IndependentRollout`
as evidence, since the store refuses its author's tests, and an extension or a
program either purpose. `principal_words` cuts a principal to fourteen
characters for a row, and both hosts draw a principal through it.

A change (`Approve`, `Revoke`, `Select`, `Rollback`) is made only on an
attached lane with no command out, as a read is, and `begin` refuses while a
reply is awaited: a reply belongs to `Tracker.awaiting`, so a second request
cannot be tracked until the first reply has arrived. The daemon holds one
active job and does not queue a second. `queue.admit` keys on `request_id` and
refuses a different signature under the same id, and the lane never reuses an
id, so a double press is a new request that the daemon answers `Busy:` (worded
by `refusal_words`) or, after the first commit, `Stale` through
`expected_generation`. The design note's "deduplicated by signature" is wrong
about this. The 16-request bound in `evolution_pending` keeps the tracker
finite under a daemon ahead of this client; the lane itself reaches one
request of its own and at most one adopted from a board.

`command.Surface` has an `Evolution` variant for `/evolution`, with a help row
and a palette suggestion. The terminal opens its review overlay for it
(`tui/evolution_panel`); the web view draws the same board as a tab.

A host that sleeps between events (the web view has no periodic tick) arms one
wake-up for `surfaces.evolution_due(shared)`, beside `session_channel.next_due`
and `context_deferred_until`, and runs its ordinary tick when it fires. It is
the earliest staging poll or deadline, the instant a requested read is owed, and
the instant a watched board goes stale, or `None` when detached or idle. A past
instant means a tick is owed now.

## Project settings (protocol-change/106)

`session_view/project_settings_view` is the total decoder and the words for `projects.settings`,
`projects.set_settings` and `projects.propose`, shared by `loom project settings` and the page that
draws the same body. `decode_settings` reads the project, the `revision` a write must echo, the
`publish_url` and one `Setting` for each key (value words, `Source`, who changed it and when). A
source it does not know is kept as `UnknownSource` text, a row with no key is dropped, and every
string goes through `text_hygiene`. `lines` and `proposal_lines` are the terminal's text and
`source_words` the one phrase for where a value came from. Like the rest of the package it holds no
`@external`.

## A project as a place, and its conversation (protocol-change/138, 139)

`session_view/project_place` decodes the record that `projects.get`, `update`, `archive` and
`restore` answer. It keeps the four texts as the daemon sent them, unlike every other decoder here,
because an editor that started from a cleaned copy would write the cleaning back; a host makes them
safe where it draws them. `editable` lists the routing note only when the record has the field.
`acceptable` applies the daemon's byte limits before a write, `reader_words` says who reads a text,
and `refusal_words` keeps the daemon's sentence where there is one.

`session_view/project_conversation` decodes `projects.conversation` and joins its pages. `refreshed`
puts the newest page over what it covers and keeps what is above, and starts over when the page does
not reach what is held, so that a conversation never has a hole in it. `extended` puts an older page
on top, and drops one that was asked for before the conversation was read afresh. A `Message` is one the router wrote first
(protocol-change/146), and its `want` says whether it waits for an answer. The terminal drives
both modules, and the web view does not yet.

`session_view/project_notebook` decodes the board's `notes` and `proposals` (protocol-change/147). A
proposal with no value is left out, because the owner could not see what they approve.

`session_view/project_held` decodes the board's `held` (protocol-change/142): the replies the
router wrote to people outside the project, which wait for the owner's `projects.settle_reply`. A row
needs only its key. `Board.held` carries them, `heading` is the line over one, and `Ruling`, `ruling_word`
and `ruled_words` are the two answers. The terminal's project page and the web project page draw them.

`session_view/project_routine` decodes a project's code routines (protocol-change/161), as a row and
whole. `facts` is the sentence the owner approves by, so it names every host and says whether agents
may start, and a row that leaves either out is dropped and not shown as one with no permission.
`last_words` tells the last run and `ruled_words` the owner's answer. `loom project` and the web
project page draw them. `Board.routines` carries the list.

`session_view/project_notebook.lookups` decodes a `projects.lookups` reply (protocol-change/165). A
standing this build does not know reads as `Changed`. `loom project lookups` draws it.

## Project board (protocol-change/106)

A ticket's `landed` is the branch its work was last put on (protocol-change/143), and `landed_words`
is the one line both hosts draw for it.

`session_view/project_board` is the total decoder and the words for
`projects.board` and `projects.ticket`, shared by the terminal's board screen and
the web view's Projects section. `decode_board` and `decode_detail` keep a stage
or delivery state they do not know as text, leave out a row with no usable `id`
and count it in `Board.unreadable`, and pass every string through
`text_hygiene` once. `ordered` puts needs-a-person stages first, by urgency and
then newest first, and does not depend on the order the daemon sent. `groups`,
`health_words`, `age_words` (an absent time is `?`, never zero),
`mandate_words` and `answer_refusal_words` are the sentences. `Board.jev` is the daemon's Jev
counts since it started (`JevUse`, decoded totally: an absent or negative count is zero, and a
board with none, or a page after the first, has `None`), worded by `jev_words`. No host draws it
yet: the web view's router panel would add a line, which changes the stylesheet digest and so
needs `make gen-client`. `Board.overlaps` is the open
tickets that change the same files (protocol-change/140), empty from an older daemon, worded by
`overlap_words` and `overlap_gaps`; it changes with no new `revision`, so a host that skips an
unchanged board must still take it. A ticket carries the daemon's
`check` as a `Check` (commit, `CheckOutcome`, time, command, output, cause, who has it, note),
with the output made safe as several lines; `check_words` and `check_words_untimed` are its
sentence, and `person/check` and the `recheck` action are known words. `command.Surface`
has a `Project` variant for `/project`; the terminal opens its board screen for
it.

`span_lines.of_records(records)` turns one timeline span's records into at most
100 lines (`Line`: sequence, time, `Kind` (`Prompted`, `Said`, `Step`,
`Compacted`), words of at most 200 bytes, `Outcome`): a person's words, the
agent's words, each tool call worded by `step_words` with the outcome its result
reported, and a compaction. Harness and peer messages make no line. Pure and
portable, like `timeline`.
