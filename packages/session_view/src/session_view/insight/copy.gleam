//// The two columns of a session's saved copy that the daemon reads back:
//// `view`, the projection of protocol-change/135 section 6, and `cards`, the
//// short entries the feed's heads count from.
////
//// The catalogue keeps both as opaque text (`storage/insights`), so the
//// meaning of the text is owned here. The machine that writes a copy and the
//// reads that serve the feed both rest on these codecs, which is why they are
//// pure and total. A copy is read long after it was written, by a build that
//// may be newer, so every decoder turns any text into a typed value or a
//// typed `codec.Refusal` and never panics. An unknown `v` in a view is refused,
//// never read as the nearest version. A cell that is damaged costs only the
//// read of that one column: the other column, and every other session, are
//// unaffected.
////
//// Cards are not stored. The daemon builds them at read time from the view and
//// the reader's mark, because a card's age depends on the mark. The `cards`
//// column holds one `Entry` for each card the view can draw, as
//// `[kind, pos, since, at]`, so the heads can count what is new for any mark
//// without reading the view (135, section 6, and C7 of section 12).
////
//// ## Flow
////
//// `encode_view` → `view_to_json` → `brief_to_json` / `open_to_json` /
//// `claim_to_json` / `answer_to_json` / `gap_to_json`
////
//// `decode_view` → `view_of_json` → `brief_of_json` / `open_of_json` / ...
////
//// `encode_cards` → `entry_to_json`, and `decode_cards` → `entry_of_json`
////
//// 1. A writer builds a `View` and calls `encode_view`. The text is refused
////    if it is over the view limit or does not read back as the same value.
//// 2. A reader calls `decode_view`, which checks the size before it parses.
//// 3. `shared_author` is how a writer finds the author of an open row, from
////    the rendered records its fact cites.
//// 4. `entry_of_card` makes the entry of one built card, `bases` turns stored
////    entries into the `card.Basis` values that `card.count_new` reads.
//// 5. The field readers are the ones of the codec module, so there is one place
////    that looks inside a JSON value.
////
//// ## What the stored text does not hold
////
//// Every string is a model's, a tool's or a person's text and is data. The
//// writer clips each to `string_bytes` before it encodes, and a decoder refuses
//// a longer one (`TooLong`), because a cut text is a different text.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import session_view/insight
import session_view/insight/brief.{type Covers, type Section}
import session_view/insight/card.{type Basis, type Card}
import session_view/insight/codec.{type Refusal, Missing, Wrong}
import session_view/insight/fact.{type Claim, type Says}
import session_view/insight/input.{type Answer, type Gap}
import session_view/insight/render.{type Rendered}
import session_view/insight/spend
import session_view/insight/state.{type Counts}
import session_view/insight/validate
import session_view/insight/words

/// The most bytes a stored `view` may hold. It is the column's own check
/// (135, section 5) and is above the worst case of section 6.
pub const view_limit = 10_485_760

/// The most bytes a stored `cards` column may hold.
pub const cards_limit = 98_304

/// The most entries a `cards` column may hold: 1,000 open rows, 400 claims,
/// 232 answers, 256 gaps and 32 lines, plus the count cards have none.
pub const cards_most = 1922

/// The most bytes one stored string may hold.
pub const string_bytes = 1600

/// The most lines a stored brief may hold.
pub const lines_most = 32

/// The most answers a copy may hold (`max_open_asks` 32 and `max_settled` 200).
pub const answers_most = 232

/// The most open rows a copy may hold: every fact open.
pub const open_most = 1000

/// The most cited facts that are not open rows a copy may hold.
pub const cited_most = 384

// ---------------------------------------------------------------------------
// The view
// ---------------------------------------------------------------------------

/// The kind a stored line carries: the kind its cited facts share, or the name
/// of its section when they differ. It has no `Settled` and no count kind,
/// because whether a line's facts have all closed is worked out when the cards
/// are built, from the facts as they stand then.
pub type LineKind {
  Status
  Decision
  Outcome
  Change
  Milestone
  Event
  Progress
  Blocker
  Caveat
}

/// One line of the brief as the copy holds it.
pub type LineRow {
  LineRow(
    /// `b<brief at>.<section letter><index>`, the name a mark uses.
    id: String,
    section: Section,
    text: String,
    kind: LineKind,
    /// The newest of the cited facts' positions (a store sequence).
    pos: Int,
    /// The largest `since` of the cited facts.
    since: Int,
    /// The time of the record at `pos`, in Unix milliseconds.
    at: Int,
    /// The numbers of the facts it cites, at least one.
    cites: List(Int),
    /// Whether a cited fact moved on since the line was written.
    changed: input.Currency,
  )
}

/// The brief a copy was made from.
pub type BriefView {
  BriefView(
    /// The brief's number, from 1.
    number: Int,
    /// When it was written, in Unix milliseconds.
    at: Int,
    /// The point it covers, or nothing when that record is off the lineage.
    covers: Option(Covers),
    model: String,
    lines: List(LineRow),
    /// For each fact a line cites, the number of the first brief of the run
    /// that cites it in its present standing.
    since: List(#(Int, Int)),
  )
}

/// The kind and quote of a fact that a line cites and that is not an open row,
/// so a saved session can open the sources of a line.
pub type Cited {
  Cited(n: Int, kind: fact.Kind, quote: String)
}

/// An open blocker or caveat, with its words or the author of the words that
/// were withheld.
pub type Open {
  Open(
    n: Int,
    problem: input.Problem,
    pos: Int,
    at: Int,
    says: Says,
    quote: String,
    settlement: input.Settlement,
    /// When the extraction request stopped showing the fact, if it did.
    unseen_since: Option(Int),
    /// For a row with words, who wrote its quote, when that is known
    /// (`input.Row.author`). A withheld row's author is in `says`, so this is
    /// `None` for it, and a text that gives both is refused. The member is
    /// left out of the text when there is no author, and may take at most
    /// `insight.open_author_bytes` bytes.
    author: Option(fact.Author),
  )
}

/// A claim about a person and the position of its message.
pub type ClaimRow {
  ClaimRow(claim: Claim, pos: Int)
}

/// What the budget stood at when the copy was written.
pub type Budget {
  Budget(
    extract_used: Int,
    extract_limit: Int,
    brief_used: Int,
    brief_limit: Int,
    basis: spend.Basis,
  )
}

/// The projection of one session's insights, section 6 of protocol-change/135.
pub type View {
  View(
    /// `None` until a brief has been written.
    brief: Option(BriefView),
    cited: List(Cited),
    open: List(Open),
    claims: List(ClaimRow),
    answers: List(Answer),
    gaps: List(Gap),
    harness: Counts,
    budget: Budget,
  )
}

/// The author a copy may record for an open problem: the one author that every
/// record the fact cites shares for its quote. The caller, which writes the
/// copy, gives every cited record as it was rendered, and the fact's quote, and
/// puts the result in `assemble.Stored.authors`.
///
/// A record's author is the author of its words, so a person's message that
/// holds the quote only in attached material is the attachment and not the
/// person (`validate.quoted_author`). There is no author when the records
/// differ, when no record holds the quote (a person is never credited with
/// words that nothing shows they wrote), when there are no records, and when
/// the stored member would be over `insight.open_author_bytes`. Authors are
/// compared before they are cut to their stored limits, so two people whose
/// long names would both be cut to the same words are still two authors. The
/// one returned is held to `fact.bounded`.
///
/// Whether this daemon knows a person is not asked here. `assemble` asks it
/// when it builds the row.
///
/// ## Examples
///
/// ```gleam
/// assert copy.shared_author([], "a quote") == None
/// ```
pub fn shared_author(
  records: List(Rendered),
  quote: String,
) -> Option(fact.Author) {
  let shown =
    list.any(records, fn(one) {
      words.contains_quote(one.claimable, quote)
      || words.contains_quote(one.text, quote)
    })
  let authors =
    records |> list.map(validate.quoted_author(_, quote)) |> list.unique

  // One author, for words that a cited record does hold, is the only case that
  // credits anyone.
  case shown, authors {
    True, [only] -> recordable(fact.bounded(only))
    True, [] | True, [_, _, ..] | False, _ -> None
  }
}

/// An author whose stored member fits its limit, or nothing.
fn recordable(author: fact.Author) -> Option(fact.Author) {
  case codec.author_member_bytes(author) <= insight.open_author_bytes {
    True -> Some(author)
    False -> None
  }
}

/// A view as the text of the column. It is refused when it is over
/// `view_limit`, and when it does not read back as the same value, which is
/// what a text longer than `string_bytes` or a list over its bound does.
/// A writer that is refused writes a `too_large` row and never a partial one.
///
/// ## Examples
///
/// ```gleam
/// let view = copy.empty_view()
/// let assert Ok(text) = copy.encode_view(view)
/// assert copy.decode_view(text) == Ok(view)
/// ```
pub fn encode_view(view: View) -> Result(String, Refusal) {
  let text = json.to_string(view_to_json(view))

  // The text is checked against the same rules a reader applies.
  use sized <- result.try(sized(text, view_limit))
  use back <- result.try(decode_view(sized))

  // A text that reads back as another value is refused, not written.
  case back == view {
    True -> Ok(sized)
    False -> Error(Wrong("view"))
  }
}

/// Reads the text of a `view` column. Total: any text is a view or a typed
/// refusal.
///
/// ## Examples
///
/// ```gleam
/// assert copy.decode_view("not json") == Error(codec.Unreadable)
/// ```
pub fn decode_view(text: String) -> Result(View, Refusal) {
  use sized <- result.try(sized(text, view_limit))

  codec.parse(sized) |> result.try(view_of_json)
}

/// A view with no brief and nothing else, which a session with no facts has.
///
/// ## Examples
///
/// ```gleam
/// assert copy.empty_view().brief == None
/// ```
pub fn empty_view() -> View {
  View(
    brief: None,
    cited: [],
    open: [],
    claims: [],
    answers: [],
    gaps: [],
    harness: state.Counts(failed_responses: 0, continues_after_failure: 0),
    budget: Budget(0, 0, 0, 0, spend.Estimate),
  )
}

/// The text if it is within `limit` bytes, and `TooLarge` with its size if not.
fn sized(text: String, limit: Int) -> Result(String, Refusal) {
  let size = insight.bytes(text)

  // A text over the limit is refused with the size it had.
  case size > limit {
    True -> Error(codec.TooLarge(size))
    False -> Ok(text)
  }
}

/// A view as JSON.
pub fn view_to_json(view: View) -> JsonValue {
  json.Object([
    #("v", json.Int(codec.version)),
    #("brief", case view.brief {
      Some(one) -> brief_to_json(one)
      None -> json.Null
    }),
    #("cited", array(view.cited, cited_to_json)),
    #("open", array(view.open, open_to_json)),
    #("claims", array(view.claims, claim_to_json)),
    #("answers", array(view.answers, answer_to_json)),
    #("gaps", array(view.gaps, gap_to_json)),
    #("harness", harness_to_json(view.harness)),
    #("budget", budget_to_json(view.budget)),
  ])
}

/// Reads a view. A version this build does not read is refused.
///
/// ## Examples
///
/// ```gleam
/// assert copy.view_of_json(json.Null) == Error(codec.NotAnObject)
/// ```
pub fn view_of_json(value: JsonValue) -> Result(View, Refusal) {
  use fields <- result.try(codec.versioned(value))
  use brief <- result.try(optional_member(fields, "brief", brief_of_json))
  use cited <- result.try(bounded(fields, "cited", cited_most, cited_of_json))
  use open <- result.try(bounded(fields, "open", open_most, open_of_json))
  use claims <- result.try(bounded(
    fields,
    "claims",
    insight.claims_most,
    claim_of_json,
  ))
  use answers <- result.try(bounded(
    fields,
    "answers",
    answers_most,
    answer_of_json,
  ))
  use gaps <- result.try(bounded(fields, "gaps", insight.ends_most, gap_of_json))
  use harness <- result.try(
    codec.member(fields, "harness") |> result.try(harness_of_json),
  )
  use budget <- result.try(
    codec.member(fields, "budget") |> result.try(budget_of_json),
  )

  Ok(View(brief:, cited:, open:, claims:, answers:, gaps:, harness:, budget:))
}

// ---------------------------------------------------------------------------
// The brief
// ---------------------------------------------------------------------------

/// A brief and its lines as JSON.
fn brief_to_json(one: BriefView) -> JsonValue {
  json.Object([
    #("number", json.Int(one.number)),
    #("at", json.Int(one.at)),
    #("covers", case one.covers {
      Some(brief.Covers(entry:, seq:, at:)) ->
        json.Object([
          #("entry", json.String(entry)),
          #("seq", json.Int(seq)),
          #("at", json.Int(at)),
        ])
      None -> json.Null
    }),
    #("model", json.String(one.model)),
    #("lines", array(one.lines, line_to_json)),
    #(
      "since",
      array(one.since, fn(pair) {
        json.Array([json.Int(pair.0), json.Int(pair.1)])
      }),
    ),
  ])
}

/// Reads a brief. Its number is at least 1 and its model 1 to 128 bytes.
fn brief_of_json(value: JsonValue) -> Result(BriefView, Refusal) {
  use fields <- result.try(codec.object(value))
  use number <- result.try(codec.count_at(fields, "number"))
  use at <- result.try(codec.time_at(fields, "at"))
  use covers <- result.try(covers_at(fields))
  use model <- result.try(
    codec.text_at(fields, "model")
    |> result.try(codec.within(_, insight.model_bytes_most, "model")),
  )
  use lines <- result.try(bounded(fields, "lines", lines_most, line_of_json))
  use since <- result.try(bounded(
    fields,
    "since",
    insight.since_most,
    pair_of_json,
  ))

  // A stored brief is numbered from 1 and names its model.
  case number >= 1 && model != "" {
    True -> Ok(BriefView(number:, at:, covers:, model:, lines:, since:))
    False -> Error(Wrong("number or model"))
  }
}

/// Reads the point a brief covers, which may be null.
fn covers_at(
  fields: List(#(String, JsonValue)),
) -> Result(Option(Covers), Refusal) {
  optional_member(fields, "covers", fn(value) {
    use inner <- result.try(codec.object(value))
    use entry <- result.try(codec.text_at(inner, "entry"))
    use seq <- result.try(codec.count_at(inner, "seq"))
    use at <- result.try(codec.time_at(inner, "at"))

    Ok(brief.Covers(entry:, seq:, at:))
  })
}

/// A pair of a fact and a brief number.
fn pair_of_json(value: JsonValue) -> Result(#(Int, Int), Refusal) {
  // A pair is exactly two whole numbers.
  case value {
    json.Array([first, second]) -> {
      use fact <- result.try(codec.int_of_json(first))
      use number <- result.try(codec.int_of_json(second))

      Ok(#(fact, number))
    }
    _ -> Error(Wrong("since"))
  }
}

/// A line as JSON.
fn line_to_json(line: LineRow) -> JsonValue {
  json.Object([
    #("id", json.String(line.id)),
    #("section", json.String(section_word(line.section))),
    #("text", json.String(line.text)),
    #("kind", json.String(line_kind_word(line.kind))),
    #("pos", json.Int(line.pos)),
    #("since", json.Int(line.since)),
    #("at", json.Int(line.at)),
    #("cites", json.Array(list.map(line.cites, json.Int))),
    #("changed", json.String(changed_word(line.changed))),
  ])
}

/// Reads a line. It cites at least one fact, at most
/// `insight.line_cites_most`.
fn line_of_json(value: JsonValue) -> Result(LineRow, Refusal) {
  use fields <- result.try(codec.object(value))
  use id <- result.try(text_at(fields, "id"))
  use section <- result.try(
    codec.text_at(fields, "section") |> result.try(section_of_word),
  )
  use text <- result.try(text_at(fields, "text"))
  use kind <- result.try(
    codec.text_at(fields, "kind") |> result.try(line_kind_of_word),
  )
  use pos <- result.try(codec.count_at(fields, "pos"))
  use since <- result.try(codec.count_at(fields, "since"))
  use at <- result.try(codec.time_at(fields, "at"))
  use cites <- result.try(bounded(
    fields,
    "cites",
    insight.line_cites_most,
    codec.int_of_json,
  ))
  use changed <- result.try(
    codec.text_at(fields, "changed") |> result.try(changed_of_word),
  )

  // A line cites at least one fact.
  case cites {
    [] -> Error(Wrong("cites"))
    [_, ..] ->
      Ok(LineRow(
        id:,
        section:,
        text:,
        kind:,
        pos:,
        since:,
        at:,
        cites:,
        changed:,
      ))
  }
}

/// A section's word.
fn section_word(section: Section) -> String {
  case section {
    brief.Where -> "where"
    brief.Decisions -> "decisions"
    brief.Results -> "results"
    brief.Open -> "open"
    brief.Changes -> "changes"
  }
}

/// The section a word names.
fn section_of_word(word: String) -> Result(Section, Refusal) {
  case word {
    "where" -> Ok(brief.Where)
    "decisions" -> Ok(brief.Decisions)
    "results" -> Ok(brief.Results)
    "open" -> Ok(brief.Open)
    "changes" -> Ok(brief.Changes)
    _ -> Error(Wrong("section"))
  }
}

/// A line kind's word.
fn line_kind_word(kind: LineKind) -> String {
  case kind {
    Status -> "status"
    Decision -> "decision"
    Outcome -> "outcome"
    Change -> "change"
    Milestone -> "milestone"
    Event -> "event"
    Progress -> "progress"
    Blocker -> "blocker"
    Caveat -> "caveat"
  }
}

/// The line kind a word names.
fn line_kind_of_word(word: String) -> Result(LineKind, Refusal) {
  case word {
    "status" -> Ok(Status)
    "decision" -> Ok(Decision)
    "outcome" -> Ok(Outcome)
    "change" -> Ok(Change)
    "milestone" -> Ok(Milestone)
    "event" -> Ok(Event)
    "progress" -> Ok(Progress)
    "blocker" -> Ok(Blocker)
    "caveat" -> Ok(Caveat)
    _ -> Error(Wrong("kind"))
  }
}

/// Whether a line's facts moved on, as the word the copy stores.
fn changed_word(changed: input.Currency) -> String {
  case changed {
    input.Current -> "no"
    input.ChangedSince -> "yes"
  }
}

/// The currency a word names.
fn changed_of_word(word: String) -> Result(input.Currency, Refusal) {
  case word {
    "no" -> Ok(input.Current)
    "yes" -> Ok(input.ChangedSince)
    _ -> Error(Wrong("changed"))
  }
}

// ---------------------------------------------------------------------------
// Cited facts and open rows
// ---------------------------------------------------------------------------

/// A cited fact as JSON.
fn cited_to_json(one: Cited) -> JsonValue {
  json.Object([
    #("n", json.Int(one.n)),
    #("kind", json.String(fact.kind_word(one.kind))),
    #("quote", json.String(one.quote)),
  ])
}

/// Reads a cited fact.
fn cited_of_json(value: JsonValue) -> Result(Cited, Refusal) {
  use fields <- result.try(codec.object(value))
  use n <- result.try(fact_number(fields))
  use kind <- result.try(fact_kind_at(fields))
  use quote <- result.try(text_at(fields, "quote"))

  Ok(Cited(n:, kind:, quote:))
}

/// An open row as JSON. A row whose words were withheld has empty text and no
/// reason, and names the author of the record it quotes.
fn open_to_json(one: Open) -> JsonValue {
  // A withheld row stores no words, only the author of the quoted record.
  let #(text, why, withheld) = case one.says {
    fact.Says(text:, why:) -> #(text, codec.optional_text(why), json.Null)
    fact.Withheld(author:) -> #("", json.Null, codec.author_to_json(author))
  }

  json.Object(
    list.flatten([
      [
        #("n", json.Int(one.n)),
        #("kind", json.String(problem_word(one.problem))),
        #("pos", json.Int(one.pos)),
        #("at", json.Int(one.at)),
        #("text", json.String(text)),
        #("why", why),
        #("withheld", withheld),
        #("quote", json.String(one.quote)),
      ],
      settlement_to_json(one.settlement),
      [#("unseen_since", optional_int(one.unseen_since))],
      author_member(one.author),
    ]),
  )
}

/// The author of an open row as the members to add, none when there is none.
fn author_member(author: Option(fact.Author)) -> List(#(String, JsonValue)) {
  case author {
    Some(one) -> [#("author", codec.author_to_json(one))]
    None -> []
  }
}

/// Reads an open row.
fn open_of_json(value: JsonValue) -> Result(Open, Refusal) {
  use fields <- result.try(codec.object(value))
  use n <- result.try(fact_number(fields))
  use problem <- result.try(
    codec.text_at(fields, "kind") |> result.try(problem_of_word),
  )
  use pos <- result.try(codec.count_at(fields, "pos"))
  use at <- result.try(codec.time_at(fields, "at"))
  use says <- result.try(says_of_fields(fields))
  use quote <- result.try(text_at(fields, "quote"))
  use settlement <- result.try(settlement_of_fields(fields))
  use unseen_since <- result.try(optional_count_at(fields, "unseen_since"))
  use author <- result.try(open_author_of_fields(fields, says))

  Ok(Open(
    n:,
    problem:,
    pos:,
    at:,
    says:,
    quote:,
    settlement:,
    unseen_since:,
    author:,
  ))
}

/// Reads the author of an open row, which may be absent or null. A withheld
/// row names its author in `says`, so a second one is damage.
fn open_author_of_fields(
  fields: List(#(String, JsonValue)),
  says: Says,
) -> Result(Option(fact.Author), Refusal) {
  use found <- result.try(optional_member(
    fields,
    "author",
    stored_author_of_json,
  ))

  // One row has one place for its author.
  case says, found {
    fact.Withheld(..), Some(_) -> Error(Wrong("author"))
    fact.Withheld(..), None | fact.Says(..), _ -> Ok(found)
  }
}

/// Reads an author member. A value that is not an author is damage, and so is
/// one whose member is over `insight.open_author_bytes`.
fn stored_author_of_json(value: JsonValue) -> Result(fact.Author, Refusal) {
  use author <- result.try(
    codec.author_of_json(value) |> result.replace_error(Wrong("author")),
  )

  // A longer author is one a writer never records.
  case codec.author_member_bytes(author) <= insight.open_author_bytes {
    True -> Ok(author)
    False -> Error(codec.TooLong("author"))
  }
}

/// Reads the words of a row: its text and reason, or the author of the words
/// that were withheld.
fn says_of_fields(fields: List(#(String, JsonValue))) -> Result(Says, Refusal) {
  // A row names an author when its words were withheld, and its words otherwise.
  case list.key_find(fields, "withheld") {
    Ok(json.Null) | Error(Nil) -> {
      use text <- result.try(text_at(fields, "text"))
      use why <- result.try(optional_text_at(fields, "why"))

      Ok(fact.Says(text, why))
    }
    Ok(author) -> codec.author_of_json(author) |> result.map(fact.Withheld)
  }
}

/// A problem's word.
fn problem_word(problem: input.Problem) -> String {
  case problem {
    input.OpenBlocker -> "blocker"
    input.OpenCaveat -> "caveat"
  }
}

/// The problem a word names. Only a blocker or a caveat is open.
fn problem_of_word(word: String) -> Result(input.Problem, Refusal) {
  case word {
    "blocker" -> Ok(input.OpenBlocker)
    "caveat" -> Ok(input.OpenCaveat)
    _ -> Error(Wrong("kind"))
  }
}

/// The fields a settlement is stored as: a word, the fact that settled it and
/// the fact that corrected that.
fn settlement_to_json(
  settlement: input.Settlement,
) -> List(#(String, JsonValue)) {
  case settlement {
    input.Unsettled -> [
      #("standing", json.String("current")),
      #("by", json.Null),
    ]
    input.AgentSaysSettled(by:) -> [
      #("standing", json.String("claimed_closed")),
      #("by", json.Int(by)),
    ]
    input.SettlementCorrected(by:, corrected_by:) -> [
      #("standing", json.String("reopened")),
      #("by", json.Int(by)),
      #("corrected_by", json.Int(corrected_by)),
    ]
  }
}

/// Reads a settlement. A word that needs a fact and has none is refused.
fn settlement_of_fields(
  fields: List(#(String, JsonValue)),
) -> Result(input.Settlement, Refusal) {
  use word <- result.try(codec.text_at(fields, "standing"))
  use by <- result.try(optional_count_at(fields, "by"))
  use corrected_by <- result.try(optional_count_at(fields, "corrected_by"))

  // Each word needs the facts it names, and only those.
  case word, by, corrected_by {
    "current", None, None -> Ok(input.Unsettled)
    "claimed_closed", Some(by), None -> Ok(input.AgentSaysSettled(by))
    "reopened", Some(by), Some(corrected_by) ->
      Ok(input.SettlementCorrected(by, corrected_by))
    _, _, _ -> Error(Wrong("standing"))
  }
}

// ---------------------------------------------------------------------------
// Claims, answers, gaps, harness and budget
// ---------------------------------------------------------------------------

/// A claim row as JSON.
fn claim_to_json(row: ClaimRow) -> JsonValue {
  let claim = row.claim

  json.Object([
    #("n", json.Int(claim.n)),
    #("principal", json.String(claim.principal)),
    #("name", json.String(claim.name)),
    #("act", json.String(fact.act_word(claim.act))),
    #("text", json.String(claim.text)),
    #("message", json.String(claim.message)),
    #("pos", json.Int(row.pos)),
    #("at", json.Int(claim.at)),
    #("quote", json.String(claim.quote)),
    #("accepts", case claim.accepts {
      Some(fact.Accepts(entry:, quote:)) ->
        json.Object([
          #("entry", json.String(entry)),
          #("quote", json.String(quote)),
        ])
      None -> json.Null
    }),
  ])
}

/// Reads a claim row. Its principal is never empty.
fn claim_of_json(value: JsonValue) -> Result(ClaimRow, Refusal) {
  use fields <- result.try(codec.object(value))
  use n <- result.try(fact_number(fields))
  use principal <- result.try(principal_at(fields))
  use name <- result.try(text_at(fields, "name"))
  use act <- result.try(
    codec.text_at(fields, "act")
    |> result.try(fn(word) {
      fact.act_of_word(word) |> result.replace_error(Wrong("act"))
    }),
  )
  use text <- result.try(text_at(fields, "text"))
  use message <- result.try(text_at(fields, "message"))
  use pos <- result.try(codec.count_at(fields, "pos"))
  use at <- result.try(codec.time_at(fields, "at"))
  use quote <- result.try(text_at(fields, "quote"))
  use accepts <- result.try(optional_member(fields, "accepts", accepts_of_json))

  let claim =
    fact.Claim(
      n:,
      act:,
      text:,
      principal:,
      name:,
      message:,
      quote:,
      accepts:,
      at:,
    )

  Ok(ClaimRow(claim:, pos:))
}

/// Reads what a claim accepted.
fn accepts_of_json(value: JsonValue) -> Result(fact.Accepts, Refusal) {
  use inner <- result.try(codec.object(value))
  use entry <- result.try(text_at(inner, "entry"))
  use quote <- result.try(text_at(inner, "quote"))

  Ok(fact.Accepts(entry:, quote:))
}

/// An answer as JSON.
fn answer_to_json(one: Answer) -> JsonValue {
  json.Object([
    #("ask", json.String(one.ask)),
    #("principal", json.String(one.principal)),
    #("name", json.String(one.name)),
    #("question", json.String(one.question)),
    #("answer", json.String(one.answer)),
    #("pos", json.Int(one.place.seq)),
    #("at", json.Int(one.place.at)),
  ])
}

/// Reads an answer. Its principal is never empty.
fn answer_of_json(value: JsonValue) -> Result(Answer, Refusal) {
  use fields <- result.try(codec.object(value))
  use ask <- result.try(text_at(fields, "ask"))
  use principal <- result.try(principal_at(fields))
  use name <- result.try(text_at(fields, "name"))
  use question <- result.try(text_at(fields, "question"))
  use answer <- result.try(text_at(fields, "answer"))
  use pos <- result.try(codec.count_at(fields, "pos"))
  use at <- result.try(codec.time_at(fields, "at"))

  Ok(input.Answer(
    ask:,
    principal:,
    name:,
    question:,
    answer:,
    place: input.Position(pos, at),
  ))
}

/// A gap as JSON. Its position is its `to_seq`.
fn gap_to_json(one: Gap) -> JsonValue {
  json.Object([
    #("from_seq", json.Int(one.from_seq)),
    #("to_seq", json.Int(one.to_seq)),
    #("at", json.Int(one.place.at)),
  ])
}

/// Reads a gap. It runs forward, and its position is its `to_seq`.
fn gap_of_json(value: JsonValue) -> Result(Gap, Refusal) {
  use fields <- result.try(codec.object(value))
  use from_seq <- result.try(codec.count_at(fields, "from_seq"))
  use to_seq <- result.try(codec.count_at(fields, "to_seq"))
  use at <- result.try(codec.time_at(fields, "at"))

  // A gap runs forward from its first record to its last.
  case from_seq <= to_seq {
    True -> Ok(input.Gap(from_seq:, to_seq:, place: input.Position(to_seq, at)))
    False -> Error(Wrong("from_seq"))
  }
}

/// The harness's counts as JSON.
fn harness_to_json(counts: Counts) -> JsonValue {
  json.Object([
    #("failed_responses", json.Int(counts.failed_responses)),
    #("continues_after_failure", json.Int(counts.continues_after_failure)),
  ])
}

/// Reads the harness's counts.
fn harness_of_json(value: JsonValue) -> Result(Counts, Refusal) {
  use fields <- result.try(codec.object(value))
  use failed <- result.try(codec.count_at(fields, "failed_responses"))
  use continues <- result.try(codec.count_at(fields, "continues_after_failure"))

  Ok(state.Counts(failed_responses: failed, continues_after_failure: continues))
}

/// The budget as JSON.
fn budget_to_json(budget: Budget) -> JsonValue {
  json.Object([
    #("extract_used", json.Int(budget.extract_used)),
    #("extract_limit", json.Int(budget.extract_limit)),
    #("brief_used", json.Int(budget.brief_used)),
    #("brief_limit", json.Int(budget.brief_limit)),
    #("basis", json.String(basis_word(budget.basis))),
  ])
}

/// Reads the budget.
fn budget_of_json(value: JsonValue) -> Result(Budget, Refusal) {
  use fields <- result.try(codec.object(value))
  use extract_used <- result.try(codec.count_at(fields, "extract_used"))
  use extract_limit <- result.try(codec.count_at(fields, "extract_limit"))
  use brief_used <- result.try(codec.count_at(fields, "brief_used"))
  use brief_limit <- result.try(codec.count_at(fields, "brief_limit"))
  use basis <- result.try(
    codec.text_at(fields, "basis") |> result.try(basis_of_word),
  )

  Ok(Budget(extract_used:, extract_limit:, brief_used:, brief_limit:, basis:))
}

/// A budget basis's word.
fn basis_word(basis: spend.Basis) -> String {
  case basis {
    spend.Enforced -> "enforced"
    spend.Estimate -> "estimate"
  }
}

/// The budget basis a word names.
fn basis_of_word(word: String) -> Result(spend.Basis, Refusal) {
  case word {
    "enforced" -> Ok(spend.Enforced)
    "estimate" -> Ok(spend.Estimate)
    _ -> Error(Wrong("basis"))
  }
}

// ---------------------------------------------------------------------------
// The cards column
// ---------------------------------------------------------------------------

/// Which kind of card an entry stands for. The letters are the stored form.
pub type EntryKind {
  /// `l`: a line of the brief.
  LineEntry

  /// `o`: an open row.
  OpenEntry

  /// `w`: an open row whose words were withheld.
  WaitingEntry

  /// `c`: a claim.
  ClaimEntry

  /// `a`: an answer.
  AnswerEntry

  /// `g`: a gap.
  GapEntry
}

/// One entry of the `cards` column: the card's position, its `since` (0 for
/// every card but a line) and its time in Unix milliseconds.
pub type Entry {
  Entry(kind: EntryKind, pos: Int, since: Int, at: Int)
}

/// The entry of a built card, or nothing for a count, which has no position
/// and is never new.
///
/// ## Examples
///
/// ```gleam
/// let count = card.Tally(card.Count(card.FailedResponses, 3))
/// assert copy.entry_of_card(count) == None
/// ```
pub fn entry_of_card(one: Card) -> Option(Entry) {
  case one {
    card.Tally(..) -> None
    card.Dated(position:, content:, ..) ->
      Some(case content {
        card.LineCard(since:, ..) ->
          Entry(LineEntry, position.seq, since, position.at)
        card.OpenCard(..) -> plain(OpenEntry, position)
        card.WaitingCard(..) -> plain(WaitingEntry, position)
        card.ClaimCard(..) -> plain(ClaimEntry, position)
        card.AnswerCard(..) -> plain(AnswerEntry, position)
        card.GapCard(..) -> plain(GapEntry, position)
      })
  }
}

/// An entry whose `since` is 0.
fn plain(kind: EntryKind, position: input.Position) -> Entry {
  Entry(kind, position.seq, 0, position.at)
}

/// The way an entry's age is asked: by position and `since` for a line, and by
/// position alone for every other card. This is what `card.basis_of` gives the
/// card the entry was made from.
///
/// ## Examples
///
/// ```gleam
/// let entry = copy.Entry(copy.GapEntry, 9, 0, 1)
/// assert copy.basis_of(entry) == card.OnlyPosition(9)
/// ```
pub fn basis_of(entry: Entry) -> Basis {
  case entry.kind {
    LineEntry -> card.PositionAndSince(entry.pos, entry.since)
    OpenEntry | WaitingEntry | ClaimEntry | AnswerEntry | GapEntry ->
      card.OnlyPosition(entry.pos)
  }
}

/// The bases of a column's entries, in order, for `card.count_new`.
///
/// ## Examples
///
/// ```gleam
/// assert copy.bases([]) == []
/// ```
pub fn bases(entries: List(Entry)) -> List(Basis) {
  list.map(entries, basis_of)
}

/// The text of a `cards` column. It is refused when it is over `cards_limit`
/// bytes or `cards_most` entries, and the machine then writes a `too_large`
/// row and never a partial one.
///
/// ## Examples
///
/// ```gleam
/// assert copy.encode_cards([copy.Entry(copy.GapEntry, 9, 0, 1)])
///   == Ok("[[\"g\",9,0,1]]")
/// ```
pub fn encode_cards(entries: List(Entry)) -> Result(String, Refusal) {
  use <- bool_guard(list.length(entries) > cards_most, Wrong("cards"))

  json.Array(list.map(entries, entry_to_json))
  |> json.to_string
  |> sized(cards_limit)
}

/// Reads the text of a `cards` column. Total: any text is a list of entries or
/// a typed refusal, and one damaged entry refuses the column, because a count
/// over fewer entries than the view has would say the reader is caught up.
///
/// ## Examples
///
/// ```gleam
/// assert copy.decode_cards("[]") == Ok([])
/// ```
pub fn decode_cards(text: String) -> Result(List(Entry), Refusal) {
  use sized <- result.try(sized(text, cards_limit))
  use value <- result.try(codec.parse(sized))

  // The column is an array of entries and nothing else.
  case value {
    json.Array(items) -> {
      use <- bool_guard(list.length(items) > cards_most, Wrong("cards"))

      list.try_map(items, entry_of_json)
    }
    _ -> Error(Wrong("cards"))
  }
}

/// An entry as `[kind, pos, since, at]`.
fn entry_to_json(entry: Entry) -> JsonValue {
  json.Array([
    json.String(entry_letter(entry.kind)),
    json.Int(entry.pos),
    json.Int(entry.since),
    json.Int(entry.at),
  ])
}

/// Reads an entry. Only a line has a `since` above 0.
fn entry_of_json(value: JsonValue) -> Result(Entry, Refusal) {
  // An entry is an array of a letter and three numbers.
  case value {
    json.Array([json.String(letter), pos, since, at]) -> {
      use kind <- result.try(entry_kind_of_letter(letter))
      use pos <- result.try(codec.int_of_json(pos))
      use since <- result.try(codec.int_of_json(since))
      use at <- result.try(time_of_json(at))

      // Only a line has a `since`; every other card stores 0.
      case kind, since {
        LineEntry, _ | _, 0 -> Ok(Entry(kind:, pos:, since:, at:))
        _, _ -> Error(Wrong("since"))
      }
    }
    _ -> Error(Wrong("entry"))
  }
}

/// A time that may be negative.
fn time_of_json(value: JsonValue) -> Result(Int, Refusal) {
  case value {
    json.Int(at) -> Ok(at)
    _ -> Error(Wrong("at"))
  }
}

/// The stored letter of an entry's kind.
fn entry_letter(kind: EntryKind) -> String {
  case kind {
    LineEntry -> "l"
    OpenEntry -> "o"
    WaitingEntry -> "w"
    ClaimEntry -> "c"
    AnswerEntry -> "a"
    GapEntry -> "g"
  }
}

/// The entry kind a letter names.
fn entry_kind_of_letter(letter: String) -> Result(EntryKind, Refusal) {
  case letter {
    "l" -> Ok(LineEntry)
    "o" -> Ok(OpenEntry)
    "w" -> Ok(WaitingEntry)
    "c" -> Ok(ClaimEntry)
    "a" -> Ok(AnswerEntry)
    "g" -> Ok(GapEntry)
    _ -> Error(Wrong("kind"))
  }
}

// ---------------------------------------------------------------------------
// Field readers
// ---------------------------------------------------------------------------

/// Returns `refusal` when `refuse` holds, and continues otherwise.
fn bool_guard(
  refuse: Bool,
  refusal: Refusal,
  continue: fn() -> Result(a, Refusal),
) -> Result(a, Refusal) {
  case refuse {
    True -> Error(refusal)
    False -> continue()
  }
}

/// A string member of at most `string_bytes`.
fn text_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, Refusal) {
  codec.text_at(fields, key) |> result.try(codec.within(_, string_bytes, key))
}

/// A string member that may be null, of at most `string_bytes`.
fn optional_text_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(String), Refusal) {
  use found <- result.try(codec.optional_text_at(fields, key))

  // An absent or null reason is no reason; a text is checked against its bound.
  case found {
    Some(text) -> codec.within(text, string_bytes, key) |> result.map(Some)
    None -> Ok(None)
  }
}

/// A count member that may be null.
fn optional_count_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(Int), Refusal) {
  optional_member(fields, key, codec.int_of_json)
}

/// A member that may be null or absent, read with `read` when it is there.
fn optional_member(
  fields: List(#(String, JsonValue)),
  key: String,
  read: fn(JsonValue) -> Result(a, Refusal),
) -> Result(Option(a), Refusal) {
  case list.key_find(fields, key) {
    Ok(json.Null) | Error(Nil) -> Ok(None)
    Ok(found) -> read(found) |> result.map(Some)
  }
}

/// A fact's number, from 1.
fn fact_number(fields: List(#(String, JsonValue))) -> Result(Int, Refusal) {
  use n <- result.try(codec.count_at(fields, "n"))

  // A fact's number starts at one.
  case n >= 1 {
    True -> Ok(n)
    False -> Error(Wrong("n"))
  }
}

/// A fact's kind.
fn fact_kind_at(
  fields: List(#(String, JsonValue)),
) -> Result(fact.Kind, Refusal) {
  use word <- result.try(codec.text_at(fields, "kind"))

  fact.kind_of_word(word) |> result.replace_error(Wrong("kind"))
}

/// A principal's id, which is never empty.
fn principal_at(fields: List(#(String, JsonValue))) -> Result(String, Refusal) {
  use id <- result.try(
    codec.text_at(fields, "principal")
    |> result.try(codec.within(_, insight.principal_bytes, "principal")),
  )

  // A principal is never empty.
  case id {
    "" -> Error(Wrong("principal"))
    _ -> Ok(id)
  }
}

/// A list member of at most `most` items, each read with `read`. A longer list
/// is refused before its items are read.
fn bounded(
  fields: List(#(String, JsonValue)),
  key: String,
  most: Int,
  read: fn(JsonValue) -> Result(a, Refusal),
) -> Result(List(a), Refusal) {
  use found <- result.try(
    list.key_find(fields, key) |> result.replace_error(Missing(key)),
  )

  // A list member must be an array.
  case found {
    json.Array(items) -> {
      use <- bool_guard(list.drop(items, most) != [], Wrong(key))

      list.try_map(items, read)
    }
    _ -> Error(Wrong(key))
  }
}

/// A list of values as JSON.
fn array(items: List(a), write: fn(a) -> JsonValue) -> JsonValue {
  json.Array(list.map(items, write))
}

/// An optional count as JSON.
fn optional_int(value: Option(Int)) -> JsonValue {
  case value {
    Some(n) -> json.Int(n)
    None -> json.Null
  }
}
