//// Session insights: the pure code that turns one strand's records into facts
//// a person can catch up on (`docs/design-notes/session-insights.md`).
////
//// A person who returns to a session wants its decisions, results and open
//// problems without rereading it. A model can write those, but a model's
//// words are not evidence. The pipeline here treats everything a model says
//// as a claim that code checks against the records, and it never edits what
//// it has stored. This module holds the limits all the submodules share. The
//// work is split by what each step may trust.
////
//// ## Pipeline
////
//// `record` → `sent` → `render` → `prompt` → `answer` → `validate` → `state`
//// → `brief` → `codec`
////
//// 1. `record` is the input: one strand's lineage, oldest first, with the
////    author of each message taken from the stored `Origin` and never from
////    its text.
//// 2. `sent` reduces a message to the part a person sent. `render` and the
////    claim quote check both call it, so they cannot disagree.
//// 3. `render` masks (`mask`), clips, marks repeated paragraphs and cuts the
////    lineage into parts, each with request-local short ids.
//// 4. `prompt` builds the request text for one part, or for the brief.
//// 5. `answer` decodes what a model returned, totally. These types never reach
////    storage.
//// 6. `validate` turns an extract answer into stored `fact` and `claim`
////    values and counts everything it dropped, by reason.
//// 7. `state` works out which facts are current from their links, on the
////    current lineage only, and counts the harness's failed responses.
//// 8. `brief` checks the lines of a model's brief. The cards build a row for
////    every open blocker or caveat no line cites, so none is hidden.
//// 9. `codec` is the total, versioned JSON form of every stored cell.
////
//// ## What stays out
////
//// Nothing here reads a clock, a store or a socket, and nothing starts a model
//// request. The module is portable (lint R6): no `@external`, no processes.
//// Every string in a fact, a claim or a brief is session text or model text,
//// and a host draws it as a text node.

import gleam/bit_array
import gleam/list
import gleam/string

/// The characters at which a part closes at the next person's message.
pub const part_soft_chars = 6000

/// The most characters a part holds before it closes.
pub const part_hard_chars = 13_000

/// How many open blockers and caveats an extraction request shows the model.
pub const shown_open = 60

/// How many other current facts an extraction request shows after those.
pub const shown_other = 15

/// The most characters in a fact's `text` and in its `why`.
pub const fact_chars = 320

/// The most characters in a claim's `text`.
pub const claim_chars = 160

/// The most characters in a quote.
pub const quote_chars = 160

/// The fewest characters a fact's quote may have, after whitespace is
/// normalized. A shorter quote matches too many records to prove anything.
pub const quote_least_chars = 8

/// The most records a fact cites.
pub const cites_most = 4

/// The fewest characters of a paragraph that the repeated-text rule marks.
pub const repeat_least_chars = 40

/// The most characters in one line of a brief that a check accepts. The model
/// is told 280. The check allows a margin so a slightly long line is not lost.
pub const line_chars = 400

/// The most facts one brief line cites.
pub const line_cites_most = 12

/// The fewest lines a brief may have, for a short session.
pub const brief_lines_least = 14

/// The most lines a brief may have, for a long session.
pub const brief_lines_most = 32

/// The most lines in "Where it stands".
pub const where_lines_most = 3

/// The most bytes in a fact's `text` and in its `why`. The character limit
/// counts graphemes, which do not bound bytes, so this is four bytes for each
/// of `fact_chars` characters and is checked as well.
pub const fact_bytes = 1280

/// The most bytes in a quote, and in a claim's text and `accepts` quote.
pub const quote_bytes = 640

/// The most bytes in one line of a brief.
pub const line_bytes = 1600

/// The most bytes in the principal id of a person a cell names. A principal id
/// longer than this is not known to the daemon (`record.known`), so no cell
/// holds one.
pub const principal_bytes = 128

/// The most bytes in the name drawn for a person: 40 characters of 4 bytes.
pub const name_bytes = 160

/// The most bytes in the name of a tool or in the words of another author that
/// a withheld fact stores.
pub const label_bytes = 128

/// The most bytes the `,"author":...` member of an open entry in a saved copy
/// may take once written (protocol-change/135, the addendum of 2026-12-03). An
/// author over it is not recorded, and the reader says "Another source". With
/// 1,000 open rows that each hold a member of this size, the largest view that
/// `insight_open_author_test` builds is under the view limit: brief lines
/// written as long as the brief cell allows, claim entry ids of 64 bytes and
/// row texts of 1,600 plain bytes. That is not a proof over every input. A
/// person the catalogue accepts, with a principal id of ASCII identifier
/// bytes, needs at most 500 bytes, and a tool or other author at most 805.
pub const open_author_bytes = 850

/// The most links one fact stores. A fact can link only to a fact its request
/// showed, which is at most 75, and the same link twice says nothing more.
pub const links_most = 12

/// The most bytes a stored `insight/fact/<n>` cell may hold. Its text and `why`
/// (1,280 bytes each) and its quote (640) escape to at most six times their
/// bytes, 19,200 in all; four entry ids, twelve links and the fixed fields
/// are under 1,100 more (`insight_cells_test` encodes the worst case and
/// measures it).
pub const fact_cell_bytes = 20_480

/// The most bytes a stored `insight/claim/<n>` cell may hold. Its three texts
/// (640 bytes each), principal (128), name (160) and two entry ids escape to at
/// most six times their bytes, and the fixed fields add under 300
/// (`insight_cells_test` measures the worst case).
pub const claim_cell_bytes = 14_336

/// The most bytes a stored `insight/state` cell may hold. Its worst case is
/// 256 ends and gaps, 1,000 facts not rechecked and the counters, under
/// 80,000 (`insight_cells_test` measures it).
pub const state_cell_bytes = 131_072

/// The most bytes a stored `insight/brief` cell may hold. The worst case is 32
/// lines, each of at most 400 characters and 1,600 bytes. A line may hold no
/// control character that JSON writes as six bytes, and the bytes JSON writes
/// as two are a quote, a backslash and the controls `\b`, `\f`, `\n`, `\r` and
/// `\t`. A carriage return and a line feed are one grapheme, so the longest a
/// line is written is 399 such pairs and one quote with marks up to 1,600
/// bytes: 2,399 bytes (`insight_cells_test` proves that nothing is longer).
/// With twelve cites and their standings that is 3,548 bytes a line (113,536
/// for 32), 384 `since` pairs of 13 bytes (4,992) and 1,030 for the rest, which
/// holds a model name of 128 bytes that escape to 768: the worst brief is
/// 119,558 bytes (`insight_cells_test` encodes it and measures it). The cell is 122,880 (120 KiB), which holds it and leaves under 10,000
/// bytes of room, so no brief a check produced is ever refused or cut.
pub const brief_cell_bytes = 122_880

/// The most bytes a stored `insight/spend` cell may hold.
pub const spend_cell_bytes = 1024

/// The size of a text in UTF-8 bytes.
///
/// ## Examples
///
/// ```gleam
/// assert insight.bytes("é") == 2
/// ```
pub fn bytes(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

/// Whether a text holds a control character that JSON writes as six bytes
/// (`\u001b`). The five that have a short escape (tab, line feed, form feed,
/// carriage return and backspace) and every other character cost at most two
/// bytes more than their own. A control of the first kind only lengthens what
/// is stored, so a brief line that holds one is refused, which keeps the worst
/// case of the brief cell at twice its text rather than six times.
///
/// ## Examples
///
/// ```gleam
/// assert insight.long_escapes("a\u{1b}b")
/// ```
///
/// ```gleam
/// assert !insight.long_escapes("a\tb \"quoted\"")
/// ```
pub fn long_escapes(text: String) -> Bool {
  text
  |> string.to_utf_codepoints
  |> list.any(fn(point) {
    let code = string.utf_codepoint_to_int(point)

    // Backspace, tab, line feed, form feed and carriage return have short escapes.
    let short = list.contains([0x08, 0x09, 0x0A, 0x0C, 0x0D], code)

    code < 0x20 && !short
  })
}

/// The tokens a session may spend on extraction before the owner adds more.
pub const extract_budget_tokens = 450_000

/// The tokens a session may spend on briefs before the owner adds more.
pub const brief_budget_tokens = 150_000

/// The most part ends and gaps a session stores together. A request spends at least about 3,500
/// tokens of instructions, so the 450,000-token extraction budget allows about
/// 130 requests. 256 leaves room for the budget to be raised several times. At
/// this limit extraction stops and says so, and an end is never dropped.
pub const ends_most = 256

/// The most facts one part may add. An answer with more is cut here, because
/// a target whose output is not capped is bounded only by the model.
pub const part_facts_most = 60

/// The most claims one part may add.
pub const part_claims_most = 30

/// The most facts a session keeps, including those off the lineage.
pub const facts_most = 1000

/// The most claims a session keeps, including those off the lineage.
pub const claims_most = 400

/// The bytes a request adds to its prompt for the framing of its messages, in
/// the reservation made before it is sent.
pub const framing_bytes = 1024

/// The most bytes a request's prompt may have in a reservation. Prompts are
/// built from bounded parts and are far smaller, and the bound keeps the sum
/// meaningful.
pub const prompt_bytes_most = 16_777_216

/// The output cap an extraction request sends where the provider enforces one.
pub const extract_output_cap = 8192

/// The output cap a brief request sends where the provider enforces one. It is
/// larger than a brief needs because a summarize model may reason before it
/// answers even with thinking off, and the reasoning counts against the cap:
/// two briefs of a 1,032-record session each spent all of a 4,096 cap on
/// reasoning and were cut off with no answer (protocol-change/135, addendum of
/// 2026-12-18).
pub const brief_output_cap = 16_384

/// The most tokens a limit may hold, however many grants the owner adds.
pub const limit_ceiling = 20_000_000

/// The most bytes in the name of the model that wrote a brief.
pub const model_bytes_most = 128

/// The most `since` pairs a brief stores: 12 facts a line cites, and 32 lines.
pub const since_most = 384
