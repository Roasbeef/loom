//// Typed Insights replies for the encoder tests, and what the page's decoders
//// must read back from each. A fixture holds a card, what it carries, and the
//// words the page must get for it, written out by hand, so the expected values
//// do not come from the code under test. This module has no `_test` suffix, so
//// the test runner does not treat it as a suite.

import gleam/list
import gleam/option.{type Option, None, Some}
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/reply
import web_view/insights_feed
import web_view/session_brief

/// A card as it is sent, and what a page reads from it.
pub type Entry {
  Entry(
    card: card.Card,
    extras: reply.Extras,
    /// The words the card sends.
    text: String,
    /// The quote the card sends.
    quote: Option(String),
  )
}

/// The reader's principal.
pub fn reader() -> input.Principal {
  let assert Ok(one) = input.principal("p-reader") as "the id is not empty"

  one
}

fn at(seq: Int) -> input.Position {
  input.Position(seq, 1000 + seq)
}

fn dated(
  seq: Int,
  age: card.Age,
  content: card.Content,
  clipped: List(card.Text),
) -> card.Card {
  card.Dated(at(seq), age, content, clipped)
}

fn line(
  seq: Int,
  section: brief.Section,
  index: Int,
  kind: card.Kind,
  words: String,
  age: card.Age,
) -> Entry {
  let one =
    dated(
      seq,
      age,
      card.LineCard(kind, 4, section, index, words, input.Current, 2),
      [],
    )

  Entry(one, reply.Extras(None, [], None), words, None)
}

fn claim(
  seq: Int,
  n: Int,
  act: fact.Act,
  kind_sender: card.Sender,
  words: String,
  quote: String,
  clipped: List(card.Text),
) -> Entry {
  let who = case kind_sender {
    card.Reader -> #("p-reader", "You")
    card.Person(principal:, name:, ..) -> #(principal, name)
  }
  let one =
    dated(
      seq,
      card.New,
      card.ClaimCard(
        kind_sender,
        fact.Claim(n, act, words, who.0, who.1, "e1", quote, None, 1000 + seq),
      ),
      clipped,
    )

  Entry(
    one,
    reply.Extras(reply.by_of(one, reader()), [], None),
    words,
    Some(quote),
  )
}

/// One card of every kind (the 19 of section 7 and `settled`), across all seven
/// groups.
pub fn every_kind() -> List(Entry) {
  let alex = card.Person("p-alex-1", "Alex", card.Numbered(1, 2))
  let answer =
    dated(
      900,
      card.Before,
      card.AnswerCard(
        card.Reader,
        input.Answer(
          "ask-1",
          "p-reader",
          "You",
          "1. Cover streaming?",
          "   Yes",
          at(900),
        ),
      ),
      [],
    )
  let open =
    dated(
      800,
      card.New,
      card.OpenCard(
        7,
        input.OpenCaveat,
        "No live run.",
        Some("Only a scripted test."),
        "scripted provider",
        input.AgentSaysSettled(9),
        None,
      ),
      [card.OpenText, card.QuoteText],
    )
  let waiting =
    dated(
      810,
      card.New,
      card.WaitingCard(
        8,
        input.OpenBlocker,
        "wait for the owner",
        fact.ByPerson("Sam", "p-sam"),
        input.Unsettled,
      ),
      [],
    )
  let gap = dated(820, card.New, card.GapCard(780, 820, None), [])
  let count = card.Tally(card.Count(card.ContinuesAfterFailure, 11))

  [
    Entry(
      waiting,
      reply.Extras(reply.by_of(waiting, reader()), [], None),
      "",
      Some("wait for the owner"),
    ),
    line(10, brief.Where, 0, card.Status, "Status line.", card.New),
    line(20, brief.Results, 0, card.Outcome, "Result line.", card.Before),
    line(21, brief.Results, 1, card.Milestone, "Milestone line.", card.New),
    line(22, brief.Results, 2, card.Event, "Event line.", card.New),
    line(23, brief.Results, 3, card.Progress, "Progress line.", card.Unmarked),
    line(30, brief.Open, 0, card.Blocker, "Blocker line.", card.New),
    line(31, brief.Open, 1, card.Caveat, "Caveat line.", card.New),
    line(32, brief.Open, 2, card.Settled, "Settled line.", card.Before),
    Entry(
      open,
      reply.Extras(
        Some(reply.By(
          reply.FromOther,
          reply.AgentRole,
          None,
          None,
          card.Distinct,
        )),
        [card.FactRef(7), card.LineRef(4, brief.Open, 2)],
        None,
      ),
      "No live run.\nOnly a scripted test.\n"
        <> card.settlement_words(input.AgentSaysSettled(9)),
      Some("scripted provider"),
    ),
    line(40, brief.Decisions, 0, card.Decision, "Decision line.", card.New),
    line(50, brief.Changes, 0, card.Change, "Change line.", card.New),
    claim(60, 1, fact.Asked, card.Reader, "asked it", "go", []),
    claim(61, 2, fact.Chose, card.Reader, "chose it", "this one", []),
    claim(62, 3, fact.Approved, alex, "approved it", "ok", []),
    claim(63, 4, fact.Limited, alex, "limited it", "only 1", [card.ClaimText]),
    claim(64, 5, fact.RuledOut, alex, "ruled it out", "no", []),
    claim(65, 6, fact.Corrected, card.Reader, "corrected it", "not that", [
      card.QuoteText,
    ]),
    Entry(
      answer,
      reply.Extras(reply.by_of(answer, reader()), [], None),
      "1. Cover streaming?\n   Yes",
      None,
    ),
    Entry(
      gap,
      reply.Extras(None, [], None),
      "Records 780 to 820 were not summarized. The transcript is unchanged.",
      None,
    ),
    Entry(
      count,
      reply.Extras(None, [], None),
      "A message that only said to continue came straight after a failed response 11 times.",
      None,
    ),
  ]
}

/// What the page reads for one entry, written out from the entry's own
/// declared words.
pub fn expected_card(
  entry: Entry,
  id: String,
  group: insights_feed.Group,
  kind: insights_feed.Kind,
  source: insights_feed.Source,
) -> insights_feed.Card {
  let #(seq, at_time) = case card.position(entry.card) {
    Some(found) -> #(Some(found.seq), Some(found.at))
    None -> #(None, None)
  }
  let age = case entry.card {
    card.Dated(age:, ..) -> age
    card.Tally(..) -> card.Unmarked
  }
  let clipped = case entry.card {
    card.Dated(clipped:, ..) -> cuts(clipped)
    card.Tally(..) -> []
  }

  insights_feed.Card(
    id:,
    group:,
    kind:,
    seq:,
    at: at_time,
    age:,
    source:,
    text: session_brief.untrusted(entry.text),
    quote: option.map(entry.quote, session_brief.untrusted),
    by: option.map(entry.extras.by, author),
    mark: option.map(entry.extras.mark, line_mark),
    clipped:,
  )
}

/// The cuts a page reads from the names of the clipped texts: the quote first,
/// then any other text, each at most once.
pub fn cuts(texts: List(card.Text)) -> List(insights_feed.Cut) {
  list.flatten([
    case list.contains(texts, card.QuoteText) {
      True -> [insights_feed.QuoteCut]
      False -> []
    },
    case list.any(texts, fn(text) { text != card.QuoteText }) {
      True -> [insights_feed.TextCut]
      False -> []
    },
  ])
}

/// What a page reads from a `by`.
pub fn author(by: reply.By) -> insights_feed.Author {
  insights_feed.Author(
    from: case by.from {
      reply.FromReader -> insights_feed.FromReader
      reply.FromOther -> insights_feed.FromOther
    },
    role: case by.role {
      reply.PersonRole -> insights_feed.PersonRole
      reply.AgentRole -> insights_feed.AgentRole
      reply.SubagentRole -> insights_feed.SubagentRole
      reply.ToolRole -> insights_feed.ToolRole
      reply.AttachmentRole -> insights_feed.AttachmentRole
      reply.HarnessRole -> insights_feed.HarnessRole
    },
    principal: by.principal,
    name: option.map(by.name, session_brief.untrusted),
    same: case by.same {
      card.Distinct -> None
      card.Numbered(number:, of:) -> Some(insights_feed.Same(number, of))
    },
  )
}

/// The reader's own mark as the page names it.
pub fn line_mark(mark: reply.LineMark) -> insights_feed.LineMark {
  case mark {
    reply.Useful -> insights_feed.Useful
    reply.Noise -> insights_feed.Noise
    reply.Wrong -> insights_feed.Wrong
  }
}

/// The status a page reads.
pub fn status(status: reply.Status) -> insights_feed.Status {
  case status {
    reply.Current -> insights_feed.Current
    reply.Behind -> insights_feed.Behind
    reply.Working -> insights_feed.Working
    reply.Off -> insights_feed.Off
    reply.NoRoute -> insights_feed.NoRoute
    reply.Consent -> insights_feed.Consent
    reply.Budget -> insights_feed.Budget
    reply.Limit -> insights_feed.Limit
    reply.Failed -> insights_feed.Failed
    reply.TooLarge -> insights_feed.TooLarge
    reply.NotRead -> insights_feed.NotRead
  }
}

/// Every status the encoder can send.
pub fn statuses() -> List(reply.Status) {
  [
    reply.Current,
    reply.Behind,
    reply.Working,
    reply.Off,
    reply.NoRoute,
    reply.Consent,
    reply.Budget,
    reply.Limit,
    reply.Failed,
    reply.TooLarge,
    reply.NotRead,
  ]
}

/// The group a page reads for a group.
pub fn group(group: card.Group) -> insights_feed.Group {
  case group {
    card.WaitingOnYou -> insights_feed.InWaiting
    card.WhereItStands -> insights_feed.InWhere
    card.ResultsAndCaveats -> insights_feed.InResults
    card.AgentChoices -> insights_feed.InChoices
    card.CorrectionsAndChanges -> insights_feed.InChanges
    card.FromMessages(..) -> insights_feed.InPeople
    card.CountedByLoom -> insights_feed.InCounted
  }
}

/// The source a page reads for a card.
pub fn source(one: card.Card) -> insights_feed.Source {
  case one {
    card.Dated(content: card.LineCard(..), ..) -> insights_feed.FromBrief
    card.Dated(content: card.OpenCard(..), ..) -> insights_feed.FromFact
    card.Dated(content: card.WaitingCard(..), ..) -> insights_feed.FromQuote
    card.Dated(content: card.ClaimCard(..), ..) -> insights_feed.FromClaim
    card.Dated(content: card.AnswerCard(..), ..) -> insights_feed.FromAnswer
    card.Dated(content: card.GapCard(..), ..) -> insights_feed.FromGap
    card.Tally(..) -> insights_feed.FromHarness
  }
}

/// The id a card has, written out: the key of its reference.
pub fn id_of(one: card.Card) -> String {
  card.ref_key(card.ref(one))
}
