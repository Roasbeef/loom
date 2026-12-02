//// Fitting a session's cards into a reply of limited size.
////
//// The feed asks for the cards of up to eight sessions in one reply, so a
//// session's row has a byte limit. This module takes finished cards, a way to
//// measure them and the limits, and says exactly which cards were delivered
//// and which were left out. It knows no wire format: the caller passes
//// `Measure`, which answers "how many encoded bytes" for a string and for a
//// card, so no JSON enters this package.
////
//// ## The order of leaving cards out
////
//// When the cards do not fit, cards leave in this order, and within each
//// class the oldest first (note 6):
////
//// 1. cards from before the mark, and counts, which have no position and
////    leave before any card that has one;
//// 2. newer cards, and every card when the reader has no mark;
//// 3. open problems and gaps of any age;
//// 4. "May be waiting on you", last.
////
//// Ties in position leave in drawing order. Cards leave one at a time until
//// the rest fit, so the delivered cards are exactly the ones that were not
//// named.
////
//// ## A card is never dropped for its own size
////
//// Before any card leaves, each of its texts is clipped to `text_bytes`
//// encoded bytes, and the card names which texts were cut. A card has at most
//// three texts, so its size is bounded and a limit that holds one such card
//// always delivers it. A limit too small for any card delivers none, and every
//// card is then counted as left out: this module never delivers a card that
//// does not fit.
////
//// The clip covers the texts that are long: a line, a quote, a proposal, a
//// question and an answer. It does not cover the ids and names (a principal's
//// id, a drawn name, an ask's id, an entry id). The size of a card therefore
//// rests on those being short, which slice 1 and the daemon's rules for a
//// principal's id (at most 128 bytes) and a name keep true. A card that a large
//// name made too big for the whole row is left out and counted, like any other,
//// so nothing is hidden.
////
//// ## What this module does not decide
////
//// `mark_to`, the point a reader's press may cover, belongs to the protocol
//// change. This module gives it the facts it needs and no more: the cards that
//// were left out, with their ages and positions (`Fitted.left_out`), and
//// `new_left_out`. It does not look at the mark itself.
////
//// ## Flow
////
//// `fit` → `clip_card` → `removal` → `omitted`
////
//// 1. `fit` clips each card's texts and measures the card.
//// 2. `removal` ranks the cards by the order above, and takes cards off the
////    front of that list until the total fits.
//// 3. `omitted` counts what was left out of each group.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/set.{type Set}
import gleam/string
import session_view/insight/card.{type Card, type Group, type Text}
import session_view/insight/fact
import session_view/insight/input

/// How a caller measures encoded size. Both functions must give a size that
/// does not shrink when more text is added.
pub type Measure {
  Measure(
    /// The encoded bytes of one string, as the caller would write it.
    text: fn(String) -> Int,
    /// The encoded bytes of one card, with every one of its texts.
    card: fn(Card) -> Int,
  )
}

/// The limits of one row.
pub type Limits {
  Limits(
    /// What all the cards of the row may take.
    row_bytes: Int,
    /// What one text of a card may take before it is clipped.
    text_bytes: Int,
  )
}

/// What was left out of one group.
pub type Omitted {
  Omitted(
    group: Group,
    /// How many cards.
    cards: Int,
    /// How many of those were open blockers or caveats.
    problems: Int,
    /// How many of those were gaps.
    gaps: Int,
  )
}

/// The result of fitting.
pub type Fitted {
  Fitted(
    /// The cards that fit, clipped, in drawing order.
    delivered: List(Card),
    /// The cards that did not, as they were before clipping, in drawing order.
    left_out: List(Card),
    /// What was left out of each group, in drawing order. A group with nothing
    /// left out is not listed.
    omitted: List(Omitted),
  )
}

/// A function that clips one text and says which it was.
type Clip =
  fn(String, Text) -> #(String, List(Text))

/// How early a card leaves: its class, its position and its place in the list.
type Rank {
  Rank(class: Int, seq: Int, index: Int)
}

/// The marker added to a clipped text.
const marker = "…"

/// Fits `cards`, which are in drawing order, into `limits`.
///
/// ## Examples
///
/// ```gleam
/// let measure = fit.Measure(string.byte_size, fn(_) { 10 })
/// let got = fit.fit([], measure, fit.Limits(100, 50))
/// assert got == fit.Fitted([], [], [])
/// ```
pub fn fit(cards: List(Card), measure: Measure, limits: Limits) -> Fitted {
  let clipped = list.map(cards, clip_card(_, measure, limits.text_bytes))
  let sizes = list.map(clipped, measure.card)
  let total = int.sum(sizes)

  // Nothing leaves when everything fits, and otherwise the cards that cover
  // the excess do.
  let removed = case total > limits.row_bytes {
    True -> removal(cards, sizes, total - limits.row_bytes)
    False -> set.new()
  }

  // Each card keeps its place and is told apart by whether it was removed.
  let split =
    list.index_map(list.zip(cards, clipped), fn(pair, index) {
      #(set.contains(removed, index), pair)
    })

  // A delivered card is the clipped one, and a left-out card is as it was.
  let delivered =
    list.filter_map(split, fn(one) {
      case one {
        #(False, #(_, shown)) -> Ok(shown)
        #(True, _) -> Error(Nil)
      }
    })

  let left_out =
    list.filter_map(split, fn(one) {
      case one {
        #(True, #(whole, _)) -> Ok(whole)
        #(False, _) -> Error(Nil)
      }
    })

  Fitted(delivered, left_out, omitted(left_out))
}

/// The indexes of the cards that leave, in the order of the module note, until
/// at least `excess` bytes have gone.
fn removal(cards: List(Card), sizes: List(Int), excess: Int) -> Set(Int) {
  let ranked =
    list.zip(cards, sizes)
    |> list.index_map(fn(pair, index) { #(rank(pair.0, index), pair.1) })
    |> list.sort(fn(a, b) { compare_ranks(a.0, b.0) })
  let #(gone, _) =
    list.fold_until(ranked, #(set.new(), excess), fn(state, next) {
      let #(gone, owed) = state

      // Nothing more leaves once the cards that left cover the excess.
      case owed > 0 {
        True ->
          list.Continue(#(set.insert(gone, { next.0 }.index), owed - next.1))
        False -> list.Stop(state)
      }
    })

  gone
}

/// The rank of a card.
fn rank(one: Card, index: Int) -> Rank {
  // A count has no position and leaves before any card that has one.
  let seq = case card.position(one) {
    Some(found) -> found.seq
    None -> -1
  }

  Rank(class_of(one), seq, index)
}

/// The class of a card: 0 before the mark or a count, 1 newer, 2 an open
/// problem or a gap, 3 waiting on the reader.
fn class_of(one: Card) -> Int {
  case one {
    card.Tally(..) -> 0
    card.Dated(content: card.WaitingCard(..), ..) -> 3
    card.Dated(age:, ..) ->
      case card.pressing(one), age {
        card.OpenProblem, _ | card.UnreadStretch, _ -> 2
        card.Calm, card.Before -> 0
        card.Calm, card.New | card.Calm, card.Unmarked -> 1
      }
  }
}

/// Compares two ranks: class, then oldest first, then drawing order.
fn compare_ranks(a: Rank, b: Rank) -> order.Order {
  int.compare(a.class, b.class)
  |> order.lazy_break_tie(fn() { int.compare(a.seq, b.seq) })
  |> order.lazy_break_tie(fn() { int.compare(a.index, b.index) })
}

/// What was left out of each group. The cards are in drawing order, so the
/// cards of a group are next to each other.
fn omitted(left_out: List(Card)) -> List(Omitted) {
  list.fold(left_out, [], fn(found, one) {
    let here = card.group(one)

    // An open blocker or caveat is a problem.
    let problems = case card.pressing(one) {
      card.OpenProblem -> 1
      card.UnreadStretch | card.Calm -> 0
    }

    // A gap is counted on its own, since it is not a problem.
    let gaps = case card.pressing(one) {
      card.UnreadStretch -> 1
      card.OpenProblem | card.Calm -> 0
    }

    // A card of the same group as the last one joins its count.
    case found {
      [Omitted(group:, cards:, problems: p, gaps: g), ..rest] if group == here -> [
        Omitted(here, cards + 1, p + problems, g + gaps),
        ..rest
      ]

      // The first card of a group starts its count.
      [_, ..] | [] -> [Omitted(here, 1, problems, gaps), ..found]
    }
  })
  |> list.reverse
}

/// The cards that were left out and were new. The protocol change decides what
/// they mean for a reader's mark.
///
/// ## Examples
///
/// ```gleam
/// assert fit.new_left_out(fit.Fitted([], [], [])) == []
/// ```
pub fn new_left_out(fitted: Fitted) -> List(Card) {
  list.filter(fitted.left_out, card.is_new)
}

/// A card with each of its texts clipped to `limit` encoded bytes.
///
/// ## Examples
///
/// ```gleam
/// let measure = fit.Measure(string.byte_size, fn(_) { 1 })
/// let count = card.Tally(card.Count(card.FailedResponses, 1))
/// assert fit.clip_card(count, measure, 4) == count
/// ```
pub fn clip_card(one: Card, measure: Measure, limit: Int) -> Card {
  let clip = fn(text, which) { clip_text(text, which, measure, limit) }

  // Each kind of card names its own texts. A count and a gap have none.
  case one {
    card.Tally(..) -> one
    card.Dated(content: card.GapCard(..), ..) -> one
    card.Dated(position:, age:, content:, ..) -> {
      let #(content, clipped) = clip_content(content, clip)

      card.Dated(position, age, content, clipped)
    }
  }
}

/// A text clipped to `limit` encoded bytes, or nothing when it already fits.
/// A cut text ends in the marker `fit` adds, and is the longest prefix of whole
/// graphemes that fits with it. A record that a reply quotes uses this, since it
/// is not part of a card.
///
/// ## Examples
///
/// ```gleam
/// let measure = fit.Measure(string.byte_size, fn(_) { 1 })
/// assert fit.clip_words("short", measure, 10) == None
/// ```
pub fn clip_words(
  text: String,
  measure: Measure,
  limit: Int,
) -> Option(String) {
  case clip_text(text, card.LineText, measure, limit) {
    #(_, []) -> None
    #(shown, [_, ..]) -> Some(shown)
  }
}

/// Clips the texts of a card's content.
fn clip_content(
  content: card.Content,
  clip: Clip,
) -> #(card.Content, List(Text)) {
  // Each content names its own texts, in the order a card draws them.
  case content {
    card.LineCard(text:, ..) -> {
      let #(shown, cut) = clip(text, card.LineText)

      #(card.LineCard(..content, text: shown), cut)
    }
    card.OpenCard(text:, why:, quote:, ..) -> {
      let #(shown, cut) = clip(text, card.OpenText)
      let #(why_shown, why_cut) = clip_option(why, card.OpenWhy, clip)
      let #(quote_shown, quote_cut) = clip(quote, card.QuoteText)

      #(
        card.OpenCard(
          ..content,
          text: shown,
          why: why_shown,
          quote: quote_shown,
        ),
        list.flatten([cut, why_cut, quote_cut]),
      )
    }
    card.WaitingCard(quote:, ..) -> {
      let #(shown, cut) = clip(quote, card.QuoteText)

      #(card.WaitingCard(..content, quote: shown), cut)
    }
    card.ClaimCard(claim:, ..) -> {
      let #(text, text_cut) = clip(claim.text, card.ClaimText)
      let #(quote, quote_cut) = clip(claim.quote, card.QuoteText)
      let #(accepts, accepts_cut) = clip_accepts(claim.accepts, clip)

      #(
        card.ClaimCard(
          ..content,
          claim: fact.Claim(..claim, text:, quote:, accepts:),
        ),
        list.flatten([text_cut, quote_cut, accepts_cut]),
      )
    }
    card.AnswerCard(answer:, ..) -> {
      let #(question, question_cut) = clip(answer.question, card.QuestionText)
      let #(given, given_cut) = clip(answer.answer, card.AnswerText)

      #(
        card.AnswerCard(
          ..content,
          answer: input.Answer(..answer, question:, answer: given),
        ),
        list.append(question_cut, given_cut),
      )
    }
    card.GapCard(..) -> #(content, [])
  }
}

/// Clips a text that may be absent.
fn clip_option(
  text: Option(String),
  which: Text,
  clip: Clip,
) -> #(Option(String), List(Text)) {
  // An absent text has nothing to clip.
  case text {
    Some(words) -> {
      let #(shown, cut) = clip(words, which)

      #(Some(shown), cut)
    }
    None -> #(None, [])
  }
}

/// Clips the quote of the proposal a claim accepts.
fn clip_accepts(
  accepts: Option(fact.Accepts),
  clip: Clip,
) -> #(Option(fact.Accepts), List(Text)) {
  // A claim that accepts nothing has no proposal to clip.
  case accepts {
    Some(found) -> {
      let #(shown, cut) = clip(found.quote, card.ProposalText)

      #(Some(fact.Accepts(..found, quote: shown)), cut)
    }
    None -> #(None, [])
  }
}

/// Clips one text to `limit` encoded bytes, with a marker when it was cut, and
/// names it when it was. The longest prefix of whole graphemes that fits is
/// found by halving, so the work is the length of the text times its logarithm.
/// When not even the marker fits, nothing is left of the text.
fn clip_text(
  text: String,
  which: Text,
  measure: Measure,
  limit: Int,
) -> #(String, List(Text)) {
  let size = measure.text

  // A text that already fits is left as it is.
  case size(text) <= limit {
    True -> #(text, [])
    False -> {
      let graphemes = string.to_graphemes(text)
      let fits = fn(count) {
        size(string.concat(list.take(graphemes, count)) <> marker) <= limit
      }

      // Even the marker alone may not fit, and then nothing of the text stays.
      case fits(0) {
        False -> #("", [which])
        True -> {
          let count = longest(fits, 0, list.length(graphemes))

          #(string.concat(list.take(graphemes, count)) <> marker, [which])
        }
      }
    }
  }
}

/// The largest count between `low` (known to fit) and `high` (known not to)
/// that fits.
fn longest(fits: fn(Int) -> Bool, low: Int, high: Int) -> Int {
  // The answer is found when the two ends are next to each other.
  case high - low > 1 {
    False -> low
    True -> {
      let middle = low + { high - low } / 2

      // A middle that fits moves the lower end up, and one that does not moves
      // the upper end down.
      case fits(middle) {
        True -> longest(fits, middle, high)
        False -> longest(fits, low, middle)
      }
    }
  }
}
