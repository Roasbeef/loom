//// The stored records of insights: facts, and claims about people.
////
//// A fact is never edited. A change is a later fact with a link to the
//// earlier one, and code works out the current state from the links
//// (`state`). A claim says one thing that one person asked for, chose,
//// approved, limited, ruled out or corrected, and it names the message and
//// quotes the person's own words. These types hold what validation accepted.
//// What a model returned is a different type (`answer`), so a value that was
//// never checked cannot be stored by accident.
////
//// ## Who builds and reads these
////
//// `Fact` and `Claim` are built only by `validate`, are read by `state`,
//// `brief` and `prompt`, and are written and read by `codec`.

import gleam/option.{type Option}
import session_view/insight

/// What a fact is about.
pub type Kind {
  /// A choice the agent made.
  Decision

  /// Something finished with a lasting result.
  Milestone

  /// Something that stopped the work.
  Blocker

  /// A finding, a surprise, or a claim that was corrected or withdrawn.
  Event

  /// A partial state, or what a measurement does and does not show.
  Progress

  /// A limit a person must know before relying on a result: something not
  /// tested, weak evidence, an accepted risk, an unexplained failure, or a
  /// question left for a person.
  Caveat
}

/// How a fact is supported. Code sets this and the model does not.
pub type Basis {
  /// A tool result, other than a sub-agent's report or notes, shows it.
  FromResult

  /// An agent or sub-agent says it.
  FromClaim
}

/// How a later fact changes an earlier one.
pub type Rel {
  /// A blocker, caveat or piece of progress is settled.
  Resolves

  /// A newer decision or state takes its place.
  Replaces

  /// The earlier fact turned out to be wrong.
  Corrects
}

/// A link from a fact to an earlier fact, by its number.
pub type Link {
  Link(rel: Rel, to: Int)
}

/// Who wrote the record that a withheld fact quotes.
pub type Author {
  /// The agent's own response.
  ByAgent

  /// A person, by the display name that was rendered and the principal that
  /// wrote it. The principal lets a daemon that moved the session in tell
  /// whether it knows the person before it draws the name.
  ByPerson(name: String, principal: String)

  /// A sub-agent's report or notes.
  BySubagent

  /// A tool result.
  ByTool(tool: String)

  /// Material that came attached to a person's message, such as a file the
  /// editor included. The person did not write it.
  ByAttachment

  /// Any other label, in words.
  ByOther(words: String)
}

/// The words of a fact. They are the model's, and a fact that says what a
/// person decided keeps only its quote.
pub type Says {
  /// Model-written text, at most 320 characters, and the reason when a record
  /// states one.
  Says(text: String, why: Option(String))

  /// The text and reason were not kept because they said what a person
  /// decided. The quote and the author of its record stand in their place.
  Withheld(author: Author)
}

/// One fact. It never changes after it is stored.
pub type Fact {
  Fact(
    /// The fact's number, from 1. Its cell is `insight/fact/<n>`, zero-padded.
    n: Int,
    kind: Kind,
    says: Says,
    basis: Basis,
    /// One to four entry ids of the records it cites.
    cites: List(String),
    /// Words copied from one cited record, at most 160 characters.
    quote: String,
    /// Links to earlier facts. They point to numbers below `n`.
    links: List(Link),
    /// The time of the newest cited record, in Unix milliseconds.
    at: Int,
  )
}

/// What a person did, as a claim states it.
pub type Act {
  Asked
  Chose
  Approved
  Limited
  RuledOut
  Corrected
}

/// The agent proposal a claim says the person accepted.
pub type Accepts {
  Accepts(
    /// The entry id of the nearest agent message before the person's.
    entry: String,
    /// Words copied from that message.
    quote: String,
  )
}

/// One claim about a person.
pub type Claim {
  Claim(
    /// The claim's number, from 1. Its cell is `insight/claim/<n>`.
    n: Int,
    act: Act,
    /// What the person did, in at most 160 characters. It is a model's words,
    /// and the quote is the evidence.
    text: String,
    /// The stored principal that sent the message.
    principal: String,
    /// The display name that was rendered.
    name: String,
    /// The entry id of the message.
    message: String,
    /// Words copied from the part of the message the person sent.
    quote: String,
    accepts: Option(Accepts),
    /// The message's time, in Unix milliseconds.
    at: Int,
  )
}

/// A fact kind's stored word.
///
/// ## Examples
///
/// ```gleam
/// assert fact.kind_word(fact.Blocker) == "blocker"
/// ```
pub fn kind_word(kind: Kind) -> String {
  case kind {
    Decision -> "decision"
    Milestone -> "milestone"
    Blocker -> "blocker"
    Event -> "event"
    Progress -> "progress"
    Caveat -> "caveat"
  }
}

/// The kind a word names.
///
/// ## Examples
///
/// ```gleam
/// assert fact.kind_of_word("caveat") == Ok(fact.Caveat)
/// ```
///
/// ```gleam
/// assert fact.kind_of_word("Caveat") == Error(Nil)
/// ```
pub fn kind_of_word(word: String) -> Result(Kind, Nil) {
  case word {
    "decision" -> Ok(Decision)
    "milestone" -> Ok(Milestone)
    "blocker" -> Ok(Blocker)
    "event" -> Ok(Event)
    "progress" -> Ok(Progress)
    "caveat" -> Ok(Caveat)
    _ -> Error(Nil)
  }
}

/// A link's stored word.
pub fn rel_word(rel: Rel) -> String {
  case rel {
    Resolves -> "resolves"
    Replaces -> "replaces"
    Corrects -> "corrects"
  }
}

/// The link a word names.
///
/// ## Examples
///
/// ```gleam
/// assert fact.rel_of_word("replaces") == Ok(fact.Replaces)
/// ```
pub fn rel_of_word(word: String) -> Result(Rel, Nil) {
  case word {
    "resolves" -> Ok(Resolves)
    "replaces" -> Ok(Replaces)
    "corrects" -> Ok(Corrects)
    _ -> Error(Nil)
  }
}

/// A claim's act word.
pub fn act_word(act: Act) -> String {
  case act {
    Asked -> "asked"
    Chose -> "chose"
    Approved -> "approved"
    Limited -> "limited"
    RuledOut -> "ruled_out"
    Corrected -> "corrected"
  }
}

/// The act a word names.
///
/// ## Examples
///
/// ```gleam
/// assert fact.act_of_word("ruled_out") == Ok(fact.RuledOut)
/// ```
pub fn act_of_word(word: String) -> Result(Act, Nil) {
  case word {
    "asked" -> Ok(Asked)
    "chose" -> Ok(Chose)
    "approved" -> Ok(Approved)
    "limited" -> Ok(Limited)
    "ruled_out" -> Ok(RuledOut)
    "corrected" -> Ok(Corrected)
    _ -> Error(Nil)
  }
}

/// Whether a kind is one that must never be hidden while it is open.
///
/// ## Examples
///
/// ```gleam
/// assert fact.must_stay_visible(fact.Blocker)
/// ```
///
/// ```gleam
/// assert !fact.must_stay_visible(fact.Milestone)
/// ```
pub fn must_stay_visible(kind: Kind) -> Bool {
  case kind {
    Blocker | Caveat -> True
    Decision | Milestone | Event | Progress -> False
  }
}

/// An author whose stored words fit their byte limits (`insight.name_bytes`,
/// `insight.principal_bytes`, `insight.label_bytes`), so a withheld fact's cell
/// has a worst case. An author over a limit is named by what is left of it,
/// which says only the kind of source.
///
/// ## Examples
///
/// ```gleam
/// assert fact.bounded(fact.ByAgent) == fact.ByAgent
/// ```
pub fn bounded(author: Author) -> Author {
  case author {
    ByPerson(name:, principal:) ->
      case
        insight.bytes(name) <= insight.name_bytes
        && insight.bytes(principal) <= insight.principal_bytes
      {
        True -> author
        False -> ByOther("A person wrote")
      }
    ByTool(tool:) ->
      case insight.bytes(tool) <= insight.label_bytes {
        True -> author
        False -> ByOther("A tool result says")
      }
    ByOther(words:) ->
      case insight.bytes(words) <= insight.label_bytes {
        True -> author
        False -> ByOther("Another source says")
      }
    ByAgent | BySubagent | ByAttachment -> author
  }
}

/// How a quote is introduced when its author was a person this daemon does not
/// hold, so their stored name is not drawn.
pub const unknown_sender_words =
  "A message from a sender this daemon does not know says"

/// How a quote's author is introduced in a row that shows only the quote.
///
/// ## Examples
///
/// ```gleam
/// assert fact.author_words(fact.ByAgent) == "The agent wrote"
/// ```
pub fn author_words(author: Author) -> String {
  case author {
    ByAgent -> "The agent wrote"
    ByPerson(name:, ..) -> name <> " wrote"
    BySubagent -> "A sub-agent wrote"
    ByTool(tool:) -> "The " <> tool <> " result says"
    ByAttachment -> "Material attached to a message says"
    ByOther(words:) -> words
  }
}
