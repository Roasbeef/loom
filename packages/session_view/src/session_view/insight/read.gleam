//// Reading a stored copy back into the cards' input, and the writer's side of
//// the same projection.
////
//// A session's saved copy holds the projection of protocol-change/135, section
//// 6 (`copy.View`). The daemon does not store cards, because a card's age
//// depends on the reader's mark, so it builds them at read time. `input_of`
//// turns a copy into the `input.Input` that `card.build` reads, and
//// `view_of` is the projection the other way, from the values `assemble` reads.
//// Both live here so that one module says what the copy holds and what is made
//// of it, and so that a test can run a session through both and compare it
//// with `assemble` (`insight_read_test`).
////
//// The module is pure, holds no `@external` and no `gleam_erlang` or
//// `gleam_otp`, and its suites run on both targets.
////
//// ## What a read decides
////
//// - **Open rows.** A row is built from each `open` entry that no stored line
////   under "Open or untested" cites, sorted by number. The rule is
////   `brief.covered`, the function that `assemble` applies, so the writer and
////   the reader cannot disagree about which open facts a line stands in for.
//// - **Cites.** A line cites fact numbers. A number in `open` is an open
////   blocker or caveat, one in `cited` is a fact that is not open, and a number
////   in neither list or in both is damage. The stored line kind is not used:
////   `card.build` works the kind of a line out from its cites, so a blocker that
////   has since closed makes its line settled.
//// - **Line indexes.** A line's index is read from its id, `b<at>.<letter><n>`,
////   and the id must equal `card.ref_key` of the line it names. Indexes are
////   never renumbered by position, because a rewind leaves gaps.
//// - **Authors.** An open row keeps the author the copy records for its quote,
////   and a waiting row the author in its words, so `reply.by_of` names both. A
////   row with no recorded author is drawn as "Another source".
//// - **Newer and references.** `Input.newer` is empty and a card has no
////   references: a reply does not send either from a copy.
//// - **Damage.** Any damage fails the whole read, as `assemble` fails a whole
////   view, and each `Damage` names the line id or the fact number at fault.
////
//// ## Flow
////
//// `input_of` → `written_of` → `line_of` → `index_of` / `cite_of`, then
//// `rows_of` and `said_of`.
////
//// `view_of` → `brief_view` → `line_row`, then `cited_of`.
////
//// 1. `input_of` indexes the open and cited lists by fact number once.
//// 2. Each stored line is read on its own, and every damage is collected.
//// 3. Rows, claims, answers and gaps are read from their lists, in order.
//// 4. `view_of` first builds the cards' input and every open row with the
////    assembly module, then writes the projection from what it built and from
////    the stored facts.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import session_view/insight/assemble.{type Failure, type Stored}
import session_view/insight/brief.{type Brief, type Section}
import session_view/insight/card
import session_view/insight/copy.{type LineRow, type View}
import session_view/insight/fact
import session_view/insight/input.{type Input}
import session_view/insight/spend
import session_view/insight/state

/// What is wrong with a stored copy. The read fails whole, and each damage
/// names the thing at fault.
pub type Damage {
  /// A line cites a fact that is in neither the open list nor the cited list.
  UnknownCite(line: String, n: Int)

  /// A line cites a fact that is in both lists.
  BothLists(line: String, n: Int)

  /// A line's id is not the id of the line it describes: it is not
  /// `b<brief at>.<section letter><index>`, or its index is below 1.
  BadLineId(line: String)

  /// Two open entries have one fact number.
  RepeatedOpen(n: Int)
}

/// The open and cited entries of a copy, by fact number.
type Facts {
  Facts(open: Dict(Int, copy.Open), cited: Dict(Int, copy.Cited))
}

// ---------------------------------------------------------------------------
// Reading a copy
// ---------------------------------------------------------------------------

/// The cards' input from a stored copy, or every damage found in it.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(got) = read.input_of(copy.empty_view())
/// assert got.rows == []
/// ```
pub fn input_of(view: View) -> Result(Input, List(Damage)) {
  let facts =
    Facts(
      open: by_number(view.open, fn(one) { one.n }),
      cited: by_number(view.cited, fn(one) { one.n }),
    )
  let #(written, line_damage) = written_of(view, facts)
  let damage = list.append(line_damage, repeated_open(view.open))

  // Any damage fails the whole read.
  case damage {
    [] ->
      Ok(
        input.Input(
          brief: written,
          rows: rows_of(view),
          claims: list.map(view.claims, said_of),
          answers: view.answers,
          gaps: view.gaps,
          harness: view.harness,
          newer: [],
        ),
      )
    [_, ..] -> Error(damage)
  }
}

/// The items of a list by their fact number. The last of a repeated number
/// stands, and `repeated_open` reports the repeat.
fn by_number(items: List(a), number: fn(a) -> Int) -> Dict(Int, a) {
  list.fold(items, dict.new(), fn(table, one) {
    dict.insert(table, number(one), one)
  })
}

/// The open numbers that occur more than once, each once, in order.
fn repeated_open(open: List(copy.Open)) -> List(Damage) {
  let #(_, found) =
    list.fold(open, #(set.new(), []), fn(state, one) {
      let #(seen, twice) = state

      // A number seen before is a repeat, and is reported once.
      case set.contains(seen, one.n), list.contains(twice, one.n) {
        True, False -> #(seen, [one.n, ..twice])
        True, True | False, _ -> #(set.insert(seen, one.n), twice)
      }
    })

  list.reverse(found) |> list.map(RepeatedOpen)
}

/// The brief of the cards, with the damage of each of its lines.
fn written_of(
  view: View,
  facts: Facts,
) -> #(option.Option(input.Written), List(Damage)) {
  // With no brief there are no lines.
  case view.brief {
    None -> #(None, [])
    Some(one) -> {
      let #(lines, damage) =
        one.lines
        |> list.map(line_of(_, one.at, facts))
        |> split

      #(
        Some(input.Written(one.at, one.number, one.covers, lines)),
        list.flatten(damage),
      )
    }
  }
}

/// The values and the errors of a list of results, each in order.
/// `result.partition` gives them in reverse.
fn split(results: List(Result(a, e))) -> #(List(a), List(e)) {
  let #(oks, errors) = result.partition(results)

  #(list.reverse(oks), list.reverse(errors))
}

/// One line of the cards from one stored line, or every damage in it.
fn line_of(
  row: LineRow,
  brief_at: Int,
  facts: Facts,
) -> Result(input.Line, List(Damage)) {
  let #(cites, cite_damage) =
    row.cites
    |> list.map(cite_of(row.id, _, facts))
    |> split
  let index = index_of(row, brief_at)

  // A line is whole only when its id and every one of its cites are.
  case index, cite_damage {
    Ok(found), [] ->
      Ok(input.Line(
        row.section,
        found,
        row.text,
        cites,
        input.Position(row.pos, row.at),
        row.changed,
        row.since,
      ))
    Ok(_), [_, ..] -> Error(cite_damage)
    Error(bad), _ -> Error([bad, ..cite_damage])
  }
}

/// A line's index: the digits after the section letter of its id. The id must
/// be what `card.ref_key` writes for that line, so the grammar of an id has one
/// definition and a wrong letter, a wrong brief or a malformed number is damage.
fn index_of(row: LineRow, brief_at: Int) -> Result(Int, Damage) {
  let bad = BadLineId(row.id)

  use #(_, tail) <- result.try(
    string.split_once(row.id, ".") |> result.replace_error(bad),
  )
  use index <- result.try(
    int.parse(string.drop_start(tail, 1)) |> result.replace_error(bad),
  )
  let named = card.ref_key(card.LineRef(brief_at, row.section, index))

  // The index starts at 1, and the id must be the one the line would be given.
  case index >= 1 && row.id == named {
    True -> Ok(index)
    False -> Error(bad)
  }
}

/// What a line needs of one fact it cites, from whichever list holds the fact.
fn cite_of(line: String, n: Int, facts: Facts) -> Result(input.Cite, Damage) {
  case dict.get(facts.open, n), dict.get(facts.cited, n) {
    Ok(one), Error(Nil) ->
      Ok(input.Cite(kind_of_problem(one.problem), input.StillOpen))
    Error(Nil), Ok(one) -> Ok(input.Cite(one.kind, input.NotOpen))
    Ok(_), Ok(_) -> Error(BothLists(line, n))
    Error(Nil), Error(Nil) -> Error(UnknownCite(line, n))
  }
}

/// The fact kind of an open problem.
fn kind_of_problem(problem: input.Problem) -> fact.Kind {
  case problem {
    input.OpenBlocker -> fact.Blocker
    input.OpenCaveat -> fact.Caveat
  }
}

/// The rows of the open entries that no line under "Open or untested" cites, in
/// the order of their numbers.
fn rows_of(view: View) -> List(input.Row) {
  // With no brief nothing is covered.
  let covered = case view.brief {
    Some(one) ->
      brief.covered(list.map(one.lines, fn(row) { #(row.section, row.cites) }))
    None -> set.new()
  }

  view.open
  |> list.filter(fn(one) { !set.contains(covered, one.n) })
  |> list.sort(fn(a, b) { int.compare(a.n, b.n) })
  |> list.map(fn(one) {
    input.Row(
      one.n,
      one.problem,
      one.says,
      one.quote,
      one.settlement,
      input.Position(one.pos, one.at),
      one.author,
    )
  })
}

/// A claim of the cards: its message's position is the stored sequence and the
/// message's time, which the claim carries.
fn said_of(row: copy.ClaimRow) -> input.Said {
  input.Said(row.claim, input.Position(row.pos, row.claim.at))
}

// ---------------------------------------------------------------------------
// Writing a copy
// ---------------------------------------------------------------------------

/// The projection of what `assemble` reads into a stored copy, or the failures
/// `assemble` gives. The budget and the unseen times are not derived from these
/// values and are left empty, so the copy reads back as the same cards.
///
/// A brief line stores the facts it cites that are on the lineage, in the
/// brief's order. A fact that a line cites and that is open is in `open`, and
/// every other fact a line cites is in `cited`. Every open fact is in `open`,
/// whether a line cites it or not, so the reader can tell which ones a line
/// covers.
///
/// A claim's time is the time it carries, which is the time of its message.
///
/// ## Examples
///
/// ```gleam
/// let stored =
///   assemble.Stored(None, [], [], [], [], state.Counts(0, 0), set.new(), [], record.no_one(), dict.new())
/// assert read.view_of(stored) |> result.map(fn(view) { view.open }) == Ok([])
/// ```
pub fn view_of(stored: Stored) -> Result(View, List(Failure)) {
  use built <- result.try(assemble.assemble(stored))
  use open <- result.try(assemble.open_rows(stored))

  let on_lineage =
    state.work_out(stored.facts, stored.lineage)
    |> list.map(fn(one) { one.fact.n })
    |> set.from_list

  // A brief is stored when one was written and it was built.
  let brief_view = case stored.brief, built.brief {
    Some(one), Some(written) -> Some(brief_view(one, written, on_lineage))
    None, _ | _, None -> None
  }

  // The facts the lines cite are the ones `cited` must hold or `open` covers.
  let cites = case brief_view {
    Some(one) -> list.flat_map(one.lines, fn(row) { row.cites })
    None -> []
  }

  Ok(copy.View(
    brief: brief_view,
    cited: cited_of(stored.facts, cites, open),
    open: list.map(open, open_of),
    claims: list.map(built.claims, fn(said) {
      copy.ClaimRow(said.claim, said.place.seq)
    }),
    answers: built.answers,
    gaps: built.gaps,
    harness: built.harness,
    budget: copy.Budget(0, 0, 0, 0, spend.Estimate),
  ))
}

/// The stored brief: the checked lines that are on the lineage, each with the
/// facts it cites that are on it.
fn brief_view(
  one: Brief,
  written: input.Written,
  on_lineage: Set(Int),
) -> copy.BriefView {
  copy.BriefView(
    number: written.number,
    at: written.at,
    covers: written.covers,
    model: one.model,
    lines: list.map(written.lines, line_row(one, written.at, _, on_lineage)),
    since: one.since,
  )
}

/// The stored line of a line of the cards. Its cites are the facts of the
/// model's line, at the line's place in its section, that are on the lineage.
fn line_row(
  one: Brief,
  brief_at: Int,
  line: input.Line,
  on_lineage: Set(Int),
) -> LineRow {
  let model =
    brief.lines(one, line.section)
    |> list.drop(line.index - 1)
    |> list.first

  // A line that is not found cites nothing, which no built line does.
  let cites = case model {
    Ok(found) -> list.filter(found.cites, set.contains(on_lineage, _))
    Error(Nil) -> []
  }

  copy.LineRow(
    id: card.ref_key(card.LineRef(brief_at, line.section, line.index)),
    section: line.section,
    text: line.text,
    kind: stored_kind(line.section, list.map(line.cites, fn(c) { c.kind })),
    pos: line.place.seq,
    since: line.since,
    at: line.place.at,
    cites:,
    changed: line.currency,
  )
}

/// The kind a stored line carries: the kind its cited facts share, or the name
/// of its section when they differ. The reader does not use it.
fn stored_kind(section: Section, kinds: List(fact.Kind)) -> copy.LineKind {
  // The kinds are shared when there is one and every other is the same.
  let shared = case kinds {
    [first, ..rest] ->
      case list.all(rest, fn(kind) { kind == first }) {
        True -> Ok(first)
        False -> Error(Nil)
      }
    [] -> Error(Nil)
  }

  // Facts of one kind name the line, and mixed kinds name the section.
  case shared {
    Ok(fact.Decision) -> copy.Decision
    Ok(fact.Milestone) -> copy.Milestone
    Ok(fact.Event) -> copy.Event
    Ok(fact.Progress) -> copy.Progress
    Ok(fact.Blocker) -> copy.Blocker
    Ok(fact.Caveat) -> copy.Caveat
    Error(Nil) -> section_kind(section, kinds)
  }
}

/// The kind that names a section, and for the open section the blocker when a
/// cited fact is one.
fn section_kind(section: Section, kinds: List(fact.Kind)) -> copy.LineKind {
  case section {
    brief.Where -> copy.Status
    brief.Decisions -> copy.Decision
    brief.Results -> copy.Outcome
    brief.Changes -> copy.Change
    brief.Open ->
      case list.contains(kinds, fact.Blocker) {
        True -> copy.Blocker
        False -> copy.Caveat
      }
  }
}

/// The cited facts that are not open, once each, by number, with their kind and
/// quote.
fn cited_of(
  facts: List(fact.Fact),
  cites: List(Int),
  open: List(input.Row),
) -> List(copy.Cited) {
  let opened = set.from_list(list.map(open, fn(row) { row.fact }))
  let wanted = set.from_list(cites)

  facts
  |> list.filter(fn(one) {
    set.contains(wanted, one.n) && !set.contains(opened, one.n)
  })
  |> list.sort(fn(a, b) { int.compare(a.n, b.n) })
  |> list.unique
  |> list.map(fn(one) { copy.Cited(one.n, one.kind, one.quote) })
}

/// The stored open entry of a row.
fn open_of(row: input.Row) -> copy.Open {
  copy.Open(
    n: row.fact,
    problem: row.problem,
    pos: row.place.seq,
    at: row.place.at,
    says: row.says,
    quote: row.quote,
    settlement: row.settlement,
    unseen_since: None,
    author: row.author,
  )
}
