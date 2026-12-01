//// Rendering a lineage into the parts a model reads.
////
//// What a model reads decides what it can claim, so this module is where the
//// trust rules of the design are applied once, in order: who wrote a record
//// comes from the stored origin; a person's message is reduced to the part
//// the person sent (`sent`); reasoning and injected context are never
//// rendered; text is masked before it is clipped; paragraphs the agent
//// repeats are replaced by a pointer (`repeat`); and the whole is cut into
//// parts of bounded size with request-local short ids.
////
//// ## Flow
////
//// `parts` → `step` → `draft` → `place` → `finalize`
////
//// 1. `parts` folds the lineage oldest first. Records at or below the covered
////    sequence are rendered only to rebuild what later records need: the
////    paragraphs already seen and the nearest preceding agent message.
//// 2. `step` drafts one record: its label, its masked and clipped text, and
////    which part of that text could support a claim.
//// 3. `place` decides whether the record joins the open part or closes it.
////    A part closes before a record that would pass 13,000 characters, and
////    before a person's message once it holds 6,000.
//// 4. `finalize` gives the record its id in its part and applies the
////    repeated-paragraph rule for that part.
////
//// The set of seen paragraphs is rebuilt from the lineage on every call and
//// is not stored. It is exact text, not a hash, because a hash collision
//// would hide a paragraph a reader had never seen.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/insight
import session_view/insight/mask
import session_view/insight/record.{type Record}
import session_view/insight/repeat
import session_view/insight/sent
import session_view/insight/when

/// Who wrote a rendered record. The label is chosen from the stored origin and
/// the record's kind and never from its text.
pub type Label {
  /// A human principal, by display name made safe for a header line, and the
  /// principal's stored identity. Only this label can support a claim.
  Person(name: String, principal: String)

  /// The agent's own response.
  Agent

  /// An advisor's frame.
  Advisor

  /// A peer agent in another session.
  PeerSession

  /// Another strand of the same session.
  OtherStrand

  /// Text delivered through a project trigger.
  OutsideTrigger

  /// A message with no origin: a hook, a schedule, a notice, or a history
  /// saved before origins existed.
  HarnessOrUnknown

  /// The harness's own line, such as a compaction.
  Harness

  /// A sub-agent's report, which arrives as the result of `agent_wait`.
  SubagentReport

  /// The notes a sub-agent saved, which arrive as the result of `agent_notes`.
  AgentNotes

  /// Any other tool's result.
  ToolResult(tool: String, outcome: record.Outcome)
}

/// One record as a model reads it.
pub type Rendered {
  Rendered(
    /// The id the model cites, such as `r7`. It is valid in one part only.
    rid: String,
    /// The entry id the record came from.
    id: String,
    /// The record's storage sequence.
    seq: Int,
    /// Unix milliseconds.
    ts: Int,
    label: Label,
    /// The masked, clipped and de-duplicated text the request carries.
    text: String,
    /// The text that can support a claim or a proposal: for a person, the part
    /// they sent; for the agent, its prose. Everything else has none.
    claimable: String,
    /// For a person's message, the agent prose nearest before it on the
    /// lineage, which an `accepts` quote must come from.
    before: Option(Proposal),
  )
}

/// Agent prose that a person's next message may accept.
pub type Proposal {
  Proposal(
    /// The entry id of the agent's message.
    id: String,
    /// Its masked and clipped prose.
    text: String,
  )
}

/// Whether a part was closed by a limit or is the newest, possibly short, end.
pub type Fill {
  /// Closed by the size limit or at a person's message.
  Closed

  /// The newest records, which more may follow.
  Trailing
}

/// One request's worth of rendered records.
pub type Part {
  Part(
    /// Counted from zero among the parts this call returned.
    index: Int,
    /// The records, oldest first.
    records: List(Rendered),
    /// The characters the rendered lines hold.
    chars: Int,
    fill: Fill,
  )
}

// Whether the repeated-paragraph rule applies to a record.
type Repeats {
  Marked
  Exempt
}

// A record as drafted, before its id in a part is known.
type Draft {
  Draft(
    label: Label,
    text: String,
    claimable: String,
    repeats: Repeats,
    before: Option(Proposal),
    // Lines shown after the text and never touched by the repeat rule: an
    // agent's calls and a failed response.
    kept: String,
  )
}

// The fold's state: what is open, and what later records need from earlier ones.
type Fold {
  Fold(
    policy: mask.Policy,
    covered: Int,
    seen: repeat.Seen,
    latest_agent: Option(Proposal),
    part: Int,
    open: List(Rendered),
    chars: Int,
    done: List(Part),
  )
}

/// Masks a text and clips it. A long text is cut to a head and a tail before the
/// token pass, so that work does not grow with its size. The clip keeps the head
/// and the tail it would have kept, except that a text with no safe place to
/// start a tail shows only its head. This is a reduction of what leaves the
/// machine and not a guarantee that no secret does: `mask.bounded` and section
/// 4.1 of the design note say what is read and what is left out.
fn masked_clip(
  policy: mask.Policy,
  text: String,
  limit: Int,
  tail: Int,
) -> String {
  let end = limit * tail / 100

  clip(mask.bounded(policy, text, limit - end, end), limit, tail)
}

/// Renders a lineage into parts. Records with a sequence at or below
/// `covered` are not returned, but they still feed the repeated-paragraph set
/// and the agent message a later person's message follows.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(on) = mask.sending([], None, [])
/// assert render.parts([], None, on) == []
/// ```
pub fn parts(
  records: List(Record),
  covered: Option(Int),
  policy: mask.Sending,
) -> List(Part) {
  let start =
    Fold(
      policy: mask.policy_of(policy),
      covered: option.unwrap(covered, -1),
      seen: repeat.none(),
      latest_agent: None,
      part: 0,
      open: [],
      chars: 0,
      done: [],
    )
  let fold = list.fold(records, start, step)

  // Whatever is still open is the trailing part.
  case fold.open {
    [] -> list.reverse(fold.done)
    open ->
      list.reverse([
        Part(fold.part, list.reverse(open), fold.chars, Trailing),
        ..fold.done
      ])
  }
}

/// Reads one record into the fold.
fn step(fold: Fold, one: Record) -> Fold {
  // A covered record is drafted only when a later record needs it: the agent's
  // prose, for a proposal a person may accept, and text the repeat rule
  // remembers. Masking and clipping the rest would be work for nothing.
  case one.seq <= fold.covered && !feeds_later_records(one) {
    True -> fold
    False -> step_drafted(fold, one)
  }
}

/// Whether a record that is already covered still matters to what follows: it
/// is an agent record, or it is of a kind the repeated-paragraph rule
/// remembers.
fn feeds_later_records(one: Record) -> Bool {
  case one.body {
    record.Responded(..) -> True
    record.Said(source: record.Unknown(frame:), ..) ->
      case frame {
        record.InjectedFrame -> False
        record.PlainFrame | record.AdvisorFrame | record.NoticeFrame -> True
      }
    record.Returned(tool:, ..) -> tool == "agent_wait" || tool == "agent_notes"
    record.Said(..) | record.Compacted -> False
  }
}

/// Drafts one record and puts it in the fold.
fn step_drafted(fold: Fold, one: Record) -> Fold {
  // A record that renders to nothing leaves the fold as it was.
  case draft(fold.policy, one, fold.latest_agent) {
    None -> fold
    Some(drafted) -> {
      // The newest agent prose is what a later person's message may accept.
      let fold = case drafted.label, drafted.claimable {
        Agent, said if said != "" ->
          Fold(..fold, latest_agent: Some(Proposal(one.id, said)))
        _, _ -> fold
      }

      // A covered record only feeds the fold. A new record is placed in a part.
      case one.seq <= fold.covered {
        True -> remember(fold, drafted, one, -1, "")
        False -> place(fold, drafted, one)
      }
    }
  }
}

/// Puts a record in the open part, or closes the part first.
fn place(fold: Fold, drafted: Draft, one: Record) -> Fold {
  let number = list.length(fold.open) + 1
  let candidate = finalize(fold, drafted, one, number, fold.part)
  let size = string.length(line(candidate)) + 1

  // Only a person's message can close a part early.
  let is_person = case drafted.label {
    Person(..) -> True
    _ -> False
  }

  let too_big = fold.chars + size > insight.part_hard_chars
  let person_break = is_person && fold.chars >= insight.part_soft_chars

  // A part closes before a record that would not fit, and before a person's
  // message once the part is large enough to be worth sending. A part is never
  // closed while empty, so one very large record still gets a part.
  case fold.open != [] && { too_big || person_break } {
    False -> admit(fold, candidate, size, drafted, one)
    True -> {
      let closed = Part(fold.part, list.reverse(fold.open), fold.chars, Closed)
      let next =
        Fold(..fold, part: fold.part + 1, open: [], chars: 0, done: [
          closed,
          ..fold.done
        ])
      let first = finalize(next, drafted, one, 1, next.part)

      admit(next, first, string.length(line(first)) + 1, drafted, one)
    }
  }
}

/// Adds a finalized record to the open part and remembers its paragraphs.
fn admit(
  fold: Fold,
  rendered: Rendered,
  size: Int,
  drafted: Draft,
  one: Record,
) -> Fold {
  let fold =
    Fold(..fold, open: [rendered, ..fold.open], chars: fold.chars + size)

  remember(fold, drafted, one, fold.part, rendered.rid)
}

/// Adds a record's paragraphs to the seen set, when the rule applies to it.
fn remember(
  fold: Fold,
  drafted: Draft,
  one: Record,
  part: Int,
  rid: String,
) -> Fold {
  case drafted.repeats {
    Exempt -> fold
    Marked ->
      Fold(
        ..fold,
        seen: repeat.remember(
          fold.seen,
          drafted.text,
          repeat.Sighting(part, rid, one.ts),
        ),
      )
  }
}

/// Gives a drafted record its id in `part` and applies the repeat rule for it.
fn finalize(
  fold: Fold,
  drafted: Draft,
  one: Record,
  number: Int,
  part: Int,
) -> Rendered {
  // A record the repeat rule applies to is rewritten against what was seen before.
  let body = case drafted.repeats {
    Marked -> repeat.mark(drafted.text, fold.seen, part)
    Exempt -> drafted.text
  }

  // The kept lines follow the text, and either part may be empty.
  let text = case body, drafted.kept {
    _, "" -> body
    "", kept -> kept
    _, kept -> body <> "\n" <> kept
  }

  Rendered(
    rid: "r" <> int.to_string(number),
    id: one.id,
    seq: one.seq,
    ts: one.ts,
    label: drafted.label,
    text:,
    claimable: drafted.claimable,
    before: drafted.before,
  )
}

/// A rendered record as the request shows it.
///
/// ## Examples
///
/// ```gleam
/// // render.line(r) == "[r1 Nov 30 14:20 AGENT] Done."
/// ```
pub fn line(rendered: Rendered) -> String {
  "["
  <> rendered.rid
  <> " "
  <> when.words(rendered.ts)
  <> " "
  <> label_words(rendered.label)
  <> "] "
  <> rendered.text
}

/// The words a label shows in a request.
///
/// ## Examples
///
/// ```gleam
/// assert render.label_words(render.Agent) == "AGENT"
/// ```
pub fn label_words(label: Label) -> String {
  case label {
    Person(name:, ..) -> "PERSON " <> name
    Agent -> "AGENT"
    Advisor -> "ADVISOR"
    PeerSession -> "PEER SESSION"
    OtherStrand -> "OTHER STRAND"
    OutsideTrigger -> "OUTSIDE TRIGGER"
    HarnessOrUnknown -> "HARNESS OR UNKNOWN"
    Harness -> "HARNESS"
    SubagentReport -> "SUBAGENT REPORT"
    AgentNotes -> "SAVED NOTES"
    ToolResult(tool:, outcome:) -> "RESULT " <> tool <> outcome_words(outcome)
  }
}

/// A failed result is marked.
fn outcome_words(outcome: record.Outcome) -> String {
  case outcome {
    record.Failed -> " ERROR"
    record.Succeeded -> ""
  }
}

// ---------------------------------------------------------------------------
// Drafting: what each kind of record shows, and what it never shows.
// ---------------------------------------------------------------------------

/// Drafts one record, or nothing when the record is not rendered. The
/// preceding agent message is attached to a person's message here.
fn draft(
  policy: mask.Policy,
  one: Record,
  agent: Option(Proposal),
) -> Option(Draft) {
  case one.body {
    record.Said(source:, blocks:) -> said(policy, source, blocks, agent)
    record.Responded(text:, calls:, failure:) ->
      responded(policy, text, calls, failure)
    record.Returned(tool:, text:, outcome:) ->
      returned(policy, tool, text, outcome)
    record.Compacted ->
      Some(Draft(Harness, "context compacted", "", Exempt, None, ""))
  }
}

/// Drafts a user-role message by its origin.
fn said(
  policy: mask.Policy,
  source: record.Source,
  blocks: List(String),
  agent: Option(Proposal),
) -> Option(Draft) {
  let text = string.join(blocks, "\n")

  // Only a human origin is reduced to the part the person sent. Every other
  // source is kept as text under its own label.
  case source {
    record.Human(name:, principal:) ->
      person(policy, name, principal, blocks, agent)
    record.Peer(..) -> plain(policy, PeerSession, text, 900, Exempt)
    record.Strand(..) -> plain(policy, OtherStrand, text, 900, Exempt)
    record.Trigger(..) -> plain(policy, OutsideTrigger, text, 900, Exempt)
    record.Unknown(frame:) ->
      case frame {
        record.PlainFrame -> plain(policy, HarnessOrUnknown, text, 900, Marked)
        record.AdvisorFrame -> plain(policy, Advisor, text, 900, Marked)
        record.NoticeFrame -> plain(policy, Harness, text, 400, Marked)
        record.InjectedFrame -> None
      }
  }
}

/// A person's message: only the part the person sent is claimable, and it is
/// never subject to the repeat rule. An answer to an ask and a fixed text the
/// web sent show no words. Blocks an editor attached are shown after the typed
/// words as attached material, which can never support a claim.
fn person(
  policy: mask.Policy,
  name: String,
  principal: String,
  blocks: List(String),
  agent: Option(Proposal),
) -> Option(Draft) {
  let label = Person(label_name(policy, name), principal)

  // Attached blocks follow the typed words, marked as not the person's.
  let extra = case sent.attached(blocks) {
    [] -> ""
    found ->
      "\n[attached material, not the person's words]\n"
      <> masked_clip(policy, string.join(found, "\n"), 900, 40)
  }

  // Each kind of sent part has its own words, and none but typed words claim.
  case sent.of_blocks(blocks) {
    sent.AskAnswer ->
      Some(Draft(
        label,
        "[answered an agent question. The harness keeps the answer.]" <> extra,
        "",
        Exempt,
        agent,
        "",
      ))
    sent.FixedText(_) ->
      Some(Draft(
        label,
        "[a fixed message the web sent for the person]" <> extra,
        "",
        Exempt,
        agent,
        "",
      ))
    sent.ReviewPrompt(rest:) ->
      Some(Draft(
        label,
        "[the web's review prompt. The comments and notes below were typed by the person, but nothing stored tells them from the web's headings, so they are not claimable]\n"
          <> masked_clip(policy, rest, 1800, 40)
          <> extra,
        "",
        Exempt,
        agent,
        "",
      ))
    sent.Words(words) ->
      case masked_clip(policy, words, 1800, 40), extra {
        "", "" -> None
        shown, _ -> Some(Draft(label, shown <> extra, shown, Exempt, agent, ""))
      }
  }
}

/// A display name made safe for a request's header line: one line, no
/// brackets, masked and at most 40 characters.
fn label_name(policy: mask.Policy, name: String) -> String {
  let flat =
    name
    |> mask.text(policy, _)
    |> string.replace("\n", " ")
    |> string.replace("\r", " ")
    |> string.replace("[", "(")
    |> string.replace("]", ")")
    |> string.trim

  // A name that is empty after cleaning reads as unnamed. The characters limit
  // does not bound bytes, and the name is stored in claims and in withheld
  // facts, so it is cut again to `insight.name_bytes`.
  case within_bytes(clip(flat, 40, 0), insight.name_bytes) {
    "" -> "unnamed"
    shown -> shown
  }
}

/// A text cut from the end, a character at a time, until it holds at most
/// `limit` bytes.
fn within_bytes(text: String, limit: Int) -> String {
  case insight.bytes(text) <= limit {
    True -> text
    False -> within_bytes(string.drop_end(text, 1), limit)
  }
}

/// A message kept as text under a label, clipped to `limit`.
fn plain(
  policy: mask.Policy,
  label: Label,
  text: String,
  limit: Int,
  repeats: Repeats,
) -> Option(Draft) {
  case masked_clip(policy, text, limit, 40) {
    "" -> None
    shown -> Some(Draft(label, shown, "", repeats, None, ""))
  }
}

/// The agent's response: its prose, its few kept calls, and a failed response.
fn responded(
  policy: mask.Policy,
  text: String,
  calls: List(record.Call),
  failure: Option(String),
) -> Option(Draft) {
  let prose = masked_clip(policy, text, 1800, 40)
  let lines = list.filter_map(calls, fn(call) { call_line(policy, call) })

  // A failed response is shown with the provider's reason.
  let failed = case failure {
    Some(why) -> ["RESPONSE FAILED " <> masked_clip(policy, why, 300, 40)]
    None -> []
  }

  // The repeat rule applies to the prose only. A call line or a failed
  // response is always shown whole, because the same call twice is two calls.
  let kept = list.append(lines, failed)

  // A response with no prose, no kept call and no failure is not rendered.
  case prose, kept {
    "", [] -> None
    _, _ ->
      Some(Draft(Agent, prose, prose, Marked, None, string.join(kept, "\n")))
  }
}

/// A call line for the few tools whose calls say something, or nothing.
fn call_line(policy: mask.Policy, call: record.Call) -> Result(String, Nil) {
  case call.name {
    "fs_edit" | "fs_write" ->
      Ok("CALL " <> call.name <> " " <> masked_clip(policy, call.path, 200, 40))
    name ->
      case call_limit(name) {
        Some(limit) ->
          Ok(
            "CALL "
            <> name
            <> " "
            <> masked_clip(policy, call.arguments, limit, 40),
          )
        None -> Error(Nil)
      }
  }
}

/// How many characters of a call's arguments the named tool keeps.
fn call_limit(name: String) -> Option(Int) {
  case name {
    "agent_note" -> Some(900)
    "todo" -> Some(700)
    "ask" -> Some(1500)
    "agent_spawn" | "agent_send" -> Some(500)
    "bash" -> Some(260)
    "remember" -> Some(600)
    _ -> None
  }
}

/// A tool result. Most tools' results are not shown, because they repeat what
/// the files and the agent's own words say. A failed result is shown with at
/// least 400 characters.
fn returned(
  policy: mask.Policy,
  tool: String,
  text: String,
  outcome: record.Outcome,
) -> Option(Draft) {
  let kept = result_limit(tool)

  // A failed result is shown with at least 400 characters.
  let limit = case outcome {
    record.Failed -> int.max(option.unwrap(kept, 0), 400)
    record.Succeeded -> option.unwrap(kept, 0)
  }

  // A tool whose results are not kept has no limit and renders nothing.
  case limit {
    0 -> None
    _ -> {
      let shown = masked_clip(policy, text, limit, 60)

      // A result that is empty after clipping is not rendered.
      case shown {
        "" -> None
        _ -> Some(result_draft(label_name(policy, tool), outcome, shown))
      }
    }
  }
}

/// Labels a kept result. Sub-agent reports and saved notes are repeatable,
/// because they quote what earlier records said. No other result is.
fn result_draft(tool: String, outcome: record.Outcome, shown: String) -> Draft {
  case tool, outcome {
    // A failed report or notes read is an ordinary failed tool result. It is
    // never repeatable and keeps its ERROR mark.
    _, record.Failed ->
      Draft(ToolResult(tool, outcome), shown, "", Exempt, None, "")
    "agent_wait", record.Succeeded ->
      Draft(SubagentReport, shown, "", Marked, None, "")
    "agent_notes", record.Succeeded ->
      Draft(AgentNotes, shown, "", Marked, None, "")
    _, record.Succeeded ->
      Draft(ToolResult(tool, outcome), shown, "", Exempt, None, "")
  }
}

/// How many characters of a successful result the named tool keeps.
fn result_limit(tool: String) -> Option(Int) {
  case tool {
    "agent_wait" -> Some(1600)
    "ask" -> Some(900)
    "bash" -> Some(420)
    "code_mode" -> Some(520)
    "job_poll" -> Some(300)
    "agent_notes" -> Some(600)
    "web_search" -> Some(300)
    "agent_spawn" -> Some(150)
    _ -> None
  }
}

// ---------------------------------------------------------------------------
// Clipping
// ---------------------------------------------------------------------------

/// What a clip puts where it cut a text. It is the harness's mark and not any
/// author's words, so a quote that holds it is refused.
pub const clip_marker = " […] "

/// Clips a text to about `limit` characters, keeping its start and its end.
/// Runs of blank lines collapse first. `tail` is the percentage of the limit
/// kept from the end, where an error or a conclusion usually is.
///
/// ## Examples
///
/// ```gleam
/// assert render.clip("short", 10, 40) == "short"
/// ```
///
/// ```gleam
/// assert render.clip("0123456789", 5, 40) == "012 […] 89"
/// ```
pub fn clip(text: String, limit: Int, tail: Int) -> String {
  let flat = text |> collapse_blank_lines |> string.trim
  let size = string.length(flat)

  // Text within the limit is kept whole.
  case size <= limit {
    True -> flat
    False -> {
      let end = limit * tail / 100

      // With no tail share, only the start is kept.
      case end {
        0 -> string.slice(flat, 0, limit) <> " […]"
        _ ->
          string.slice(flat, 0, limit - end)
          <> clip_marker
          <> string.slice(flat, size - end, end)
      }
    }
  }
}

/// Reduces any run of three or more newlines to two.
fn collapse_blank_lines(text: String) -> String {
  case string.contains(text, "\n\n\n") {
    True -> collapse_blank_lines(string.replace(text, "\n\n\n", "\n\n"))
    False -> text
  }
}
