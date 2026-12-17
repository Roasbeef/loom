//// Building the cards' input from slice 1's own values, in one place.
////
//// The daemon hands this module what slice 1 stores: the stored brief, which
//// holds only lines the model wrote, every stored fact, the claims, the gaps, the
//// harness's counts, the lineage's records and the ask answers it chose. The
//// states of the facts are worked out here (`state.work_out`), so a caller
//// cannot pass the states of another lineage or a shortened list. Everything
//// else the cards need is worked out here too, so that a wrong choice cannot be
//// made elsewhere:
////
//// - A stored brief holds only lines the model wrote, and a `Row` is built from
////   the current state for every open blocker or caveat that no line under
////   "Open or untested" cites. Every open problem is shown, including one that
////   a line the limit cut used to cite, and no stored row can say "found
////   settled" about a fact that was reopened since.
//// - A fact's position is the newest record among its own cites, the cites of
////   every fact on the lineage that links to it directly (whatever the link's
////   kind and basis, and including a settler that a later fact replaced), and
////   the cites of every fact that has a `corrects` link to one of those. Those
////   are the only facts that `state.work_out` reads for a fact's standing: the
////   latest link into it (`fold_links`), and the correction of the fact that
////   settled it (`corrections`, `reopened`). The rule keeps every direct linker
////   and every corrector, not only the latest, so it cannot move back: while
////   the lineage only grows, each set only grows, so the newest record only
////   stays or rises. A line takes the newest position among the facts it cites
////   by the same rule.
//// - A changed standing raises the position. A fact is stored in the batch of
////   the part it was read from, in order, a fact cites only records of its own
////   part, a gap counts as covered and is never read again on the same lineage,
////   and a rewind resets every mark. So the fact that changes a standing cites
////   records newer than every record that an earlier part read, and a reader
////   never sees the state between two facts of one part. The property tests
////   check both claims with a fact whose cites are newer than everything
////   before it.
//// - A line none of whose facts is on the lineage goes with them after a rewind
////   (note 4.7). A claim, an answer or a gap whose record is off the lineage
////   goes too.
//// - A record on the lineage with no stamp fails the whole view with a typed
////   `Failure` for each such card, and so does a fact number that a stored
////   brief line cites and the caller did not give. A card is never left out for
////   either.
//// - `newer` is the facts newer than the brief that no card shows.
//// - A line carries its `since`, which is `brief.line_since` over every fact the
////   stored line cites, and the brief's number. A row carries neither: it is
////   built from the facts, so only the position can make it new
////   (protocol-change/135, section 8).
////
//// ## What the caller must give
////
//// - `facts` is every stored fact, with the ones off the lineage. A fact off
////   the lineage is normal after a rewind and takes no part. A fact the caller
////   leaves out that no brief line cites cannot be noticed, so the caller must
////   not leave one out.
//// - `stamps` holds a stamp for every record on the lineage that a card can
////   cite, and `lineage` holds the entry ids of the whole lineage.
//// - `authors` holds, for each fact with words, the author that
////   `copy.shared_author` gives for the fact's cited records as rendered.
////   Only the caller has those records. A fact left out has no author.
//// - `answers` holds one chosen answer for each ask, which `asked.of` makes
////   from the stored asks and the list the claims come from. This module
////   never chooses between two messages.
//// - `known` is the `record.Known` value that `record.lineage` was given. A
////   session that moved here carries the claims and answers that another
////   daemon stored, and this daemon cannot say who those principals are. A
////   claim or an answer whose principal is not in `known` is left out, with no
////   failure, and so is the name of a quote's author whose principal is not in
////   it. The empty principal is never known. Two daemons that gave one
////   custom id to different people cannot be told apart, and that is a stated
////   limit (protocol-change/135, section 10b).
////
//// ## Flow
////
//// `assemble` → `written_of` / `rows_of` / `claims_of` / `answers_of` /
//// `gaps_of` → `fact_place`
////
//// 1. `assemble` works out the states and indexes the facts, their linkers,
////    their correctors and the stamps, once.
//// 2. Each kind of card is built from its own stored item, and every failure
////    is collected.
//// 3. `fact_place` is the one position rule that lines and rows share.
//// 4. `newer_of` lists the facts no card shows.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import session_view/insight/brief.{type Brief, type Section}
import session_view/insight/codec
import session_view/insight/fact
import session_view/insight/input.{type Input, type Position}
import session_view/insight/progress
import session_view/insight/record.{type Known}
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
    /// As stored: the model's checked lines only.
    brief: Option(Brief),
    /// Every stored fact, the ones off the lineage included.
    facts: List(fact.Fact),
    claims: List(fact.Claim),
    answers: List(Chosen),
    gaps: List(progress.Gap),
    harness: state.Counts,
    /// The entry ids of the whole current lineage.
    lineage: Set(String),
    stamps: List(Stamp),
    /// The principals this daemon holds, the same value that
    /// `record.lineage` was given, or `record.no_one()` for a relayed session.
    /// A claim, an answer or a quote's author whose principal is not in it is
    /// left out of the cards, with no failure: a session that moved here
    /// carries the claims the first daemon stored, and this daemon cannot say
    /// who those people are.
    known: Known,
    /// For facts with words, by fact number, who wrote the quote:
    /// `copy.shared_author` over the fact's cited records as rendered. A
    /// fact with no entry has no author, and neither has one whose entry is
    /// over `insight.open_author_bytes`. A withheld fact's author is in the
    /// fact itself, and an entry for one is not read. A person not in `known`
    /// is not named, as for a withheld quote.
    authors: Dict(Int, fact.Author),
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

  /// A stored brief line cites a fact that the caller did not give.
  NoSuchFact(subject: Subject, n: Int)

  /// Two items would have one reference.
  Duplicate(subject: Subject)
}

/// What the cards are read from, indexed once.
type Index {
  Index(
    /// Every fact the caller gave, by number.
    given: Dict(Int, fact.Fact),
    /// The facts on the lineage with their standings, in fact order.
    derived: List(Derived),
    /// The same, by number.
    facts: Dict(Int, Derived),
    /// For each fact, the numbers of the facts that link to it directly.
    linked_by: Dict(Int, List(Int)),
    /// For each fact, the numbers of the facts that have a `corrects` link to it.
    corrected_by: Dict(Int, List(Int)),
    table: Dict(String, Stamp),
  )
}

/// Builds the input of the cards, or says everything that is wrong.
///
/// ## Examples
///
/// ```gleam
/// let stored =
///   assemble.Stored(None, [], [], [], [], state.Counts(0, 0), set.new(), [], record.no_one(), dict.new())
/// assert assemble.assemble(stored) == Ok(input.Input(None, [], [], [], [], state.Counts(0, 0), []))
/// ```
pub fn assemble(stored: Stored) -> Result(Input, List(Failure)) {
  let index = index(stored)
  let #(written, line_failures) = written_of(stored, index)
  let #(rows, row_failures) = rows_of(stored, index)
  let #(claims, claim_failures) = claims_of(stored, index)
  let #(answers, answer_failures) = answers_of(stored, index)
  let #(gaps, gap_failures) = gaps_of(stored, index)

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
        newer_of(stored, index, rows),
      ))
    [_, ..] -> Error(failures)
  }
}

/// Works out the states, and indexes the facts, the links between them and the
/// stamps, once.
fn index(stored: Stored) -> Index {
  let derived = state.work_out(stored.facts, stored.lineage)
  let given =
    list.fold(stored.facts, dict.new(), fn(table, one) {
      dict.insert(table, one.n, one)
    })
  let facts =
    list.fold(derived, dict.new(), fn(table, one) {
      dict.insert(table, one.fact.n, one)
    })

  // A link counts only when it points to an earlier fact that is on the
  // lineage, as `state.work_out` reads it.
  let valid =
    list.flat_map(derived, fn(later) {
      list.filter_map(later.fact.links, fn(link) {
        case link.to < later.fact.n && dict.has_key(facts, link.to) {
          True -> Ok(#(link, later.fact.n))
          False -> Error(Nil)
        }
      })
    })
  let stamps =
    list.fold(stored.stamps, dict.new(), fn(table, one) {
      dict.insert(table, one.entry, one)
    })

  Index(
    given,
    derived,
    facts,
    collect(list.map(valid, fn(pair) { #({ pair.0 }.to, pair.1) })),
    collect(
      list.filter_map(valid, fn(pair) {
        case { pair.0 }.rel {
          fact.Corrects -> Ok(#({ pair.0 }.to, pair.1))
          fact.Resolves | fact.Replaces -> Error(Nil)
        }
      }),
    ),
    stamps,
  )
}

/// Groups `#(key, value)` pairs by key.
fn collect(pairs: List(#(Int, Int))) -> Dict(Int, List(Int)) {
  list.fold(pairs, dict.new(), fn(table, pair) {
    dict.upsert(table, pair.0, fn(found) {
      case found {
        Some(known) -> [pair.1, ..known]
        None -> [pair.1]
      }
    })
  })
}

/// The position of the newest of these records, or the entries that have no
/// stamp. A card that cites nothing has no position either.
fn place_of(
  subject: Subject,
  cites: List(String),
  index: Index,
) -> Result(Position, Failure) {
  let looked =
    list.map(cites, fn(entry) { #(entry, dict.get(index.table, entry)) })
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

/// The position of a fact on the lineage: the newest record among its own cites,
/// the cites of every fact that links to it directly, and the cites of every
/// fact that has a `corrects` link to one of those.
fn fact_place(
  subject: Subject,
  one: Derived,
  index: Index,
) -> Result(Position, Failure) {
  let n = one.fact.n
  let linkers = numbers(index.linked_by, n)
  let correctors = list.flat_map(linkers, numbers(index.corrected_by, _))
  let cites =
    list.flat_map([n, ..list.append(linkers, correctors)], fn(member) {
      case dict.get(index.facts, member) {
        Ok(found) -> found.fact.cites
        Error(Nil) -> []
      }
    })

  place_of(subject, cites, index)
}

/// The numbers a table lists under a key, or none.
fn numbers(table: Dict(Int, List(Int)), key: Int) -> List(Int) {
  result.unwrap(dict.get(table, key), [])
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

/// A stored line with its section, its place in the section and its `since`.
type Entry {
  Entry(section: Section, index: Int, line: brief.Line, since: Int)
}

/// The lines of a stored brief, as lines of the cards. Every line is checked: a
/// fact number it cites that the caller did not give fails the view.
fn written_of(
  stored: Stored,
  index: Index,
) -> #(Option(input.Written), List(Failure)) {
  // With no brief there are no lines.
  case stored.brief {
    None -> #(None, [])
    Some(one) -> {
      let entries = entries_of(one)
      let missing =
        list.flat_map(entries, fn(entry) { unknown_cites(entry, index) })
      let #(lines, failures) =
        entries
        |> list.map(fn(entry) { line_of(entry, index) })
        |> split

      #(
        Some(input.Written(
          one.at,
          one.number,
          brief.covers_to(one, stored.lineage),
          option.values(lines),
        )),
        list.append(missing, failures),
      )
    }
  }
}

/// Every line of the stored brief with its section, its place in it and its
/// `since`. `brief.line_since` is the only function that works the value out, so
/// no line is made new by any other rule.
fn entries_of(one: Brief) -> List(Entry) {
  [
    #(brief.Where, one.where),
    #(brief.Decisions, one.decisions),
    #(brief.Results, one.results),
    #(brief.Open, one.open),
    #(brief.Changes, one.changes),
  ]
  |> list.flat_map(fn(section) {
    list.index_map(section.1, fn(line, position) {
      Entry(section.0, position + 1, line, brief.line_since(one, line))
    })
  })
}

/// A failure for each fact number the line cites that the caller did not give.
fn unknown_cites(entry: Entry, index: Index) -> List(Failure) {
  entry.line.cites
  |> list.filter(fn(n) { !dict.has_key(index.given, n) })
  |> list.map(fn(n) { NoSuchFact(ForLine(entry.section, entry.index), n) })
}

/// One line of the cards, or nothing when none of its facts is on the lineage.
fn line_of(entry: Entry, index: Index) -> Result(Option(input.Line), Failure) {
  let subject = ForLine(entry.section, entry.index)
  let present =
    list.filter_map(entry.line.cites, fn(n) { dict.get(index.facts, n) })

  // A line whose facts are all off the lineage goes after a rewind.
  case present {
    [] -> Ok(None)
    [_, ..] -> {
      use place <- result.try(newest_place(subject, present, index))

      Ok(
        Some(input.Line(
          entry.section,
          entry.index,
          entry.line.text,
          list.map(present, cite),
          place,
          currency(entry.line, index),
          entry.since,
        )),
      )
    }
  }
}

/// Whether the facts a line cites have moved on since it was written.
fn currency(line: brief.Line, index: Index) -> input.Currency {
  // `brief.changed` is the one reading of "changed since".
  case brief.changed(line, index.derived) {
    True -> input.ChangedSince
    False -> input.Current
  }
}

/// The newest position among several facts.
fn newest_place(
  subject: Subject,
  facts: List(Derived),
  index: Index,
) -> Result(Position, Failure) {
  use places <- result.try(
    list.try_map(facts, fn(one) { fact_place(subject, one, index) }),
  )

  // No fact gives no position.
  case places {
    [first, ..rest] -> Ok(list.fold(rest, first, newer))
    [] -> Error(NoStamp(subject, []))
  }
}

/// The rows of the open facts that no model line under "Open or untested"
/// stands in for, rebuilt from the current state.
fn rows_of(stored: Stored, index: Index) -> #(List(input.Row), List(Failure)) {
  let covered = covered_by_lines(stored.brief)

  open_facts(index)
  |> list.filter(fn(one) { !set.contains(covered, one.0.fact.n) })
  |> list.map(fn(one) { row_of(one.0, one.1, one.2, index, stored) })
  |> split
}

/// The row of every open fact, covered by a line or not, in fact order. A
/// stored copy keeps all of them (`insight/copy.Open`), and its reader drops
/// the covered ones with the same rule as `assemble` (`brief.covered`). It is
/// the writer's side of that copy, so the position of a covered fact is worked
/// out here, once, by the same rule as a row's.
///
/// ## Examples
///
/// ```gleam
/// let stored =
///   assemble.Stored(None, [], [], [], [], state.Counts(0, 0), set.new(), [], record.no_one(), dict.new())
/// assert assemble.open_rows(stored) == Ok([])
/// ```
pub fn open_rows(stored: Stored) -> Result(List(input.Row), List(Failure)) {
  let index = index(stored)
  let #(rows, failures) =
    open_facts(index)
    |> list.map(fn(one) { row_of(one.0, one.1, one.2, index, stored) })
    |> split

  // Any failure fails every row, as it fails the whole view.
  case failures {
    [] -> Ok(rows)
    [_, ..] -> Error(failures)
  }
}

/// The open blockers and caveats on the lineage, by number, each with its
/// problem and what its standing says of a settlement.
fn open_facts(
  index: Index,
) -> List(#(Derived, input.Problem, input.Settlement)) {
  index.derived
  |> list.filter(state.is_open)
  |> list.sort(fn(a, b) { int.compare(a.fact.n, b.fact.n) })
  |> list.filter_map(fn(one) {
    row_parts(one) |> result.map(fn(parts) { #(one, parts.0, parts.1) })
  })
}

/// The numbers of the facts that a model line under "Open or untested" cites.
/// `brief.covered` holds the rule, so the cards' reader applies the same one.
fn covered_by_lines(stored: Option(Brief)) -> Set(Int) {
  // With no brief nothing is covered.
  case stored {
    None -> set.new()
    Some(one) ->
      [brief.Where, brief.Decisions, brief.Results, brief.Open, brief.Changes]
      |> list.flat_map(fn(section) {
        list.map(brief.lines(one, section), fn(line) { #(section, line.cites) })
      })
      |> brief.covered
  }
}

/// What kind of problem an open fact is and what its standing says of a
/// settlement.
fn row_parts(one: Derived) -> Result(#(input.Problem, input.Settlement), Nil) {
  // Only a blocker or a caveat can be an open problem.
  use problem <- result.try(case one.fact.kind {
    fact.Blocker -> Ok(input.OpenBlocker)
    fact.Caveat -> Ok(input.OpenCaveat)
    fact.Decision | fact.Milestone | fact.Event | fact.Progress -> Error(Nil)
  })

  // The standing gives the settlement, and a closed fact has no row.
  use settlement <- result.try(case one.standing {
    state.Current -> Ok(input.Unsettled)
    state.ClaimedClosed(by:, ..) -> Ok(input.AgentSaysSettled(by))
    state.Reopened(by:, corrected_by:, ..) ->
      Ok(input.SettlementCorrected(by, corrected_by))
    state.Closed(..) -> Error(Nil)
  })

  Ok(#(problem, settlement))
}

/// The row of an open fact, with its position.
fn row_of(
  one: Derived,
  problem: input.Problem,
  settlement: input.Settlement,
  index: Index,
  stored: Stored,
) -> Result(input.Row, Failure) {
  use place <- result.try(fact_place(ForRow(one.fact.n), one, index))

  Ok(input.Row(
    one.fact.n,
    problem,
    credited(one.fact.says, stored.known),
    one.fact.quote,
    settlement,
    place,
    row_author(one.fact, stored),
  ))
}

/// The author of the quote of a fact with words, as `Stored.authors` gives it,
/// as `named` allows and as `codec.recordable_author` allows. The limit is
/// applied here too, so that an entry that did not come from
/// `copy.shared_author` costs its own row the author and never the whole copy.
/// A withheld fact has none here, because its words already name it.
fn row_author(one: fact.Fact, stored: Stored) -> Option(fact.Author) {
  case one.says {
    fact.Withheld(..) -> None
    fact.Says(..) ->
      dict.get(stored.authors, one.n)
      |> option.from_result
      |> option.map(named(_, stored.known))
      |> option.then(codec.recordable_author)
  }
}

/// A fact's words, with the author of a withheld quote credited as `named`
/// allows.
fn credited(says: fact.Says, known: Known) -> fact.Says {
  case says {
    fact.Withheld(author:) -> fact.Withheld(named(author, known))
    fact.Says(..) -> says
  }
}

/// An author credited only when this daemon holds that person. A person it does
/// not hold is named by what is known of them, a message from a sender this
/// daemon does not know, and the stored name is not drawn.
fn named(author: fact.Author, known: Known) -> fact.Author {
  case author {
    fact.ByPerson(principal:, ..) ->
      case record.is_known(known, principal) {
        True -> author
        False -> fact.ByOther(fact.unknown_sender_words)
      }
    fact.ByAgent
    | fact.BySubagent
    | fact.ByTool(..)
    | fact.ByAttachment
    | fact.ByOther(..) -> author
  }
}

/// The claims, each with the position of its message.
fn claims_of(
  stored: Stored,
  index: Index,
) -> #(List(input.Said), List(Failure)) {
  let #(said, failures) =
    stored.claims
    |> list.map(fn(claim) { claim_of(claim, stored, index) })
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
  index: Index,
) -> Result(Option(input.Said), Failure) {
  let subject = ForClaim(claim.n)

  // A principal this daemon does not hold is not a person here, and a message
  // that is off the lineage takes its claim with it. Neither is a failure.
  case
    record.is_known(stored.known, claim.principal),
    set.contains(stored.lineage, claim.message)
  {
    False, _ | _, False -> Ok(None)
    True, True ->
      place_of(subject, [claim.message], index)
      |> result.map(fn(place) { Some(input.Said(claim, place)) })
  }
}

/// The answers, each with the position of its message.
fn answers_of(
  stored: Stored,
  index: Index,
) -> #(List(input.Answer), List(Failure)) {
  let #(answers, failures) =
    stored.answers
    |> list.map(fn(one) { answer_of(one, stored, index) })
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
  index: Index,
) -> Result(Option(input.Answer), Failure) {
  let subject = ForAnswer(one.ask)

  // As for a claim, an unknown principal and an off-lineage message each leave
  // the answer out.
  case
    record.is_known(stored.known, one.principal),
    set.contains(stored.lineage, one.message)
  {
    False, _ | _, False -> Ok(None)
    True, True ->
      place_of(subject, [one.message], index)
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
fn gaps_of(stored: Stored, index: Index) -> #(List(input.Gap), List(Failure)) {
  let #(gaps, failures) =
    stored.gaps
    |> list.map(fn(gap) { gap_of(gap, stored, index) })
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
  index: Index,
) -> Result(Option(input.Gap), Failure) {
  // A gap whose last record is off the lineage is not read on this lineage.
  case set.contains(stored.lineage, gap.through) {
    False -> Ok(None)
    True ->
      place_of(ForGap(gap.to_seq), [gap.through], index)
      |> result.map(fn(place) {
        Some(input.Gap(gap.from_seq, gap.to_seq, place, gap.reason))
      })
  }
}

/// The facts that came after the brief and that no card shows. With no brief
/// that is every fact that has no row, since nothing has summarized any yet.
fn newer_of(stored: Stored, index: Index, rows: List(input.Row)) -> List(Int) {
  let shown = set.from_list(list.map(rows, fn(row) { row.fact }))

  // With a brief, a fact is newer when its number is above the brief's, and
  // with none every fact is.
  let after = case stored.brief {
    Some(one) -> one.through
    None -> 0
  }

  index.derived
  |> list.map(fn(one) { one.fact.n })
  |> list.filter(fn(n) { n > after && !set.contains(shown, n) })
  |> list.unique
  |> list.sort(int.compare)
}

/// A failure for each fact that was given twice.
fn repeated_facts(facts: List(fact.Fact)) -> List(Failure) {
  repeated(list.map(facts, fn(one) { one.n }))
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
