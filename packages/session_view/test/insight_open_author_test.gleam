//// The author of an open problem in a saved copy (protocol-change/135, the
//// addendum of 2026-12-03).
////
//// Four things are held here. `copy.shared_author` records an author only
//// when every cited record has the same one, and never credits a person with
//// words that only came attached to their message. A person this daemon does
//// not hold is not named. The copy's `author` member is optional, is damage
//// when it is wrong, and is bounded by `insight.open_author_bytes`. And a copy
//// written by `read.view_of` and read by `read.input_of` gives the cards, with
//// their authors, that `assemble` gives from the original values.

import core/json
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import insight_reply_support as replies
import insight_support as base
import qcheck
import session_view/insight
import session_view/insight/answer
import session_view/insight/assemble.{type Stored}
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/codec.{TooLong, Wrong}
import session_view/insight/copy
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/read
import session_view/insight/record
import session_view/insight/render
import session_view/insight/reply
import session_view/insight/spend
import session_view/insight/state

const seed = 20_261_203

/// The quote that the records of these tests may hold.
const quote = "the deploy is not safe"

// ---------------------------------------------------------------------------
// The shared author
// ---------------------------------------------------------------------------

/// A rendered record with a label, its rendered text and the part its author
/// wrote.
fn rendered(
  label: render.Label,
  text: String,
  claimable: String,
) -> render.Rendered {
  render.Rendered("r1", "e1", 1, 1000, label, text, claimable, None)
}

/// A record whose author wrote the quote.
fn wrote(label: render.Label) -> render.Rendered {
  rendered(label, quote, quote)
}

/// A cited record that does not hold the quote.
fn silent(label: render.Label) -> render.Rendered {
  rendered(label, "something else", "something else")
}

fn alex() -> render.Label {
  render.Person("Alex", "p1")
}

fn bash() -> render.Label {
  render.ToolResult("bash", record.Succeeded)
}

pub fn records_of_one_author_share_it_test() {
  assert copy.shared_author([wrote(alex()), silent(alex())], quote)
    == Some(fact.ByPerson("Alex", "p1"))
  assert copy.shared_author([wrote(render.Agent)], quote) == Some(fact.ByAgent)
  assert copy.shared_author([wrote(bash()), silent(bash())], quote)
    == Some(fact.ByTool("bash"))

  // A report and saved notes are both a sub-agent's words.
  assert copy.shared_author(
      [wrote(render.SubagentReport), silent(render.AgentNotes)],
      quote,
    )
    == Some(fact.BySubagent)
  assert copy.shared_author([wrote(render.Harness)], quote)
    == Some(fact.ByOther("HARNESS wrote"))
}

pub fn records_of_two_authors_share_none_test() {
  assert copy.shared_author([wrote(alex()), silent(render.Agent)], quote)
    == None
  assert copy.shared_author(
      [wrote(alex()), wrote(render.Person("Bo", "p2"))],
      quote,
    )
    == None

  // One principal drawn under two names is not one author.
  assert copy.shared_author(
      [wrote(alex()), silent(render.Person("Alexandra", "p1"))],
      quote,
    )
    == None
}

// A person's message whose own words do not hold the quote carried it as
// attached material, which is not the person's.
pub fn a_quote_found_only_in_attached_material_is_the_attachments_test() {
  let attached = rendered(alex(), "see below\n" <> quote, "see below")

  assert copy.shared_author([attached], quote) == Some(fact.ByAttachment)

  // The person's other record does not make the attachment theirs.
  assert copy.shared_author([attached, silent(alex())], quote) == None
  assert copy.shared_author([attached, wrote(alex())], quote) == None

  // Attached text in a record that is not a person's is that record's.
  assert copy.shared_author([rendered(bash(), quote, "")], quote)
    == Some(fact.ByTool("bash"))
}

pub fn nobody_is_credited_with_words_no_record_holds_test() {
  assert copy.shared_author([silent(alex())], quote) == None
  assert copy.shared_author([], quote) == None
}

// Two long names would both be cut to the same words, so they are compared
// before the cut. One long name alone is recorded as what is left of it.
pub fn authors_are_compared_before_they_are_cut_test() {
  let long = string.repeat("n", insight.name_bytes + 1)
  let one = render.Person(long, "p1")
  let two = render.Person(long, "p2")

  assert copy.shared_author([wrote(one), wrote(two)], quote) == None
  assert copy.shared_author([wrote(one)], quote)
    == Some(fact.ByOther("A person wrote"))
}

/// A name and a principal, within their own limits, whose author member is
/// exactly `insight.open_author_bytes`: the fixed bytes are 52, and the two
/// texts are written as 660 and 138.
fn at_the_limit() -> #(String, String) {
  let control = "\u{1}"
  let name = string.repeat(control, 100) <> string.repeat("a", 60)
  let principal = string.repeat(control, 2) <> string.repeat("p", 126)

  #(name, principal)
}

pub fn the_author_member_is_bounded_at_exactly_the_limit_test() {
  let #(name, principal) = at_the_limit()
  let exact = fact.ByPerson(name, principal)

  // A quote is written as two bytes, so one in place of a letter is one over.
  let over = fact.ByPerson(string.drop_end(name, 1) <> "\"", principal)

  assert codec.author_member_bytes(exact) == insight.open_author_bytes
  assert codec.author_member_bytes(over) == insight.open_author_bytes + 1
  assert fact.bounded(over) == over

  assert copy.shared_author([wrote(render.Person(name, principal))], quote)
    == Some(exact)
  assert copy.shared_author(
      [wrote(render.Person(string.drop_end(name, 1) <> "\"", principal))],
      quote,
    )
    == None
}

pub fn the_member_sizes_the_limit_is_chosen_against_test() {
  let escaped = string.repeat("\u{1}", insight.label_bytes)
  let catalogue =
    fact.ByPerson(
      string.repeat("\"", insight.name_bytes),
      string.repeat("p", insight.principal_bytes),
    )

  assert codec.author_member_bytes(fact.ByAgent) == 26
  assert codec.author_member_bytes(catalogue) == 500
  assert codec.author_member_bytes(fact.ByTool(escaped)) == 803
  assert codec.author_member_bytes(fact.ByOther(escaped)) == 805
}

// ---------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------

/// The entry id of the record at `seq`.
fn entry(seq: Int) -> String {
  "e" <> int.to_string(seq)
}

/// A fact that cites the record at sequence `n`.
fn open_fact(n: Int, kind: fact.Kind, says: fact.Says) -> fact.Fact {
  fact.Fact(..base.stored(n, kind, fact.FromClaim, [entry(n)], []), says:)
}

/// A session of these facts and authors. This daemon holds `p1`.
fn stored(facts: List(fact.Fact), authors: Dict(Int, fact.Author)) -> Stored {
  let records = base.upto(40)

  assemble.Stored(
    None,
    facts,
    [],
    [],
    [],
    state.Counts(0, 0),
    set.from_list(list.map(records, entry)),
    list.map(records, fn(i) { assemble.Stamp(entry(i), i, 1000 + i) }),
    record.known(set.from_list(["p1"])),
    authors,
  )
}

fn words() -> fact.Says {
  fact.Says("Not safe yet.", None)
}

/// The copy of a session as it would be stored and read back.
fn round_tripped(one: Stored) -> copy.View {
  let assert Ok(view) = read.view_of(one) as "the session projects"
  let assert Ok(text) = copy.encode_view(view) as "the view encodes"
  let assert Ok(back) = copy.decode_view(text) as "the view decodes"

  back
}

/// The `by` of every card of an input, in drawing order.
fn bys(got: input.Input) -> List(Option(reply.By)) {
  card.build(got, replies.reader(), mark.NoMark).cards
  |> list.map(reply.by_of(_, replies.reader()))
}

/// The authors of the rows that `assemble` builds.
fn row_authors(one: Stored) -> List(Option(fact.Author)) {
  let assert Ok(got) = assemble.assemble(one) as "the session assembles"

  list.map(got.rows, fn(row) { row.author })
}

pub fn a_row_names_its_author_and_a_row_without_one_does_not_test() {
  let one =
    stored(
      [open_fact(1, fact.Caveat, words()), open_fact(2, fact.Blocker, words())],
      dict.from_list([#(1, fact.ByPerson("Alex", "p1"))]),
    )

  assert row_authors(one) == [Some(fact.ByPerson("Alex", "p1")), None]
  assert list.map(round_tripped(one).open, fn(row) { row.author })
    == [Some(fact.ByPerson("Alex", "p1")), None]
}

pub fn a_person_this_daemon_does_not_hold_is_not_named_test() {
  let one =
    stored(
      [open_fact(1, fact.Caveat, words())],
      dict.from_list([#(1, fact.ByPerson("Zed", "p9"))]),
    )
  let unnamed = fact.ByOther(fact.unknown_sender_words)

  assert row_authors(one) == [Some(unnamed)]

  // Neither the name nor the principal id reaches the copy.
  let text = json.to_string(copy.view_to_json(round_tripped(one)))

  assert !string.contains(text, "Zed")
  assert !string.contains(text, "p9")
}

// A writer that fills the table without `copy.shared_author` can hand over an
// author no copy may hold. That row loses its author, and the copy is still
// written with every other one.
pub fn an_over_long_entry_costs_only_its_own_row_the_author_test() {
  let long_member =
    fact.ByPerson(string.repeat("\u{1}", insight.name_bytes), "p1")
  let long_name =
    fact.ByPerson(string.repeat("n", insight.name_bytes + 1), "p1")

  assert codec.author_member_bytes(long_member) > insight.open_author_bytes

  let one =
    stored(
      [
        open_fact(1, fact.Caveat, words()),
        open_fact(2, fact.Caveat, words()),
        open_fact(3, fact.Caveat, words()),
      ],
      dict.from_list([#(1, long_member), #(2, long_name), #(3, fact.ByAgent)]),
    )

  // A name over its own limit is cut to what `fact.bounded` leaves of it.
  let held = [None, Some(fact.ByOther("A person wrote")), Some(fact.ByAgent)]

  assert row_authors(one) == held
  assert list.map(round_tripped(one).open, fn(row) { row.author }) == held
}

// The whole path of one author: from the rendered record a fact cites, through
// the table, the row and the copy, to the card that is read back.
pub fn a_derived_author_reaches_the_card_read_from_a_copy_test() {
  let assert Some(author) =
    copy.shared_author([wrote(render.Person("Alex", "p1"))], quote)
    as "the one record has one author"
  let one =
    stored([open_fact(1, fact.Caveat, words())], dict.from_list([#(1, author)]))
  let assert Ok(got) = read.input_of(round_tripped(one)) as "the copy reads"

  assert row_authors(one) == [Some(author)]
  assert by_of_fact(got, 1)
    == Some(reply.By(
      reply.FromOther,
      reply.PersonRole,
      Some("p1"),
      Some("Alex"),
      card.Distinct,
    ))
}

// A withheld row names its author in its words, and an entry for it in the
// authors table is not read.
pub fn a_withheld_row_has_one_place_for_its_author_test() {
  let held = fact.Withheld(fact.ByPerson("Alex", "p1"))
  let one =
    stored(
      [open_fact(1, fact.Caveat, held)],
      dict.from_list([#(1, fact.ByAgent)]),
    )
  let view = round_tripped(one)

  assert row_authors(one) == [None]
  assert list.map(view.open, fn(row) { #(row.says, row.author) })
    == [#(held, None)]
  assert !string.contains(json.to_string(copy.view_to_json(view)), "\"author\"")
}

/// The `by` of the card of fact `n`.
fn by_of_fact(got: input.Input, n: Int) -> Option(reply.By) {
  let assert Ok(one) =
    card.build(got, replies.reader(), mark.NoMark).cards
    |> list.find(fn(c) { card.ref(c) == card.FactRef(n) })
    as "the fact has a card"

  reply.by_of(one, replies.reader())
}

pub fn an_open_card_is_by_its_author_test() {
  let one =
    stored(
      [open_fact(1, fact.Caveat, words()), open_fact(2, fact.Blocker, words())],
      dict.from_list([#(1, fact.ByPerson("Alex", "p1"))]),
    )
  let assert Ok(got) = read.input_of(round_tripped(one)) as "the copy reads"

  assert by_of_fact(got, 1)
    == Some(reply.By(
      reply.FromOther,
      reply.PersonRole,
      Some("p1"),
      Some("Alex"),
      card.Distinct,
    ))
  assert by_of_fact(got, 2) == None
}

pub fn an_attachments_open_card_names_nobody_test() {
  let one =
    stored(
      [open_fact(1, fact.Caveat, words())],
      dict.from_list([#(1, fact.ByAttachment)]),
    )
  let assert Ok(got) = read.input_of(round_tripped(one)) as "the copy reads"

  assert bys(got)
    == [
      Some(reply.By(
        reply.FromOther,
        reply.AttachmentRole,
        None,
        None,
        card.Distinct,
      )),
    ]
}

// ---------------------------------------------------------------------------
// The member
// ---------------------------------------------------------------------------

/// The text of a view with one open row that has this author.
fn text_with(author: Option(fact.Author)) -> String {
  let view =
    copy.View(..copy.empty_view(), open: [
      row_with(fact.Says("t", None), author),
    ])
  let assert Ok(text) = copy.encode_view(view) as "the view encodes"

  text
}

fn row_with(says: fact.Says, author: Option(fact.Author)) -> copy.Open {
  copy.Open(
    n: 1,
    problem: input.OpenCaveat,
    pos: 5,
    at: 6,
    says:,
    quote: "q",
    settlement: input.Unsettled,
    unseen_since: None,
    author:,
  )
}

/// The authors read from a text, or why it was refused.
fn authors_of(
  text: String,
) -> Result(List(Option(fact.Author)), codec.Refusal) {
  case copy.decode_view(text) {
    Ok(view) -> Ok(list.map(view.open, fn(row) { row.author }))
    Error(refusal) -> Error(refusal)
  }
}

/// The text with its author member replaced by `member`.
fn with_member(member: String) -> String {
  let text = text_with(Some(fact.ByAgent))
  let written = ",\"author\":{\"kind\":\"agent\"}"

  assert string.contains(text, written)

  string.replace(text, written, member)
}

pub fn the_member_is_left_out_when_there_is_no_author_test() {
  let text = text_with(None)

  assert !string.contains(text, "\"author\"")
  assert authors_of(text) == Ok([None])
  assert authors_of(with_member("")) == Ok([None])
  assert authors_of(with_member(",\"author\":null")) == Ok([None])
  assert authors_of(text_with(Some(fact.ByTool("bash"))))
    == Ok([Some(fact.ByTool("bash"))])
}

pub fn a_member_that_is_not_an_author_is_damage_test() {
  let long = string.repeat("n", insight.name_bytes + 1)
  let members = [
    ",\"author\":\"agent\"",
    ",\"author\":{}",
    ",\"author\":{\"kind\":\"robot\"}",
    ",\"author\":{\"kind\":\"tool\"}",
    ",\"author\":{\"kind\":\"person\",\"name\":\""
      <> long
      <> "\",\"principal\":\"p1\"}",
  ]

  list.each(members, fn(member) {
    assert authors_of(with_member(member)) == Error(Wrong("author")) as member
  })
}

pub fn the_decoder_refuses_a_member_over_the_limit_test() {
  let #(name, principal) = at_the_limit()
  let exact = fact.ByPerson(name, principal)
  let over = fact.ByPerson(string.drop_end(name, 1) <> "\"", principal)
  let member = fn(author) {
    ",\"author\":" <> json.to_string(codec.author_to_json(author))
  }

  assert authors_of(with_member(member(exact))) == Ok([Some(exact)])
  assert authors_of(with_member(member(over))) == Error(TooLong("author"))

  // A writer is refused too, so a view never holds one.
  let view =
    copy.View(..copy.empty_view(), open: [
      row_with(fact.Says("t", None), Some(over)),
    ])

  assert copy.encode_view(view) == Error(TooLong("author"))
}

pub fn a_withheld_row_with_a_second_author_is_damage_test() {
  let view =
    copy.View(..copy.empty_view(), open: [
      row_with(fact.Withheld(fact.ByAgent), Some(fact.ByAgent)),
    ])

  assert copy.encode_view(view) == Error(Wrong("author"))
}

// ---------------------------------------------------------------------------
// The round trip
// ---------------------------------------------------------------------------

/// One generated open fact: its kind, how its words are held and its author.
type Drawn {
  Drawn(kind: Int, held: Int, author: Int, cited: Int)
}

fn drawn() -> qcheck.Generator(Drawn) {
  qcheck.map(
    qcheck.tuple4(
      qcheck.bounded_int(0, 1),
      qcheck.bounded_int(0, 2),
      qcheck.bounded_int(0, 5),
      qcheck.bounded_int(0, 1),
    ),
    fn(four) { Drawn(four.0, four.1, four.2, four.3) },
  )
}

/// The author a number names, or none.
fn author_numbered(n: Int) -> Result(fact.Author, Nil) {
  case n {
    0 -> Ok(fact.ByPerson("Alex", "p1"))
    1 -> Ok(fact.ByPerson("Zed", "p9"))
    2 -> Ok(fact.ByAgent)
    3 -> Ok(fact.ByAttachment)
    4 -> Ok(fact.ByTool("bash"))
    _ -> Error(Nil)
  }
}

/// A session of the drawn facts, with a brief whose line under "Open or
/// untested" cites the facts drawn as cited.
fn session(facts: List(Drawn)) -> Stored {
  let numbered = list.index_map(facts, fn(one, i) { #(i + 1, one) })
  let made =
    list.map(numbered, fn(pair) {
      let #(n, one) = pair
      let kind = case one.kind {
        0 -> fact.Blocker
        _ -> fact.Caveat
      }
      let says = case one.held {
        0 -> fact.Withheld(fact.ByPerson("Zed", "p9"))
        _ -> words()
      }

      open_fact(n, kind, says)
    })
  let authors =
    list.filter_map(numbered, fn(pair) {
      author_numbered({ pair.1 }.author)
      |> result.map(fn(author) { #(pair.0, author) })
    })
    |> dict.from_list
  let cited =
    list.filter_map(numbered, fn(pair) {
      case { pair.1 }.cited {
        0 -> Error(Nil)
        _ -> Ok("f" <> int.to_string(pair.0))
      }
    })
  let one = stored(made, authors)

  // A brief needs a line, and a line needs a fact to cite.
  case list.take(cited, insight.line_cites_most) {
    [] -> one
    some -> {
      let given =
        answer.Brief([], [], [], [answer.LineItem("Open work.", some)], [], 0)
      let derived = state.work_out(made, one.lineage)
      let raw = brief.check(given, derived, [], 777, 100).brief
      let assert Ok(done) = brief.stamp(raw, None, 1, "m") as "it stamps"

      assemble.Stored(..one, brief: Some(done))
    }
  }
}

/// The cases of the round-trip property.
const cases = 200

/// The generator of the facts of one case.
fn sessions() -> qcheck.Generator(List(Drawn)) {
  qcheck.generic_list(drawn(), qcheck.bounded_int(0, 8))
}

/// Whether some row of the case has an author.
fn has_an_author(facts: List(Drawn)) -> Bool {
  let assert Ok(got) = assemble.assemble(session(facts))
    as "the session assembles"

  list.any(got.rows, fn(row) { row.author != None })
}

/// Whether the case's brief covers some open fact, so that the copy holds more
/// open entries than the cards have rows.
fn has_a_covered_fact(facts: List(Drawn)) -> Bool {
  let view = round_tripped(session(facts))
  let assert Ok(got) = read.input_of(view) as "the copy reads"

  list.length(view.open) > list.length(got.rows)
}

// The property below is over these same cases, since `qcheck.run` and
// `qcheck.generate` draw the same values from one seed. Many of them must hold
// what the property is about.
pub fn the_generated_sessions_hold_authors_and_covered_facts_test() {
  let #(drawn_cases, _) = qcheck.generate(sessions(), cases, qcheck.seed(seed))

  assert list.count(drawn_cases, has_an_author) > cases / 4
  assert list.count(drawn_cases, has_a_covered_fact) > cases / 4
}

pub fn a_stored_copy_keeps_every_cards_author_test() {
  qcheck.run(
    qcheck.default_config()
      |> qcheck.with_test_count(cases)
      |> qcheck.with_seed(qcheck.seed(seed)),
    sessions(),
    fn(facts) {
      let one = session(facts)
      let assert Ok(want) = assemble.assemble(one) as "the session assembles"
      let assert Ok(got) = read.input_of(round_tripped(one)) as "the copy reads"

      assert got == input.Input(..want, newer: [])
      assert bys(got) == bys(want)

      // A row with words carries the drawn author, as this daemon may name it.
      list.each(got.rows, fn(row) {
        let assert Ok(spec) = list.drop(facts, row.fact - 1) |> list.first
          as "the row is one of the facts"
        let expected = case spec.held, spec.author {
          0, _ -> None
          _, 1 -> Some(fact.ByOther(fact.unknown_sender_words))
          _, n -> option.from_result(author_numbered(n))
        }

        assert row.author == expected
      })
    },
  )
}

// ---------------------------------------------------------------------------
// The sizes
// ---------------------------------------------------------------------------

// A time with the most digits.
const at = 1_796_049_600_000

// A sequence of ten digits.
const far = 9_999_999_999

/// What differs between the two views the size tests build.
type Shape {
  Shape(
    /// The text of every brief line.
    line: String,
    /// The brief's model name.
    model: String,
    /// The bytes of the two entry ids of every claim.
    claim_id_bytes: Int,
  )
}

/// A view with every list at its bound, each row, claim, answer and cited text
/// 1,600 bytes of plain letters, the names and principals of claims and answers
/// at their limits and written as six bytes a byte, and every open row with an
/// author at the member limit. The shape gives the brief lines, the model name
/// and the length of the claims' entry ids.
fn view_at_the_bounds(shape: Shape) -> copy.View {
  let text = string.repeat("a", copy.string_bytes)
  let name = string.repeat("\u{1}", insight.name_bytes)
  let principal = string.repeat("\u{1}", insight.principal_bytes)
  let id = string.repeat("e", 36)
  let claimed = string.repeat("e", shape.claim_id_bytes)
  let #(author_name, author_principal) = at_the_limit()
  let line =
    copy.LineRow(
      "b1796049600000.o32",
      brief.Open,
      shape.line,
      copy.Milestone,
      far,
      far,
      at,
      list.repeat(1000, insight.line_cites_most),
      input.ChangedSince,
    )
  let open =
    copy.Open(
      n: 1000,
      problem: input.OpenBlocker,
      pos: far,
      at:,
      says: fact.Says(text, Some(text)),
      quote: text,
      settlement: input.SettlementCorrected(1000, 1000),
      unseen_since: Some(at),
      author: Some(fact.ByPerson(author_name, author_principal)),
    )
  let claim =
    fact.Claim(
      400,
      fact.RuledOut,
      text,
      principal,
      name,
      claimed,
      text,
      Some(fact.Accepts(claimed, text)),
      at,
    )
  let answered =
    input.Answer(
      "ask-0123456789",
      principal,
      name,
      text,
      text,
      input.Position(far, at),
    )

  copy.View(
    brief: Some(copy.BriefView(
      far,
      at,
      Some(brief.Covers(id, far, at)),
      shape.model,
      list.repeat(line, copy.lines_most),
      list.repeat(#(1000, 99_999), insight.since_most),
    )),
    cited: list.repeat(copy.Cited(1000, fact.Milestone, text), copy.cited_most),
    open: list.repeat(open, copy.open_most),
    claims: list.repeat(copy.ClaimRow(claim, far), insight.claims_most),
    answers: list.repeat(answered, copy.answers_most),
    gaps: list.repeat(
      input.Gap(far, far, input.Position(far, at), None),
      insight.ends_most,
    ),
    harness: state.Counts(far, far),
    budget: copy.Budget(far, far, far, far, spend.Estimate),
  )
}

/// A brief line of 400 characters and 1,600 bytes that is written in 2,399, the
/// longest the brief cell may store (`insight_cells_test` proves it): 399 CR LF
/// pairs and one quote with its marks.
fn longest_line() -> String {
  string.repeat("\r\n", 399)
  <> "\""
  <> "\u{20D0}"
  <> string.repeat("\u{301}", 399)
}

/// The size of the view of a shape, which the writer must accept.
fn written_size(shape: Shape) -> Int {
  let assert Ok(text) = copy.encode_view(view_at_the_bounds(shape))
    as "the view is written"

  insight.bytes(text)
}

// Every text written in 1,600 bytes, and entry ids of a UUID's 36.
pub fn a_thousand_largest_authors_fit_the_view_limit_test() {
  let size =
    written_size(Shape(
      string.repeat("a", copy.string_bytes),
      string.repeat("a", insight.model_bytes_most),
      36,
    ))

  assert size <= copy.view_limit

  // The figure that the addendum states.
  assert size == 10_422_995
}

// The largest view these tests construct: brief lines written in 2,399 bytes, a
// model name written in six bytes a byte, and claim entry ids of 64 bytes.
pub fn long_brief_lines_and_ids_still_fit_the_view_limit_test() {
  let line = longest_line()

  assert string.length(line) == insight.line_chars
  assert insight.bytes(line) == insight.line_bytes
  assert insight.bytes(json.to_string(json.String(line))) == 2401

  let size =
    written_size(Shape(
      line,
      string.repeat("\u{1}", insight.model_bytes_most),
      64,
    ))

  assert size <= copy.view_limit

  // The figure that the addendum states, which leaves 14,157 bytes.
  assert size == 10_471_603
}

// The largest open card there can be with a recorded author: three texts of
// 1,600 bytes, a settlement sentence, four references and a person whose member
// is exactly the limit, which is more than a catalogue person's. The row holds
// it, so naming the author drops no open problem for its own size.
pub fn the_largest_named_open_card_fits_a_row_test() {
  let #(name, principal) = at_the_limit()
  let author = fact.ByPerson(name, principal)

  assert codec.recordable_author(author) == Some(author)

  let one =
    replies.dated(
      400,
      card.New,
      card.OpenCard(
        900_000,
        input.OpenCaveat,
        replies.long(1600),
        Some(replies.long(1600)),
        replies.long(1600),
        input.SettlementCorrected(900_001, 900_002),
        Some(author),
      ),
    )
  let refs = list.map([1, 2, 3, 4], fn(n) { card.FactRef(900_000 + n) })
  let extras = fn(c) {
    reply.Extras(reply.by_of(c, replies.reader()), refs, None)
  }
  let widest = reply.Mark(far, 99_999, at)
  let given =
    reply.Given(
      ..replies.given([one], mark.NoMark),
      session: string.repeat("s", 64),
      status: reply.TooLarge,
      view: string.repeat("1", 74),
      mark: Some(widest),
      extras:,
    )
  let row = reply.build_row(given)
  let card_bytes =
    string.byte_size(
      json.to_string(reply.shown_json(reply.Shown(one, extras(one)))),
    )

  assert list.length(row.cards) == 1
  assert row.left == []
  assert card_bytes < 6000
  assert reply.row_size(row) <= reply.row_bytes
}
