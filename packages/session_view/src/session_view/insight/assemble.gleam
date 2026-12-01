//// Building the cards' input from slice 1's own values, in one place.
////
//// The daemon hands this module what slice 1 stores and derives: the stored
//// brief with the rows that code added to it, the derived facts with their
//// states, the claims, the gaps, the harness's counts, the lineage's records
//// and the ask answers it chose. Everything the cards need beyond that is
//// worked out here, so that a wrong choice cannot be made elsewhere:
////
//// - Only lines the model wrote become `Line`s. The rows that `brief.check`
////   added to the stored brief (`brief.Code`) are dropped, and a `Row` is
////   rebuilt from the current state for every open blocker or caveat that no
////   model line under "Open or untested" cites. A frozen row can never say
////   "found settled" about a fact that was reopened since.
//// - A fact's position is the newest record its whole story reaches: its own
////   cites and the cites of every fact on the lineage that links to it, and of
////   every fact that links to those. That covers the fact that settled it, the
////   fact that corrected the settler, and any later link that arrives. Facts
////   and links only accumulate while the lineage grows, so a fact's position
////   can only stay or rise, and a card that reads something new is new. A line
////   takes the newest position among the facts it cites by the same rule.
//// - A line none of whose facts is on the lineage goes with them after a
////   rewind (note 4.7). A claim, an answer or a gap whose record is off the
////   lineage goes too.
//// - A record on the lineage with no stamp, or a fact that the state names but
////   that is not given, fails the whole view with a typed `Failure` for each
////   such card. A card is never left out for want of a stamp.
//// - `newer` is the facts newer than the brief that no card shows.
////
//// ## What the caller must give
////
//// - `facts` is `state.work_out`'s result, so each fact is on the lineage.
//// - `stamps` holds a stamp for every record on the lineage that a card can
////   cite, and `lineage` holds the entry ids of the whole lineage.
//// - `answers` holds one chosen answer for each ask: the newest matching
////   message of the list the claims come from. This module never chooses
////   between two messages.
////
//// ## Flow
////
//// `assemble` → `written_of` / `rows_of` / `claims_of` / `answers_of` /
//// `gaps_of` → `story_place`
////
//// 1. `assemble` indexes the facts, their links and the stamps once.
//// 2. Each kind of card is built from its own stored item, and every failure
////    is collected.
//// 3. `story_place` is the one position rule that lines and rows share.
//// 4. `newer_of` lists the facts no card shows.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import session_view/insight/brief.{type Brief, type Section}
import session_view/insight/fact
import session_view/insight/input.{type Input, type Position}
import session_view/insight/progress
import session_view/insight/state.{type Derived}

/// A record on the lineage, as the store holds it.
pub type Stamp {
  Stamp(entry: String, seq: Int, at: Int)
}

/// An ask's answer that the daemon chose, built by code from the stored ask
/// record, with the entry id of the message that answered it.
pub type Chosen {
  Chosen(
    ask: String,
    principal: String,
    name: String,
    question: String,
    answer: String,
    message: String,
  )
}

/// Slice 1's values and the lineage.
pub type Stored {
  Stored(
    /// As stored, with the rows that code added to it.
    brief: Option(Brief),
    /// `state.work_out`'s result.
    facts: List(Derived),
    claims: List(fact.Claim),
    answers: List(Chosen),
    gaps: List(progress.Gap),
    harness: state.Counts,
    /// The entry ids of the whole current lineage.
    lineage: Set(String),
    stamps: List(Stamp),
  )
}

/// What a failure is about.
pub type Subject {
  ForLine(section: Section, index: Int)
  ForRow(fact: Int)
  ForClaim(n: Int)
  ForAnswer(ask: String)
  ForGap(to_seq: Int)
  ForFact(n: Int)
}

/// Why the view cannot be built. It names what is wrong, and the whole view
/// fails so that no card is left out.
pub type Failure {
  /// Records that a card cites are on the lineage and have no stamp. The list
  /// is empty when the card cites nothing at all.
  NoStamp(subject: Subject, entries: List(String))

  /// The state names a fact that was not given.
  NoSuchFact(subject: Subject, n: Int)

  /// A principal is empty.
  EmptyPrincipal(subject: Subject)

  /// Two items would have one reference.
  Duplicate(subject: Subject)
}

/// What the story of a fact is read from.
type Story {
  Story(
    facts: Dict(Int, Derived),
    /// For each fact, the numbers of the facts that link to it.
    linked_by: Dict(Int, List(Int)),
    table: Dict(String, Stamp),
  )
}

/// Builds the input of the cards, or says everything that is wrong.
///
/// ## Examples
///
/// ```gleam
/// let stored = assemble.Stored(None, [], [], [], [], state.Counts(0, 0), set.new(), [])
/// assert assemble.assemble(stored) == Ok(input.Input(None, [], [], [], [], state.Counts(0, 0), []))
/// ```
pub fn assemble(stored: Stored) -> Result(Input, List(Failure)) {
  let story = index(stored)
  let #(written, line_failures) = written_of(stored, story)
  let #(rows, row_failures) = rows_of(stored, story)
  let #(claims, claim_failures) = claims_of(stored, story)
  let #(answers, answer_failures) = answers_of(stored, story)
  let #(gaps, gap_failures) = gaps_of(stored, story)

  let failures =
    list.flatten([
      line_failures,
      row_failures,
      claim_failures,
      answer_failures,
      gap_failures,
      repeated_facts(stored.facts),
    ])

  // Any failure fails the whole view.
  case failures {
    [] ->
      Ok(input.Input(
        written,
        rows,
        claims,
        answers,
        gaps,
        stored.harness,
        newer_of(stored, rows),
      ))
    [_, ..] -> Error(failures)
  }
}

/// Indexes the facts, the links between them and the stamps, once.
fn index(stored: Stored) -> Story {
  let by_n =
    list.fold(stored.facts, dict.new(), fn(table, one) {
      dict.insert(table, one.fact.n, one)
    })

  // A link counts only when it points to an earlier fact that is on the
  // lineage, as `state.work_out` reads it.
  let linked =
    list.fold(stored.facts, dict.new(), fn(table, later) {
      list.fold(later.fact.links, table, fn(table, link) {
        case link.to < later.fact.n && dict.has_key(by_n, link.to) {
          True ->
            dict.upsert(table, link.to, fn(found) {
              case found {
                Some(known) -> [later.fact.n, ..known]
                None -> [later.fact.n]
              }
            })
          False -> table
        }
      })
    })
  let stamps =
    list.fold(stored.stamps, dict.new(), fn(table, one) {
      dict.insert(table, one.entry, one)
    })

  Story(by_n, linked, stamps)
}

/// The position of the newest of these records, or the entries that have no
/// stamp. A card that cites nothing has no position either.
fn place_of(
  subject: Subject,
  cites: List(String),
  story: Story,
) -> Result(Position, Failure) {
  let looked =
    list.map(cites, fn(entry) { #(entry, dict.get(story.table, entry)) })
  let missing =
    list.filter_map(looked, fn(one) {
      case one.1 {
        Error(Nil) -> Ok(one.0)
        Ok(_) -> Error(Nil)
      }
    })
    |> list.unique
  let stamped = list.filter_map(looked, fn(one) { one.1 })

  // Nothing cited, or something missing, gives no position.
  case missing, stamped {
    [], [first, ..rest] ->
      Ok(
        list.fold(rest, input.Position(first.seq, first.at), fn(newest, one) {
          newer(newest, input.Position(one.seq, one.at))
        }),
      )
    _, _ -> Error(NoStamp(subject, missing))
  }
}

/// The later of two positions, by sequence. On a tie the first stands.
fn newer(a: Position, b: Position) -> Position {
  case int.compare(a.seq, b.seq) {
    order.Lt -> b
    order.Eq | order.Gt -> a
  }
}

/// The position of a fact's whole story: the newest record cited by the fact,
/// by every fact that links to it, and by every fact that links to those.
fn story_place(
  subject: Subject,
  n: Int,
  story: Story,
) -> Result(Position, Failure) {
  // A fact that was not given has no story.
  case dict.has_key(story.facts, n) {
    False -> Error(NoSuchFact(subject, n))
    True -> place_of(subject, story_cites(story, [n], set.new(), []), story)
  }
}

/// The cites of every fact reached from `pending` by following links backwards.
/// A fact is read once, so a link cycle cannot loop.
fn story_cites(
  story: Story,
  pending: List(Int),
  seen: Set(Int),
  cites: List(String),
) -> List(String) {
  // A fact already read adds nothing, and one that is new adds its cites and
  // the facts that link to it.
  case pending {
    [] -> cites
    [n, ..rest] ->
      case set.contains(seen, n), dict.get(story.facts, n) {
        False, Ok(one) ->
          story_cites(
            story,
            list.append(linkers(story, n), rest),
            set.insert(seen, n),
            list.append(one.fact.cites, cites),
          )
        _, _ -> story_cites(story, rest, seen, cites)
      }
  }
}

/// The numbers of the facts that link to fact `n`.
fn linkers(story: Story, n: Int) -> List(Int) {
  case dict.get(story.linked_by, n) {
    Ok(found) -> found
    Error(Nil) -> []
  }
}

/// What a line needs of a derived fact it cites.
fn cite(derived: Derived) -> input.Cite {
  // A fact is open when it is a live blocker or caveat.
  let openness = case state.is_open(derived) {
    True -> input.StillOpen
    False -> input.NotOpen
  }

  input.Cite(derived.fact.kind, openness)
}

/// The model's lines of a stored brief, as lines of the cards.
fn written_of(
  stored: Stored,
  story: Story,
) -> #(Option(input.Written), List(Failure)) {
  // With no brief there are no lines.
  case stored.brief {
    None -> #(None, [])
    Some(one) -> {
      let #(lines, failures) =
        brief_sections(one)
        |> list.map(fn(entry) { line_of(entry, stored, story) })
        |> split
      let covered = brief.covers_to(one, stored.lineage)
      let doubled =
        brief_sections(one)
        |> list.map(fn(entry) { #(entry.0, entry.1) })
        |> repeated
        |> list.map(fn(key) { Duplicate(ForLine(key.0, key.1)) })

      #(
        Some(input.Written(one.at, covered, option.values(lines))),
        list.append(failures, doubled),
      )
    }
  }
}

/// Every line of the stored brief that the model wrote, with its section and
/// its place in the section. A row that code added is left out here, and the
/// lines the model wrote keep their places because code rows are added last.
fn brief_sections(one: Brief) -> List(#(Section, Int, brief.Line)) {
  [
    #(brief.Where, one.where),
    #(brief.Decisions, one.decisions),
    #(brief.Results, one.results),
    #(brief.Open, one.open),
    #(brief.Changes, one.changes),
  ]
  |> list.flat_map(fn(section) {
    list.index_map(section.1, fn(line, index) { #(section.0, index + 1, line) })
  })
  |> list.filter(fn(entry) { { entry.2 }.from == brief.Model })
}

/// One line of the cards, or nothing when none of its facts is on the lineage.
fn line_of(
  entry: #(Section, Int, brief.Line),
  stored: Stored,
  story: Story,
) -> Result(Option(input.Line), Failure) {
  let #(section, index, line) = entry
  let subject = ForLine(section, index)
  let present = list.filter_map(line.cites, fn(n) { dict.get(story.facts, n) })

  // A line whose facts are all off the lineage goes after a rewind.
  case present {
    [] -> Ok(None)
    [_, ..] -> {
      use place <- result.try(newest_story(subject, present, story))

      Ok(
        Some(input.Line(
          section,
          index,
          line.text,
          list.map(present, cite),
          place,
          currency(line, stored),
        )),
      )
    }
  }
}

/// Whether the facts a line cites have moved on since it was written.
fn currency(line: brief.Line, stored: Stored) -> input.Currency {
  // `brief.changed` is the one reading of "changed since".
  case brief.changed(line, stored.facts) {
    True -> input.ChangedSince
    False -> input.Current
  }
}

/// The newest story position among several facts.
fn newest_story(
  subject: Subject,
  facts: List(Derived),
  story: Story,
) -> Result(Position, Failure) {
  use places <- result.try(
    list.try_map(facts, fn(one) { story_place(subject, one.fact.n, story) }),
  )

  // No fact gives no position.
  case places {
    [first, ..rest] -> Ok(list.fold(rest, first, newer))
    [] -> Error(NoStamp(subject, []))
  }
}

/// The rows of the open facts that no model line under "Open or untested"
/// stands in for, rebuilt from the current state.
fn rows_of(stored: Stored, story: Story) -> #(List(input.Row), List(Failure)) {
  let covered = covered_by_lines(stored.brief)

  stored.facts
  |> list.filter(state.is_open)
  |> list.filter(fn(one) { !set.contains(covered, one.fact.n) })
  |> list.sort(fn(a, b) { int.compare(a.fact.n, b.fact.n) })
  |> list.filter_map(row_of)
  |> list.map(fn(pair) { row_place(pair, story) })
  |> split
}

/// The numbers of the facts that a model line under "Open or untested" cites.
fn covered_by_lines(stored: Option(Brief)) -> Set(Int) {
  // With no brief nothing is covered.
  case stored {
    None -> set.new()
    Some(one) ->
      one.open
      |> list.filter(fn(line) { line.from == brief.Model })
      |> list.flat_map(fn(line) { line.cites })
      |> set.from_list
  }
}

/// A row without its position, for an open fact.
fn row_of(one: Derived) -> Result(#(input.Row, Derived), Nil) {
  // Only a blocker or a caveat can be an open problem.
  let problem = case one.fact.kind {
    fact.Blocker -> Ok(input.OpenBlocker)
    fact.Caveat -> Ok(input.OpenCaveat)
    fact.Decision | fact.Milestone | fact.Event | fact.Progress -> Error(Nil)
  }

  // The standing gives the settlement, and a closed fact has no row.
  let settlement = case one.standing {
    state.Current -> Ok(input.Unsettled)
    state.ClaimedClosed(by:, ..) -> Ok(input.AgentSaysSettled(by))
    state.Reopened(by:, corrected_by:, ..) ->
      Ok(input.SettlementCorrected(by, corrected_by))
    state.Closed(..) -> Error(Nil)
  }

  // A row needs both an open kind and a standing that is not closed.
  case problem, settlement {
    Ok(which), Ok(settled) ->
      Ok(#(
        input.Row(
          one.fact.n,
          which,
          one.fact.says,
          one.fact.quote,
          settled,
          input.Position(0, 0),
        ),
        one,
      ))
    _, _ -> Error(Nil)
  }
}

/// A row with its story's position.
fn row_place(
  pair: #(input.Row, Derived),
  story: Story,
) -> Result(input.Row, Failure) {
  let #(row, one) = pair

  story_place(ForRow(one.fact.n), one.fact.n, story)
  |> result.map(fn(place) { input.Row(..row, place:) })
}

/// The claims, each with the position of its message.
fn claims_of(
  stored: Stored,
  story: Story,
) -> #(List(input.Said), List(Failure)) {
  let #(said, failures) =
    stored.claims
    |> list.map(fn(claim) { claim_of(claim, stored, story) })
    |> split
  let doubled =
    repeated(list.map(stored.claims, fn(claim) { claim.n }))
    |> list.map(fn(n) { Duplicate(ForClaim(n)) })

  #(option.values(said), list.append(failures, doubled))
}

/// One claim of the cards, or nothing when its message is off the lineage.
fn claim_of(
  claim: fact.Claim,
  stored: Stored,
  story: Story,
) -> Result(Option(input.Said), Failure) {
  let subject = ForClaim(claim.n)

  // An empty principal is refused where it enters, and a message that is off
  // the lineage takes its claim with it.
  case claim.principal, set.contains(stored.lineage, claim.message) {
    "", _ -> Error(EmptyPrincipal(subject))
    _, False -> Ok(None)
    _, True ->
      place_of(subject, [claim.message], story)
      |> result.map(fn(place) { Some(input.Said(claim, place)) })
  }
}

/// The answers, each with the position of its message.
fn answers_of(
  stored: Stored,
  story: Story,
) -> #(List(input.Answer), List(Failure)) {
  let #(answers, failures) =
    stored.answers
    |> list.map(fn(one) { answer_of(one, stored, story) })
    |> split
  let doubled =
    repeated(list.map(stored.answers, fn(one) { one.ask }))
    |> list.map(fn(ask) { Duplicate(ForAnswer(ask)) })

  #(option.values(answers), list.append(failures, doubled))
}

/// One answer of the cards, or nothing when its message is off the lineage.
fn answer_of(
  one: Chosen,
  stored: Stored,
  story: Story,
) -> Result(Option(input.Answer), Failure) {
  let subject = ForAnswer(one.ask)

  // As for a claim, an empty principal is refused and an off-lineage message
  // takes its answer with it.
  case one.principal, set.contains(stored.lineage, one.message) {
    "", _ -> Error(EmptyPrincipal(subject))
    _, False -> Ok(None)
    _, True ->
      place_of(subject, [one.message], story)
      |> result.map(fn(place) {
        Some(input.Answer(
          one.ask,
          one.principal,
          one.name,
          one.question,
          one.answer,
          place,
        ))
      })
  }
}

/// The gaps, each with the position of its last record.
fn gaps_of(stored: Stored, story: Story) -> #(List(input.Gap), List(Failure)) {
  let #(gaps, failures) =
    stored.gaps
    |> list.map(fn(gap) { gap_of(gap, stored, story) })
    |> split
  let doubled =
    repeated(list.map(stored.gaps, fn(gap) { gap.to_seq }))
    |> list.map(fn(to_seq) { Duplicate(ForGap(to_seq)) })

  #(option.values(gaps), list.append(failures, doubled))
}

/// One gap of the cards, or nothing when its last record is off the lineage.
fn gap_of(
  gap: progress.Gap,
  stored: Stored,
  story: Story,
) -> Result(Option(input.Gap), Failure) {
  // A gap whose last record is off the lineage is not read on this lineage.
  case set.contains(stored.lineage, gap.through) {
    False -> Ok(None)
    True ->
      place_of(ForGap(gap.to_seq), [gap.through], story)
      |> result.map(fn(place) {
        Some(input.Gap(gap.from_seq, gap.to_seq, place))
      })
  }
}

/// The facts that came after the brief and that no card shows. With no brief
/// that is every fact that has no row, since nothing has summarized any yet.
fn newer_of(stored: Stored, rows: List(input.Row)) -> List(Int) {
  let shown = set.from_list(list.map(rows, fn(row) { row.fact }))

  // With a brief, a fact is newer when its number is above the brief's, and
  // with none every fact is.
  let after = case stored.brief {
    Some(one) -> one.through
    None -> 0
  }

  stored.facts
  |> list.map(fn(one) { one.fact.n })
  |> list.filter(fn(n) { n > after && !set.contains(shown, n) })
  |> list.unique
  |> list.sort(int.compare)
}

/// A failure for each fact that was given twice.
fn repeated_facts(facts: List(Derived)) -> List(Failure) {
  repeated(list.map(facts, fn(one) { one.fact.n }))
  |> list.map(fn(n) { Duplicate(ForFact(n)) })
}

/// The keys that occur more than once, each once.
fn repeated(keys: List(a)) -> List(a) {
  let #(_, found) =
    list.fold(keys, #(set.new(), set.new()), fn(state, key) {
      let #(seen, twice) = state

      // A key seen before is a repeat.
      case set.contains(seen, key) {
        True -> #(seen, set.insert(twice, key))
        False -> #(set.insert(seen, key), twice)
      }
    })

  set.to_list(found)
}

/// Splits results into the values and the failures.
fn split(results: List(Result(a, Failure))) -> #(List(a), List(Failure)) {
  list.fold(list.reverse(results), #([], []), fn(state, one) {
    // Each result goes to the list it belongs in, in order.
    case one {
      Ok(value) -> #([value, ..state.0], state.1)
      Error(why) -> #(state.0, [why, ..state.1])
    }
  })
}
