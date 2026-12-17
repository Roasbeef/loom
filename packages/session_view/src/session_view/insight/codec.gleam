//// The JSON form of every cell insights stores: fact, claim, state, spend and
//// brief.
////
//// A cell is read long after it was written, by a build that may be newer
//// than the one that wrote it, and from a store the model's output once
//// passed through. So every decoder is total: any JSON value is either a
//// cell or a typed `Refusal`, and none panics. Each cell carries a version.
//// An unknown version is refused, never read as the nearest one, so a newer
//// writer cannot be misread by an older reader.
////
//// A decoder also keeps the invariants that `validate` established, so a
//// cell edited by hand cannot make a fact cite nothing, cite more than four
//// records, or link forward. Counters added in a later build read as zero in
//// an older cell.
////
//// ## Flow
////
//// `fact_of_string` → `fact_of_json` → `versioned` → `text_at` / `count_at`
////
//// 1. Each cell has a `*_to_json` and a `*_of_json`, and a `*_to_string` and
////    `*_of_string` around them.
//// 2. `versioned` reads the object and refuses a version this build does not
////    read.
//// 3. The field readers at the bottom (`text_at`, `count_at`, `list_at`) are
////    the only code that looks inside a JSON value.

import core/json.{type JsonValue}
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/insight
import session_view/insight/brief.{type Brief, type Line}
import session_view/insight/drops.{type Drops, Drops}
import session_view/insight/fact.{type Claim, type Fact}
import session_view/insight/progress.{type Progress, type Spend}
import session_view/insight/state.{type Counts, type Standing}

/// The version every cell is written with.
pub const version = 1

/// Why a cell was not read.
pub type Refusal {
  /// The text was not JSON.
  Unreadable

  /// The value was not an object.
  NotAnObject

  /// A field was missing.
  Missing(field: String)

  /// A field had the wrong type or an impossible value.
  Wrong(field: String)

  /// The cell was written by a version this build does not read.
  UnknownVersion(found: Int)

  /// A text in the cell is over its byte limit. The cell is refused whole and
  /// never cut, because a cut fact is a different fact.
  TooLong(field: String)

  /// The text of the cell is over the size its kind may have, so it is not
  /// parsed.
  TooLarge(bytes: Int)
}

/// The kinds of cell, each with a size it may not pass.
pub type Cell {
  FactCell
  ClaimCell
  StateCell
  BriefCell
  SpendCell
}

/// The most bytes a cell of this kind may hold, as written to the store.
///
/// ## Examples
///
/// ```gleam
/// assert codec.cell_limit(codec.FactCell) == 20_480
/// ```
pub fn cell_limit(cell: Cell) -> Int {
  case cell {
    FactCell -> insight.fact_cell_bytes
    ClaimCell -> insight.claim_cell_bytes
    StateCell -> insight.state_cell_bytes
    BriefCell -> insight.brief_cell_bytes
    SpendCell -> insight.spend_cell_bytes
  }
}

/// The text of a cell if it is within its kind's size, and `TooLarge` if not.
/// A writer calls this on what `*_to_string` made and never writes a refusal,
/// and every `*_of_string` calls it before it parses.
///
/// ## Examples
///
/// ```gleam
/// assert codec.sized(codec.SpendCell, "{}") == Ok("{}")
/// ```
pub fn sized(cell: Cell, text: String) -> Result(String, Refusal) {
  let size = insight.bytes(text)

  // A cell over its size is refused with the size it had.
  case size > cell_limit(cell) {
    True -> Error(TooLarge(size))
    False -> Ok(text)
  }
}

/// Parses the text of a cell of this kind, after its size is checked.
fn parse_cell(cell: Cell, text: String) -> Result(JsonValue, Refusal) {
  sized(cell, text) |> result.try(parse)
}

/// A cell ready to write: the key it belongs under and its text, which has been
/// checked. Only `encode_part`, `encode_state`, `encode_brief` and
/// `encode_spend` make one, and each makes it only when the text is within its
/// kind's size and reads back as the value that was encoded, so no caller can
/// write a cell that the reader would refuse.
pub opaque type Encoded {
  Encoded(key: String, text: String)
}

/// The key a cell is stored under.
///
/// ## Examples
///
/// ```gleam
/// // codec.key(an_encoded_fact) == "insight/fact/000007"
/// ```
pub fn key(cell: Encoded) -> String {
  cell.key
}

/// The text of a checked cell.
///
/// ## Examples
///
/// ```gleam
/// // codec.text(an_encoded_spend) starts with `{"v":1`
/// ```
pub fn text(cell: Encoded) -> String {
  cell.text
}

/// The key of the cell of fact `n`: six digits, so keys sort as numbers.
///
/// ## Examples
///
/// ```gleam
/// assert codec.fact_key(7) == "insight/fact/000007"
/// ```
pub fn fact_key(n: Int) -> String {
  "insight/fact/" <> string.pad_start(int.to_string(n), to: 6, with: "0")
}

/// The key of the cell of claim `n`.
///
/// ## Examples
///
/// ```gleam
/// assert codec.claim_key(12) == "insight/claim/000012"
/// ```
pub fn claim_key(n: Int) -> String {
  "insight/claim/" <> string.pad_start(int.to_string(n), to: 6, with: "0")
}

/// What a part adds to the store: the facts and claims whose cells are fit to
/// write, and a count of those refused.
pub type Part {
  Part(
    facts: List(Encoded),
    claims: List(Encoded),
    /// `too_long` counts each fact or claim whose cell would be over its size or
    /// would not read back. Every other counter is zero.
    refused: Drops,
  )
}

/// Encodes a part's facts and claims, each checked on its own. An item whose
/// cell is over its size, or does not read back as the item, is left out and
/// counted in `refused.too_long`, and no other item is affected. The limits of
/// `validate` keep every valid item inside its cell
/// (`insight.fact_cell_bytes`), so this refuses only what no valid item can be.
///
/// ## Examples
///
/// ```gleam
/// assert codec.encode_part([], []) == codec.Part([], [], drops.none)
/// ```
pub fn encode_part(facts: List(Fact), claims: List(Claim)) -> Part {
  let facts =
    list.map(facts, fn(one) {
      sealed(
        fact_key(one.n),
        FactCell,
        fact_to_string(one),
        fact_of_string,
        one,
      )
    })
  let claims =
    list.map(claims, fn(one) {
      sealed(
        claim_key(one.n),
        ClaimCell,
        claim_to_string(one),
        claim_of_string,
        one,
      )
    })

  Part(
    result.values(facts),
    result.values(claims),
    Drops(
      ..drops.none,
      too_long: list.length(list.filter(facts, result.is_error))
        + list.length(list.filter(claims, result.is_error)),
    ),
  )
}

/// The state cell, checked, or why it cannot be written.
///
/// ## Examples
///
/// ```gleam
/// assert result.map(codec.encode_state(progress.start()), codec.key) == Ok("insight/state")
/// ```
pub fn encode_state(one: Progress) -> Result(Encoded, Refusal) {
  sealed(
    "insight/state",
    StateCell,
    progress_to_string(one),
    progress_of_string,
    one,
  )
}

/// The brief cell, checked, or why it cannot be written. A stored brief is
/// never cut to fit: a brief the checks produced is within its cell, and
/// anything else is refused whole.
pub fn encode_brief(one: Brief) -> Result(Encoded, Refusal) {
  sealed("insight/brief", BriefCell, brief_to_string(one), brief_of_string, one)
}

/// The spend cell, checked, or why it cannot be written.
pub fn encode_spend(one: Spend) -> Result(Encoded, Refusal) {
  sealed("insight/spend", SpendCell, spend_to_string(one), spend_of_string, one)
}

/// A cell, if its text is within its kind's size and reads back as `value`.
fn sealed(
  key: String,
  cell: Cell,
  text: String,
  read: fn(String) -> Result(a, Refusal),
  value: a,
) -> Result(Encoded, Refusal) {
  use _ <- result.try(sized(cell, text))
  use back <- result.try(read(text))

  // A cell that reads back as something else is refused as wrong.
  case back == value {
    True -> Ok(Encoded(key, text))
    False -> Error(Wrong(key))
  }
}

/// Whether a list holds more than `bound` items, read without walking all of it.
fn length_over(items: List(a), bound: Int) -> Bool {
  list.drop(items, bound) != []
}

/// A text that must be within `limit` bytes.
pub fn within(
  text: String,
  limit: Int,
  field: String,
) -> Result(String, Refusal) {
  case insight.bytes(text) > limit {
    True -> Error(TooLong(field))
    False -> Ok(text)
  }
}

// ---------------------------------------------------------------------------
// Fact
// ---------------------------------------------------------------------------

/// A fact as JSON.
///
/// ## Examples
///
/// ```gleam
/// // codec.fact_of_json(codec.fact_to_json(one)) == Ok(one)
/// ```
pub fn fact_to_json(one: Fact) -> JsonValue {
  json.Object([
    #("v", json.Int(version)),
    #("n", json.Int(one.n)),
    #("kind", json.String(fact.kind_word(one.kind))),
    #("says", says_to_json(one.says)),
    #("basis", json.String(basis_word(one.basis))),
    #("cites", strings(one.cites)),
    #("quote", json.String(one.quote)),
    #("links", json.Array(list.map(one.links, link_to_json))),
    #("at", json.Int(one.at)),
  ])
}

/// Reads a fact. Total.
///
/// ## Examples
///
/// ```gleam
/// assert codec.fact_of_json(json.Null) == Error(codec.NotAnObject)
/// ```
pub fn fact_of_json(value: JsonValue) -> Result(Fact, Refusal) {
  use fields <- result.try(versioned(value))
  use n <- result.try(count_at(fields, "n"))
  use kind_text <- result.try(text_at(fields, "kind"))
  use kind <- result.try(
    fact.kind_of_word(kind_text) |> result.replace_error(Wrong("kind")),
  )
  use says <- result.try(member(fields, "says") |> result.try(says_of_json))
  use basis_text <- result.try(text_at(fields, "basis"))
  use basis <- result.try(basis_of_word(basis_text))
  use cites <- result.try(strings_at(fields, "cites"))
  use quote <- result.try(
    text_at(fields, "quote")
    |> result.try(within(_, insight.quote_bytes, "quote")),
  )
  use links <- result.try(
    member(fields, "links") |> result.try(links_of_json(_, n)),
  )
  use at <- result.try(time_at(fields, "at"))

  // The invariants validation set are checked again here, so a hand-edited cell cannot break them.
  case n >= 1 && cites != [] && list.length(cites) <= insight.cites_most {
    True -> Ok(fact.Fact(n:, kind:, says:, basis:, cites:, quote:, links:, at:))
    False -> Error(Wrong("n or cites"))
  }
}

/// A fact as the text of its cell.
pub fn fact_to_string(one: Fact) -> String {
  json.to_string(fact_to_json(one))
}

/// Reads a fact from the text of its cell. Total.
///
/// ## Examples
///
/// ```gleam
/// assert codec.fact_of_string("not json") == Error(codec.Unreadable)
/// ```
pub fn fact_of_string(text: String) -> Result(Fact, Refusal) {
  parse_cell(FactCell, text) |> result.try(fact_of_json)
}

/// The words of a fact, or the author of its quote when they were withheld.
fn says_to_json(says: fact.Says) -> JsonValue {
  case says {
    fact.Says(text:, why:) ->
      json.Object([#("text", json.String(text)), #("why", optional_text(why))])
    fact.Withheld(author:) ->
      json.Object([#("withheld", author_to_json(author))])
  }
}

/// Reads a fact's words.
fn says_of_json(value: JsonValue) -> Result(fact.Says, Refusal) {
  case value {
    json.Object(fields) ->
      // A withheld fact has an author and no words. Any other has its words,
      // each read with its byte limit.
      case list.key_find(fields, "withheld") {
        Ok(author) -> author_of_json(author) |> result.map(fact.Withheld)

        Error(Nil) -> {
          use text <- result.try(
            text_at(fields, "text")
            |> result.try(within(_, insight.fact_bytes, "text")),
          )
          use why <- result.try(optional_text_at(fields, "why"))
          use _ <- result.try(within(
            option.unwrap(why, ""),
            insight.fact_bytes,
            "why",
          ))

          Ok(fact.Says(text, why))
        }
      }

    _ -> Error(Wrong("says"))
  }
}

/// An author as JSON.
pub fn author_to_json(author: fact.Author) -> JsonValue {
  case author {
    fact.ByAgent -> json.Object([#("kind", json.String("agent"))])
    fact.BySubagent -> json.Object([#("kind", json.String("subagent"))])
    fact.ByPerson(name:, principal:) ->
      json.Object([
        #("kind", json.String("person")),
        #("name", json.String(name)),
        #("principal", json.String(principal)),
      ])
    fact.ByTool(tool:) ->
      json.Object([#("kind", json.String("tool")), #("tool", json.String(tool))])
    fact.ByAttachment -> json.Object([#("kind", json.String("attachment"))])
    fact.ByOther(words:) ->
      json.Object([
        #("kind", json.String("other")),
        #("words", json.String(words)),
      ])
  }
}

/// The bytes the `author` member of an open entry in a saved copy takes, with
/// its leading comma and its name, which is what `insight.open_author_bytes`
/// limits.
///
/// ## Examples
///
/// ```gleam
/// assert codec.author_member_bytes(fact.ByAgent) == 26
/// ```
pub fn author_member_bytes(author: fact.Author) -> Int {
  insight.bytes(",\"author\":" <> json.to_string(author_to_json(author)))
}

/// An author as a saved copy may record it for an open row: held to
/// `fact.bounded`, and nothing when the member would still be over
/// `insight.open_author_bytes`. It is the one rule for that limit, applied by
/// `copy.shared_author` and again by `assemble` to whatever it is handed.
///
/// ## Examples
///
/// ```gleam
/// assert codec.recordable_author(fact.ByAgent) == Some(fact.ByAgent)
/// ```
pub fn recordable_author(author: fact.Author) -> Option(fact.Author) {
  let held = fact.bounded(author)

  // An author over the limit is not recorded at all, since cutting it further
  // would name somebody else.
  case author_member_bytes(held) <= insight.open_author_bytes {
    True -> Some(held)
    False -> None
  }
}

/// Reads an author.
pub fn author_of_json(value: JsonValue) -> Result(fact.Author, Refusal) {
  // An author is an object with a kind.
  case value {
    json.Object(fields) -> {
      use kind <- result.try(text_at(fields, "kind"))

      // Each kind of author carries its own field, if it has one.
      case kind {
        "agent" -> Ok(fact.ByAgent)
        "subagent" -> Ok(fact.BySubagent)
        "person" -> {
          use name <- result.try(
            text_at(fields, "name")
            |> result.try(within(_, insight.name_bytes, "name")),
          )
          use principal <- result.try(
            text_at(fields, "principal")
            |> result.try(within(_, insight.principal_bytes, "principal")),
          )

          Ok(fact.ByPerson(name, principal))
        }
        "tool" ->
          text_at(fields, "tool")
          |> result.try(within(_, insight.label_bytes, "tool"))
          |> result.map(fact.ByTool)
        "attachment" -> Ok(fact.ByAttachment)
        "other" ->
          text_at(fields, "words")
          |> result.try(within(_, insight.label_bytes, "words"))
          |> result.map(fact.ByOther)
        _ -> Error(Wrong("withheld"))
      }
    }
    _ -> Error(Wrong("withheld"))
  }
}

/// A basis word.
fn basis_word(basis: fact.Basis) -> String {
  case basis {
    fact.FromResult -> "result"
    fact.FromClaim -> "claim"
  }
}

/// The basis a word names.
fn basis_of_word(word: String) -> Result(fact.Basis, Refusal) {
  case word {
    "result" -> Ok(fact.FromResult)
    "claim" -> Ok(fact.FromClaim)
    _ -> Error(Wrong("basis"))
  }
}

/// A link as JSON.
fn link_to_json(link: fact.Link) -> JsonValue {
  json.Object([
    #("rel", json.String(fact.rel_word(link.rel))),
    #("to", json.Int(link.to)),
  ])
}

/// Reads a fact's links. A link must point to an earlier fact.
fn links_of_json(value: JsonValue, n: Int) -> Result(List(fact.Link), Refusal) {
  case value {
    // A fact keeps at most `insight.links_most` links, so more is refused.
    json.Array(items) -> {
      use <- bool.guard(
        length_over(items, insight.links_most),
        Error(Wrong("links")),
      )

      list.try_map(items, fn(item) {
        // A link is an object of a word and a number.
        case item {
          json.Object(fields) -> {
            use word <- result.try(text_at(fields, "rel"))
            use rel <- result.try(
              fact.rel_of_word(word) |> result.replace_error(Wrong("rel")),
            )
            use to <- result.try(count_at(fields, "to"))

            // A link must point to an earlier fact, as validation required.
            case to >= 1 && to < n {
              True -> Ok(fact.Link(rel, to))
              False -> Error(Wrong("links"))
            }
          }
          _ -> Error(Wrong("links"))
        }
      })
    }
    _ -> Error(Wrong("links"))
  }
}

// ---------------------------------------------------------------------------
// Claim
// ---------------------------------------------------------------------------

/// A claim as JSON.
pub fn claim_to_json(one: Claim) -> JsonValue {
  json.Object([
    #("v", json.Int(version)),
    #("n", json.Int(one.n)),
    #("act", json.String(fact.act_word(one.act))),
    #("text", json.String(one.text)),
    #("principal", json.String(one.principal)),
    #("name", json.String(one.name)),
    #("message", json.String(one.message)),
    #("quote", json.String(one.quote)),
    #("accepts", case one.accepts {
      Some(fact.Accepts(entry:, quote:)) ->
        json.Object([
          #("entry", json.String(entry)),
          #("quote", json.String(quote)),
        ])
      None -> json.Null
    }),
    #("at", json.Int(one.at)),
  ])
}

/// Reads a claim. Total.
///
/// ## Examples
///
/// ```gleam
/// assert codec.claim_of_json(json.Int(1)) == Error(codec.NotAnObject)
/// ```
pub fn claim_of_json(value: JsonValue) -> Result(Claim, Refusal) {
  use fields <- result.try(versioned(value))
  use n <- result.try(count_at(fields, "n"))
  use act_text <- result.try(text_at(fields, "act"))
  use act <- result.try(
    fact.act_of_word(act_text) |> result.replace_error(Wrong("act")),
  )
  use text <- result.try(
    text_at(fields, "text")
    |> result.try(within(_, insight.quote_bytes, "text")),
  )
  use principal <- result.try(
    text_at(fields, "principal")
    |> result.try(within(_, insight.principal_bytes, "principal")),
  )
  use name <- result.try(
    text_at(fields, "name") |> result.try(within(_, insight.name_bytes, "name")),
  )
  use message <- result.try(text_at(fields, "message"))
  use quote <- result.try(
    text_at(fields, "quote")
    |> result.try(within(_, insight.quote_bytes, "quote")),
  )
  use accepts <- result.try(accepts_at(fields))
  use at <- result.try(time_at(fields, "at"))

  // A claim's number starts at one.
  case n >= 1 {
    True ->
      Ok(fact.Claim(
        n:,
        act:,
        text:,
        principal:,
        name:,
        message:,
        quote:,
        accepts:,
        at:,
      ))
    False -> Error(Wrong("n"))
  }
}

/// A claim as the text of its cell.
pub fn claim_to_string(one: Claim) -> String {
  json.to_string(claim_to_json(one))
}

/// Reads a claim from the text of its cell. Total.
pub fn claim_of_string(text: String) -> Result(Claim, Refusal) {
  parse_cell(ClaimCell, text) |> result.try(claim_of_json)
}

/// Reads the optional `accepts` object.
fn accepts_at(
  fields: List(#(String, JsonValue)),
) -> Result(Option(fact.Accepts), Refusal) {
  // Accepts is absent or null for a claim that accepted nothing.
  case list.key_find(fields, "accepts") {
    Ok(json.Object(inner)) -> {
      use entry <- result.try(text_at(inner, "entry"))
      use quote <- result.try(
        text_at(inner, "quote")
        |> result.try(within(_, insight.quote_bytes, "accepts")),
      )

      Ok(Some(fact.Accepts(entry, quote)))
    }
    Ok(json.Null) | Error(Nil) -> Ok(None)
    Ok(_) -> Error(Wrong("accepts"))
  }
}

// ---------------------------------------------------------------------------
// Progress and spend
// ---------------------------------------------------------------------------

/// The state cell as JSON.
pub fn progress_to_json(one: Progress) -> JsonValue {
  json.Object([
    #("v", json.Int(version)),
    #("ends", json.Array(list.map(one.ends, end_to_json))),
    #("gaps", json.Array(list.map(one.gaps, gap_to_json))),
    #("unseen", json.Array(list.map(one.unseen, unseen_to_json))),
    #("drops", drops_to_json(one.drops)),
    #("harness", counts_to_json(one.harness)),
    #("briefs", json.Int(one.briefs)),
  ])
}

/// Reads the state cell. Total.
///
/// ## Examples
///
/// ```gleam
/// assert codec.progress_of_json(json.Array([])) == Error(codec.NotAnObject)
/// ```
pub fn progress_of_json(value: JsonValue) -> Result(Progress, Refusal) {
  use fields <- result.try(versioned(value))
  use ends <- result.try(ends_at(fields))
  use gaps <- result.try(list_at(fields, "gaps", gap_of_json))
  use unseen <- result.try(list_at(fields, "unseen", unseen_of_json))
  use counted <- result.try(
    member(fields, "drops") |> result.try(drops_of_json),
  )
  use harness <- result.try(
    member(fields, "harness") |> result.try(counts_of_json),
  )

  use briefs <- result.try(count_at(fields, "briefs"))

  // Ends and gaps share one bound, since a gap also ends its part.
  case list.length(ends) + list.length(gaps) > insight.ends_most {
    True -> Error(Wrong("ends"))
    False ->
      Ok(progress.Progress(
        ends:,
        gaps:,
        unseen:,
        drops: counted,
        harness:,
        briefs:,
      ))
  }
}

/// The state cell as text.
pub fn progress_to_string(one: Progress) -> String {
  json.to_string(progress_to_json(one))
}

/// Reads the state cell from text. Total.
pub fn progress_of_string(text: String) -> Result(Progress, Refusal) {
  parse_cell(StateCell, text) |> result.try(progress_of_json)
}

/// A part's end as JSON.
fn end_to_json(end: progress.End) -> JsonValue {
  json.Object([
    #("seq", json.Int(end.seq)),
    #("through", json.String(end.through)),
    #("at", json.Int(end.at)),
  ])
}

/// Reads the list of part ends. It is bounded, so a hand-edited cell cannot
/// make the reader walk an unbounded list.
fn ends_at(
  fields: List(#(String, JsonValue)),
) -> Result(List(progress.End), Refusal) {
  use ends <- result.try(
    list_at(fields, "ends", fn(item) {
      use inner <- result.try(object(item))
      use seq <- result.try(count_at(inner, "seq"))
      use through <- result.try(text_at(inner, "through"))
      use at <- result.try(time_at(inner, "at"))

      Ok(progress.End(through, seq, at))
    }),
  )

  // A list past the bound is refused, since the writer never makes one.
  case list.drop(ends, insight.ends_most) {
    [] -> Ok(ends)
    _ -> Error(Wrong("ends"))
  }
}

/// A gap as JSON.
fn gap_to_json(gap: progress.Gap) -> JsonValue {
  json.Object([
    #("from", json.Int(gap.from_seq)),
    #("to", json.Int(gap.to_seq)),
    #("through", json.String(gap.through)),
    #("at", json.Int(gap.at)),
    ..gap_reason_members(gap.reason)
  ])
}

/// The member that holds a gap's reason, which a gap with no reason does not
/// have. Cells written before reasons were recorded read back as they were.
///
/// ## Examples
///
/// ```gleam
/// assert codec.gap_reason_members(option.None) == []
/// ```
pub fn gap_reason_members(
  reason: Option(progress.GapReason),
) -> List(#(String, JsonValue)) {
  case reason {
    None -> []
    Some(progress.CutOff) -> [#("reason", json.String("cut_off"))]
    Some(progress.Unreadable) -> [#("reason", json.String("unreadable"))]
  }
}

/// Reads a gap.
fn gap_of_json(value: JsonValue) -> Result(progress.Gap, Refusal) {
  use fields <- result.try(object(value))
  use from <- result.try(count_at(fields, "from"))
  use to <- result.try(count_at(fields, "to"))
  use through <- result.try(text_at(fields, "through"))
  use at <- result.try(time_at(fields, "at"))
  use reason <- result.map(gap_reason_at(fields))

  progress.Gap(from, to, through, at, reason)
}

/// Reads a gap's reason. A missing member is a gap stored before reasons, and
/// a word this build does not know is read as no reason, so a cell written by
/// a newer build still reads and shows the neutral words.
///
/// ## Examples
///
/// ```gleam
/// assert codec.gap_reason_at([]) == Ok(option.None)
/// ```
pub fn gap_reason_at(
  fields: List(#(String, JsonValue)),
) -> Result(Option(progress.GapReason), Refusal) {
  case list.key_find(fields, "reason") {
    Error(Nil) -> Ok(None)
    Ok(json.String("cut_off")) -> Ok(Some(progress.CutOff))
    Ok(json.String("unreadable")) -> Ok(Some(progress.Unreadable))
    Ok(json.String(_)) | Ok(json.Null) -> Ok(None)
    Ok(_) -> Error(Wrong("reason"))
  }
}

/// A not-rechecked entry as JSON.
fn unseen_to_json(one: state.Unseen) -> JsonValue {
  json.Object([#("fact", json.Int(one.fact)), #("since", json.Int(one.since))])
}

/// Reads a not-rechecked entry.
fn unseen_of_json(value: JsonValue) -> Result(state.Unseen, Refusal) {
  use fields <- result.try(object(value))
  use fact <- result.try(count_at(fields, "fact"))
  use since <- result.try(time_at(fields, "since"))

  Ok(state.Unseen(fact, since))
}

/// The harness's counts as JSON.
fn counts_to_json(counts: Counts) -> JsonValue {
  json.Object([
    #("failed", json.Int(counts.failed_responses)),
    #("continues", json.Int(counts.continues_after_failure)),
  ])
}

/// Reads the harness's counts.
fn counts_of_json(value: JsonValue) -> Result(Counts, Refusal) {
  use fields <- result.try(object(value))
  use failed <- result.try(count_at(fields, "failed"))
  use continues <- result.try(count_at(fields, "continues"))

  Ok(state.Counts(failed, continues))
}

/// The drop counters as JSON, one key for each reason.
fn drops_to_json(counted: Drops) -> JsonValue {
  json.Object([
    #("malformed", json.Int(counted.malformed)),
    #("bad_kind", json.Int(counted.bad_kind)),
    #("bad_act", json.Int(counted.bad_act)),
    #("empty_text", json.Int(counted.empty_text)),
    #("too_long", json.Int(counted.too_long)),
    #("no_cite", json.Int(counted.no_cite)),
    #("not_a_person", json.Int(counted.not_a_person)),
    #("quote_short", json.Int(counted.quote_short)),
    #("quote_unmatched", json.Int(counted.quote_unmatched)),
    #("accepts_unmatched", json.Int(counted.accepts_unmatched)),
    #("person_decision", json.Int(counted.person_decision)),
    #("withheld", json.Int(counted.withheld)),
    #("links_dropped", json.Int(counted.links_dropped)),
    #("repaired", json.Int(counted.repaired)),
    #("line_no_cite", json.Int(counted.line_no_cite)),
    #("line_unknown_fact", json.Int(counted.line_unknown_fact)),
    #("line_not_open", json.Int(counted.line_not_open)),
    #("line_too_long", json.Int(counted.line_too_long)),
    #("line_too_many_cites", json.Int(counted.line_too_many_cites)),
    #("line_cut", json.Int(counted.line_cut)),
    #("over_part_cap", json.Int(counted.over_part_cap)),
  ])
}

/// Reads the drop counters. A counter this build knows and the cell lacks is
/// zero, so a cell written before a reason was added still reads.
fn drops_of_json(value: JsonValue) -> Result(Drops, Refusal) {
  use fields <- result.try(object(value))
  use malformed <- result.try(counter_at(fields, "malformed"))
  use bad_kind <- result.try(counter_at(fields, "bad_kind"))
  use bad_act <- result.try(counter_at(fields, "bad_act"))
  use empty_text <- result.try(counter_at(fields, "empty_text"))
  use too_long <- result.try(counter_at(fields, "too_long"))
  use no_cite <- result.try(counter_at(fields, "no_cite"))
  use not_a_person <- result.try(counter_at(fields, "not_a_person"))
  use quote_short <- result.try(counter_at(fields, "quote_short"))
  use quote_unmatched <- result.try(counter_at(fields, "quote_unmatched"))
  use accepts_unmatched <- result.try(counter_at(fields, "accepts_unmatched"))
  use person_decision <- result.try(counter_at(fields, "person_decision"))
  use withheld <- result.try(counter_at(fields, "withheld"))
  use links_dropped <- result.try(counter_at(fields, "links_dropped"))
  use repaired <- result.try(counter_at(fields, "repaired"))
  use line_no_cite <- result.try(counter_at(fields, "line_no_cite"))
  use line_unknown_fact <- result.try(counter_at(fields, "line_unknown_fact"))
  use line_not_open <- result.try(counter_at(fields, "line_not_open"))
  use line_too_long <- result.try(counter_at(fields, "line_too_long"))
  use line_too_many_cites <- result.try(counter_at(
    fields,
    "line_too_many_cites",
  ))
  use line_cut <- result.try(counter_at(fields, "line_cut"))
  use over_part_cap <- result.try(counter_at(fields, "over_part_cap"))

  Ok(Drops(
    malformed:,
    bad_kind:,
    bad_act:,
    empty_text:,
    too_long:,
    no_cite:,
    not_a_person:,
    quote_short:,
    quote_unmatched:,
    accepts_unmatched:,
    person_decision:,
    withheld:,
    links_dropped:,
    repaired:,
    line_no_cite:,
    line_unknown_fact:,
    line_not_open:,
    line_too_long:,
    line_too_many_cites:,
    line_cut:,
    over_part_cap:,
  ))
}

/// A counter that may be absent, which reads as zero.
fn counter_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Int, Refusal) {
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(0)
    Ok(json.Int(n)) if n >= 0 -> Ok(n)
    Ok(_) -> Error(Wrong(key))
  }
}

/// The spend cell as JSON.
pub fn spend_to_json(one: Spend) -> JsonValue {
  json.Object([
    #("v", json.Int(version)),
    #("extract", json.Int(one.extract)),
    #("brief", json.Int(one.brief)),
    #("reserved_extract", json.Int(one.reserved_extract)),
    #("reserved_brief", json.Int(one.reserved_brief)),
  ])
}

/// Reads the spend cell. Total.
///
/// ## Examples
///
/// ```gleam
/// assert codec.spend_of_json(json.Null) == Error(codec.NotAnObject)
/// ```
pub fn spend_of_json(value: JsonValue) -> Result(Spend, Refusal) {
  use fields <- result.try(versioned(value))
  use extract <- result.try(count_at(fields, "extract"))
  use brief <- result.try(count_at(fields, "brief"))
  use reserved_extract <- result.try(count_at(fields, "reserved_extract"))
  use reserved_brief <- result.try(count_at(fields, "reserved_brief"))

  Ok(progress.Spend(extract, brief, reserved_extract, reserved_brief))
}

/// The spend cell as text.
pub fn spend_to_string(one: Spend) -> String {
  json.to_string(spend_to_json(one))
}

/// Reads the spend cell from text. Total.
pub fn spend_of_string(text: String) -> Result(Spend, Refusal) {
  parse_cell(SpendCell, text) |> result.try(spend_of_json)
}

// ---------------------------------------------------------------------------
// Brief
// ---------------------------------------------------------------------------

/// A brief as JSON.
pub fn brief_to_json(one: Brief) -> JsonValue {
  json.Object([
    #("v", json.Int(version)),
    #("at", json.Int(one.at)),
    #("through", json.Int(one.through)),
    #("where", lines_to_json(one.where)),
    #("decisions", lines_to_json(one.decisions)),
    #("results", lines_to_json(one.results)),
    #("open", lines_to_json(one.open)),
    #("changes", lines_to_json(one.changes)),
    #("covers", case one.covers {
      Some(brief.Covers(entry:, seq:, at:)) ->
        json.Object([
          #("entry", json.String(entry)),
          #("seq", json.Int(seq)),
          #("at", json.Int(at)),
        ])
      None -> json.Null
    }),
    #("number", json.Int(one.number)),
    #("model", json.String(one.model)),
    #(
      "since",
      json.Array(
        list.map(one.since, fn(pair) {
          json.Array([json.Int(pair.0), json.Int(pair.1)])
        }),
      ),
    ),
  ])
}

/// Reads a brief. Total.
///
/// ## Examples
///
/// ```gleam
/// assert codec.brief_of_json(json.String("x")) == Error(codec.NotAnObject)
/// ```
pub fn brief_of_json(value: JsonValue) -> Result(Brief, Refusal) {
  use fields <- result.try(versioned(value))
  use at <- result.try(time_at(fields, "at"))
  use through <- result.try(count_at(fields, "through"))
  use where <- result.try(list_at(fields, "where", line_of_json))
  use decisions <- result.try(list_at(fields, "decisions", line_of_json))
  use results <- result.try(list_at(fields, "results", line_of_json))
  use open <- result.try(list_at(fields, "open", line_of_json))
  use changes <- result.try(list_at(fields, "changes", line_of_json))
  use covers <- result.try(covers_at(fields))
  use number <- result.try(count_at(fields, "number"))
  use model <- result.try(text_at(fields, "model"))
  use since <- result.try(list_at(fields, "since", since_pair_of_json))

  let stored =
    brief.Brief(
      at:,
      through:,
      where:,
      decisions:,
      results:,
      open:,
      changes:,
      covers:,
      number:,
      model:,
      since:,
    )

  // A stored brief was stamped: it has a number, a model and a `since` map that
  // names exactly the facts its model lines cite, each from a brief that exists.
  case brief_is_stamped(stored) {
    True -> Ok(stored)
    False -> Error(Wrong("since"))
  }
}

/// Reads one `[fact, brief number]` pair.
fn since_pair_of_json(value: JsonValue) -> Result(#(Int, Int), Refusal) {
  case value {
    json.Array([json.Int(fact), json.Int(first)]) if fact >= 1 && first >= 1 ->
      Ok(#(fact, first))
    _ -> Error(Wrong("since"))
  }
}

/// Whether a decoded brief holds what `brief.stamp` sets: a number of 1 or more,
/// a model of 1 to 128 bytes, and a `since` map of at most 384 pairs, sorted and
/// unique by fact, each value from 1 to the brief's number, whose facts are
/// exactly those that its lines cite.
fn brief_is_stamped(one: Brief) -> Bool {
  let facts = list.map(one.since, fn(pair) { pair.0 })
  let size = bit_array.byte_size(bit_array.from_string(one.model))

  one.number >= 1
  && size >= 1
  && size <= insight.model_bytes_most
  && list.length(one.since) <= insight.since_most
  && facts == list.sort(list.unique(facts), int.compare)
  && list.all(one.since, fn(pair) { pair.1 <= one.number })
  && facts == brief.model_cites(one)
}

/// A brief as the text of its cell.
pub fn brief_to_string(one: Brief) -> String {
  json.to_string(brief_to_json(one))
}

/// Reads a brief from the text of its cell. Total.
pub fn brief_of_string(text: String) -> Result(Brief, Refusal) {
  parse_cell(BriefCell, text) |> result.try(brief_of_json)
}

/// Reads the point a brief covers, which may be null or absent.
fn covers_at(
  fields: List(#(String, JsonValue)),
) -> Result(Option(brief.Covers), Refusal) {
  // A brief written before it was given a point has none.
  case list.key_find(fields, "covers") {
    Ok(json.Object(inner)) -> {
      use entry <- result.try(text_at(inner, "entry"))
      use seq <- result.try(count_at(inner, "seq"))
      use at <- result.try(time_at(inner, "at"))

      Ok(Some(brief.Covers(entry, seq, at)))
    }
    Ok(json.Null) | Error(Nil) -> Ok(None)
    Ok(_) -> Error(Wrong("covers"))
  }
}

/// A list of lines as JSON.
fn lines_to_json(lines: List(Line)) -> JsonValue {
  json.Array(list.map(lines, line_to_json))
}

/// A line as JSON.
fn line_to_json(line: Line) -> JsonValue {
  json.Object([
    #("text", json.String(line.text)),
    #("cites", json.Array(list.map(line.cites, json.Int))),
    #(
      "states",
      json.Array(
        list.map(line.states, fn(one) {
          json.Object([
            #("fact", json.Int(one.0)),
            #("standing", standing_to_json(one.1)),
          ])
        }),
      ),
    ),
  ])
}

/// Reads a line. It must cite at least one fact.
fn line_of_json(value: JsonValue) -> Result(Line, Refusal) {
  use fields <- result.try(object(value))
  use text <- result.try(
    text_at(fields, "text") |> result.try(within(_, insight.line_bytes, "line")),
  )
  use cites <- result.try(list_at(fields, "cites", int_of_json))
  use states <- result.try(list_at(fields, "states", state_of_json))

  // A line cites at least one fact.
  case cites {
    [] -> Error(Wrong("cites"))
    [_, ..] -> Ok(brief.Line(text, cites, states))
  }
}

/// A fact's standing at the time a line was written, as JSON.
fn state_of_json(value: JsonValue) -> Result(#(Int, Standing), Refusal) {
  use fields <- result.try(object(value))
  use n <- result.try(count_at(fields, "fact"))
  use standing <- result.try(
    member(fields, "standing") |> result.try(standing_of_json),
  )

  Ok(#(n, standing))
}

/// A standing as JSON.
fn standing_to_json(standing: Standing) -> JsonValue {
  case standing {
    state.Current -> json.Object([#("k", json.String("current"))])
    state.Closed(rel:, by:) -> closing("closed", rel, by)
    state.ClaimedClosed(rel:, by:) -> closing("claimed", rel, by)
    state.Reopened(rel:, by:, corrected_by:) ->
      json.Object([
        #("k", json.String("reopened")),
        #("rel", json.String(fact.rel_word(rel))),
        #("by", json.Int(by)),
        #("corrected_by", json.Int(corrected_by)),
      ])
  }
}

/// A closing standing as JSON.
fn closing(kind: String, rel: fact.Rel, by: Int) -> JsonValue {
  json.Object([
    #("k", json.String(kind)),
    #("rel", json.String(fact.rel_word(rel))),
    #("by", json.Int(by)),
  ])
}

/// Reads a standing.
fn standing_of_json(value: JsonValue) -> Result(Standing, Refusal) {
  use fields <- result.try(object(value))
  use kind <- result.try(text_at(fields, "k"))

  // A standing is current, closed, or claimed closed.
  case kind {
    "current" -> Ok(state.Current)
    "closed" ->
      closing_of(fields) |> result.map(fn(c) { state.Closed(c.0, c.1) })
    "claimed" ->
      closing_of(fields) |> result.map(fn(c) { state.ClaimedClosed(c.0, c.1) })
    "reopened" -> {
      use settled <- result.try(closing_of(fields))
      use corrected_by <- result.try(count_at(fields, "corrected_by"))

      Ok(state.Reopened(settled.0, settled.1, corrected_by))
    }
    _ -> Error(Wrong("standing"))
  }
}

/// Reads the link word and the closing fact of a standing.
fn closing_of(
  fields: List(#(String, JsonValue)),
) -> Result(#(fact.Rel, Int), Refusal) {
  use word <- result.try(text_at(fields, "rel"))
  use rel <- result.try(
    fact.rel_of_word(word) |> result.replace_error(Wrong("rel")),
  )
  use by <- result.try(count_at(fields, "by"))

  Ok(#(rel, by))
}

// ---------------------------------------------------------------------------
// Field readers
// ---------------------------------------------------------------------------

/// Parses a cell's text.
pub fn parse(text: String) -> Result(JsonValue, Refusal) {
  json.parse(text) |> result.replace_error(Unreadable)
}

/// The fields of an object.
pub fn object(value: JsonValue) -> Result(List(#(String, JsonValue)), Refusal) {
  case value {
    json.Object(fields) -> Ok(fields)
    _ -> Error(NotAnObject)
  }
}

/// The fields of an object whose version this build reads.
pub fn versioned(
  value: JsonValue,
) -> Result(List(#(String, JsonValue)), Refusal) {
  use fields <- result.try(object(value))
  use found <- result.try(count_at(fields, "v"))

  // Only the version this build writes is read.
  case found == version {
    True -> Ok(fields)
    False -> Error(UnknownVersion(found))
  }
}

/// A member that must be present.
pub fn member(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(JsonValue, Refusal) {
  list.key_find(fields, key) |> result.replace_error(Missing(key))
}

/// A string member.
pub fn text_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, Refusal) {
  use found <- result.try(member(fields, key))

  // A member that is not a string is the wrong type, not a missing one.
  case found {
    json.String(text) -> Ok(text)
    _ -> Error(Wrong(key))
  }
}

/// A non-negative integer member.
pub fn count_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Int, Refusal) {
  use found <- result.try(member(fields, key))

  // A count is a whole number that is not negative.
  case found {
    json.Int(n) if n >= 0 -> Ok(n)
    _ -> Error(Wrong(key))
  }
}

/// A time in Unix milliseconds. It may be negative, as a stored record's time
/// can be, so that what `*_to_json` writes is always what `*_of_json` reads.
pub fn time_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Int, Refusal) {
  use found <- result.try(member(fields, key))

  // Any whole number is a time, including a negative one.
  case found {
    json.Int(n) -> Ok(n)
    _ -> Error(Wrong(key))
  }
}

/// A list of strings.
fn strings_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(List(String), Refusal) {
  list_at(fields, key, fn(item) {
    case item {
      json.String(text) -> Ok(text)
      _ -> Error(Wrong(key))
    }
  })
}

/// A list member read item by item.
pub fn list_at(
  fields: List(#(String, JsonValue)),
  key: String,
  read: fn(JsonValue) -> Result(a, Refusal),
) -> Result(List(a), Refusal) {
  use found <- result.try(member(fields, key))

  // A member that is not a list is the wrong type.
  case found {
    json.Array(items) -> list.try_map(items, read)
    _ -> Error(Wrong(key))
  }
}

/// A non-negative integer.
pub fn int_of_json(value: JsonValue) -> Result(Int, Refusal) {
  case value {
    json.Int(n) if n >= 0 -> Ok(n)
    _ -> Error(Wrong("number"))
  }
}

/// A string member that may be null.
pub fn optional_text_at(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(String), Refusal) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Ok(Some(text))
    Ok(json.Null) | Error(Nil) -> Ok(None)
    Ok(_) -> Error(Wrong(key))
  }
}

/// A list of strings as JSON.
fn strings(items: List(String)) -> JsonValue {
  json.Array(list.map(items, json.String))
}

/// An optional string as JSON.
pub fn optional_text(text: Option(String)) -> JsonValue {
  case text {
    Some(value) -> json.String(value)
    None -> json.Null
  }
}
