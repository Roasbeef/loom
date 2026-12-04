//// Validation of an extraction answer against the part it was made from.
////
//// Code checks what code can check: that the cited records exist, that the
//// quote is in the cited record, who sent a message, and that no
//// model-written text says what a person decided. Nothing that fails a check
//// is stored, and every refusal is counted by reason (`drops`). The model
//// never sets a fact's basis or a claim's principal. Code reads both from the
//// records.
////
//// ## Flow
////
//// `extract` → `valid_fact` / `valid_claim` → `cited` / `person_message`
////
//// 1. `extract` validates each fact and claim of an answer, numbering the
////    accepted ones from the numbers the caller gives.
//// 2. `valid_fact` checks kind, length, citations, quote and links, then sets
////    the basis, then applies the person-decision check.
//// 3. `valid_claim` requires a person's message and a quote inside the part
////    that person sent, and checks the accepted proposal against the nearest
////    agent message before it.
////
//// ## What a match proves
////
//// A quote that matches proves the record exists and holds those words. It
//// does not prove the fact is right, or that the person wrote the words
//// themselves: a pasted announcement under a person's account matches too.
//// So every claim keeps its quote beside it.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import session_view/insight
import session_view/insight/answer.{type ClaimItem, type FactItem}
import session_view/insight/drops.{type Drops, Drops}
import session_view/insight/fact.{type Claim, type Fact}
import session_view/insight/mask
import session_view/insight/render.{type Part, type Rendered}
import session_view/insight/words

/// What the caller knows about the session when it validates an answer.
pub type Context {
  Context(
    /// The number the first accepted fact takes.
    next_fact: Int,
    /// The number the first accepted claim takes.
    next_claim: Int,
    /// The numbers of the facts the request showed. A link may point only
    /// to one of these.
    shown: Set(Int),
    /// Names of the people in the session, for the person-decision check.
    names: List(String),
  )
}

/// What validation accepted, and what it left out.
pub type Validated {
  Validated(facts: List(Fact), claims: List(Claim), drops: Drops)
}

/// Validates an extraction answer against its part. A part adds at most
/// `insight.part_facts_most` facts and `insight.part_claims_most` claims: the
/// first items that pass are kept, and each later item is counted in
/// `over_part_cap` without being read.
///
/// ## Examples
///
/// ```gleam
/// let none = answer.Extract([], [], 0)
/// let context = validate.Context(1, 1, set.new(), [])
/// let part = render.Part(0, [], 0, render.Trailing)
/// assert validate.extract(none, part, context).facts == []
/// ```
pub fn extract(
  given: answer.Extract,
  part: Part,
  context: Context,
) -> Validated {
  let names = list.append(context.names, names_in(part))
  let context = Context(..context, names:)
  let start = Validated([], [], Drops(..drops.none, malformed: given.malformed))

  // A part adds at most 60 facts and 30 claims. Items are read in the order the
  // model wrote them and the first ones that pass are kept. Once the part is
  // full the rest are counted and not read, so the cap also bounds the work.
  let after_facts =
    list.fold(given.facts, start, fn(done, item) {
      case list.length(done.facts) >= insight.part_facts_most {
        True -> over_part_cap(done)
        False -> add_fact(done, item, part, context)
      }
    })
  let after_claims =
    list.fold(given.claims, after_facts, fn(done, item) {
      case list.length(done.claims) >= insight.part_claims_most {
        True -> over_part_cap(done)
        False -> add_claim(done, item, part, context)
      }
    })

  Validated(
    list.reverse(after_claims.facts),
    list.reverse(after_claims.claims),
    after_claims.drops,
  )
}

/// The result with one more item counted as past the part's cap.
fn over_part_cap(done: Validated) -> Validated {
  Validated(
    ..done,
    drops: drops.merge(done.drops, Drops(..drops.none, over_part_cap: 1)),
  )
}

/// The display names and the principal ids of the people whose messages are in
/// the part. Both are strong person words in the check.
fn names_in(part: Part) -> List(String) {
  list.flat_map(part.records, fn(one) {
    case one.label {
      render.Person(name:, principal:) -> [name, principal]
      _ -> []
    }
  })
}

// ---------------------------------------------------------------------------
// Facts
// ---------------------------------------------------------------------------

// The outcome of validating one item: accepted with its repairs counted, or
// refused for a reason.
type Verdict(a) {
  Accepted(a, Drops)
  Refused(Drops)
}

/// Validates one fact item and adds it to the result.
fn add_fact(
  done: Validated,
  item: FactItem,
  part: Part,
  context: Context,
) -> Validated {
  let number = context.next_fact + list.length(done.facts)

  // A refused fact adds only its counts.
  case valid_fact(item, number, part, context) {
    Accepted(one, counted) ->
      Validated(
        [one, ..done.facts],
        done.claims,
        drops.merge(done.drops, counted),
      )
    Refused(counted) ->
      Validated(done.facts, done.claims, drops.merge(done.drops, counted))
  }
}

/// Checks one fact, in the order the design lists: kind, words, citations,
/// quote, links, basis, then the person-decision check.
fn valid_fact(
  item: FactItem,
  number: Int,
  part: Part,
  context: Context,
) -> Verdict(Fact) {
  case fact.kind_of_word(item.kind), words_ok(item) {
    Error(Nil), _ -> Refused(Drops(..drops.none, bad_kind: 1))
    _, Error(reason) -> Refused(reason)
    Ok(kind), Ok(Nil) ->
      case cited(item.cites, item.quote, part.records) {
        Error(reason) -> Refused(reason)
        Ok(#(records, repaired)) ->
          settle_fact(item, number, kind, records, repaired, context)
      }
  }
}

/// Checks the length of a fact's words and quote.
fn words_ok(item: FactItem) -> Result(Nil, Drops) {
  let why = option.unwrap(item.why, "")
  let text = string.trim(item.text)

  // The character limits count graphemes and the byte limits count bytes, and
  // either one makes a text too long.
  let over =
    string.length(text) > insight.fact_chars
    || string.length(why) > insight.fact_chars
    || string.length(item.quote) > insight.quote_chars
    || insight.bytes(text) > insight.fact_bytes
    || insight.bytes(why) > insight.fact_bytes
    || insight.bytes(item.quote) > insight.quote_bytes

  // A fact must have words, and its words, reason and quote must fit.
  case text, over {
    "", _ -> Error(Drops(..drops.none, empty_text: 1))
    _, True -> Error(Drops(..drops.none, too_long: 1))
    _, False -> Ok(Nil)
  }
}

/// Builds the fact once its citation holds: links, basis, and the check that
/// no model text says what a person decided.
fn settle_fact(
  item: FactItem,
  number: Int,
  kind: fact.Kind,
  records: List(Rendered),
  repaired: Int,
  context: Context,
) -> Verdict(Fact) {
  let #(links, bad_links) = links_of(item.links, number, context)
  let says = fact.Says(string.trim(item.text), item.why)
  let one =
    fact.Fact(
      n: number,
      kind:,
      says:,
      basis: basis_of(records, item.quote),
      cites: list.map(records, fn(found) { found.id }),
      quote: item.quote,
      links:,
      at: latest(records),
    )
  let counted =
    Drops(..drops.none, links_dropped: bad_links, repaired: repaired)
  let spoken = string.join([item.text, option.unwrap(item.why, "")], " ")

  // The person-decision check covers the text and the reason, and trips on
  // either. A blocker or caveat is kept by its quote, because dropping it
  // would hide an open problem. Any other kind belongs in a claim.
  case
    words.decides_for_person(spoken, context.names),
    fact.must_stay_visible(kind)
  {
    False, _ -> Accepted(one, counted)
    True, True ->
      Accepted(
        fact.Fact(..one, says: fact.Withheld(author_of(records, item.quote))),
        Drops(..counted, withheld: 1),
      )
    True, False -> Refused(Drops(..counted, person_decision: 1))
  }
}

/// The links of a fact that point to a fact the request showed and to an
/// earlier number, and how many were left out.
fn links_of(
  items: List(answer.LinkItem),
  number: Int,
  context: Context,
) -> #(List(fact.Link), Int) {
  let read =
    list.map(items, fn(item) {
      case fact.rel_of_word(item.rel), fact_number(item.to) {
        Ok(rel), Ok(to) ->
          case set.contains(context.shown, to) && to < number {
            True -> Ok(fact.Link(rel, to))
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    })

  // The same link twice says nothing more, and a fact keeps at most
  // `insight.links_most` of them, so the cell has a worst case. What is left
  // out is counted with the links that pointed nowhere.
  let kept =
    list.filter_map(read, fn(one) { one })
    |> list.unique
    |> list.take(insight.links_most)

  #(kept, list.length(items) - list.length(kept))
}

/// The number in a fact id such as `f12`.
///
/// ## Examples
///
/// ```gleam
/// assert validate.fact_number("f12") == Ok(12)
/// ```
///
/// ```gleam
/// assert validate.fact_number("r12") == Error(Nil)
/// ```
pub fn fact_number(id: String) -> Result(Int, Nil) {
  case id {
    "f" <> digits -> int.parse(digits)
    _ -> Error(Nil)
  }
}

/// The records a fact cites, after the quote is checked. A quote that is in
/// none of the cited records, but in exactly one other record of the part, adds
/// that record to the citation, and the count of repairs is one. The citation
/// is at most four records.
///
/// ## Examples
///
/// ```gleam
/// // validate.cited(["r9"], "a quote that r9 does not hold", records)
/// //   == Error(drops.Drops(..drops.none, no_cite: 1))
/// ```
pub fn cited(
  ids: List(String),
  quote: String,
  records: List(Rendered),
) -> Result(#(List(Rendered), Int), Drops) {
  let named =
    ids
    |> list.unique
    |> list.filter_map(fn(id) { list.find(records, fn(one) { one.rid == id }) })
    |> list.take(insight.cites_most)

  // A fact must cite a record of the part and quote enough words to prove it.
  case named, quote_length_ok(quote, insight.quote_least_chars) {
    [], _ -> Error(Drops(..drops.none, no_cite: 1))
    _, False -> Error(Drops(..drops.none, quote_short: 1))
    _, True ->
      case list.any(named, fn(one) { words.contains_quote(one.text, quote) }) {
        True -> Ok(#(named, 0))
        False -> repair(named, quote, records)
      }
  }
}

/// Whether a quote has at least `least` characters once normalized.
fn quote_length_ok(quote: String, least: Int) -> Bool {
  string.length(words.normalize(quote)) >= least
}

/// Looks for the quote in the other records of the part. Exactly one match is
/// added to the citation. None, or several, is a quote that matched nothing.
fn repair(
  named: List(Rendered),
  quote: String,
  records: List(Rendered),
) -> Result(#(List(Rendered), Int), Drops) {
  case list.filter(records, fn(one) { words.contains_quote(one.text, quote) }) {
    [only] ->
      Ok(#(list.append(list.take(named, insight.cites_most - 1), [only]), 1))
    _ -> Error(Drops(..drops.none, quote_unmatched: 1))
  }
}

/// A fact is supported by a result when a cited tool result that is not a
/// sub-agent's report, notes or a person's answer holds the quote. Anything
/// else is a claim, whatever the model said.
fn basis_of(records: List(Rendered), quote: String) -> fact.Basis {
  let shows =
    list.any(records, fn(one) {
      case one.label {
        render.ToolResult(tool:, ..) ->
          evidence_tool(tool) && words.contains_quote(one.text, quote)
        _ -> False
      }
    })

  // A cited tool result that holds the quote makes the fact a result.
  case shows {
    True -> fact.FromResult
    False -> fact.FromClaim
  }
}

/// The built-in tools whose result counts as evidence for a fact. The list is
/// short on purpose, and every other name is a claim.
///
/// A tool is here only when the harness itself produces its output and that
/// output cannot carry an agent's or a peer's words:
///
/// - `bash`: the command's own output and exit status. A command can print a
///   file an agent wrote, so the quote is still checked, and this is a limit.
/// - `grep`: matching lines from files, as `bash` can print them.
/// - `fs_read`: file contents. An agent can have written the file, so this has
///   the same limit as `bash`.
/// - `fs_edit` and `fs_write`: the harness's own account of an edit or write.
/// - `job_poll`: a background command's state and retained output, as `bash`. `job_kill` and `job_send` act on a job and are not its output, so they are left out.
/// - `working_directory`: the harness's own report of a directory.
///
/// Left out on purpose: `code_mode` and its `cap` calls, because a program can
/// return any text, including an agent's words; `agent_*` and `ask`, which
/// carry other agents' or a person's words; `blob`; and every extension and
/// MCP tool. The stored result carries only the tool's name and not where the
/// tool came from. `client/contributions.registry` refuses, at boot, an
/// extension tool that takes the name of an active built-in, so a name here
/// means the built-in, except where an operator has deactivated that built-in
/// and an extension took the name. The record cannot tell those apart, and
/// that residual case is accepted.
///
/// ## Examples
///
/// ```gleam
/// assert list.contains(validate.evidence_tools(), "bash")
/// assert !list.contains(validate.evidence_tools(), "code_mode")
/// ```
pub fn evidence_tools() -> List(String) {
  [
    "bash",
    "grep",
    "fs_read",
    "fs_edit",
    "fs_write",
    "job_poll",
    "working_directory",
  ]
}

/// Whether a tool's result can be evidence for a fact.
fn evidence_tool(tool: String) -> Bool {
  list.contains(evidence_tools(), tool)
}

/// Who wrote the record that holds the quote, for a fact that keeps only its
/// quote. The words a record's author wrote (`claimable`) are searched first,
/// so a quote that is in both a person's message and the material attached to
/// it is the person's. A quote found only in the rendered text of a person's
/// message came from an attachment. Any other record falls back to its label.
fn author_of(records: List(Rendered), quote: String) -> fact.Author {
  // The author's own words decide first, then the rest of what was rendered.
  case
    list.find(records, fn(one) { words.contains_quote(one.claimable, quote) })
  {
    Ok(one) -> author_of_label(one.label)
    Error(Nil) ->
      case
        list.find(records, fn(one) { words.contains_quote(one.text, quote) })
      {
        Ok(one) -> author_of_rendered(one.label)
        Error(Nil) ->
          case records {
            [first, ..] -> author_of_label(first.label)
            [] -> fact.ByOther("An unknown record says")
          }
      }
  }
}

/// Who wrote a quote as far as one cited record shows, with no byte limit
/// applied: the record's own author, except that words found in its rendered
/// text and not in what its author wrote are read as attached material when the
/// record is a person's message. `copy.shared_author` compares these across
/// every record a fact cites, and applies the limits afterwards.
///
/// ## Examples
///
/// ```gleam
/// // validate.quoted_author(attached_only, quote) == fact.ByAttachment
/// ```
pub fn quoted_author(one: Rendered, quote: String) -> fact.Author {
  case
    words.contains_quote(one.claimable, quote),
    words.contains_quote(one.text, quote)
  {
    False, True -> rendered_author(one.label)
    True, True | True, False | False, False -> label_author(one.label)
  }
}

/// The author of words found only in a record's rendered text and not in what
/// its author wrote, held to the byte limits of a stored author.
fn author_of_rendered(label: render.Label) -> fact.Author {
  fact.bounded(rendered_author(label))
}

/// The words for who wrote a record, from its label, held to the byte limits of
/// a stored author.
fn author_of_label(label: render.Label) -> fact.Author {
  fact.bounded(label_author(label))
}

/// Whose words are in a record's rendered text but not in what its author
/// wrote: a person's message carried them as attached material, and any other
/// record is its own author.
fn rendered_author(label: render.Label) -> fact.Author {
  case label {
    render.Person(..) -> fact.ByAttachment
    other -> label_author(other)
  }
}

/// The author a record's label names, with no byte limit applied.
fn label_author(label: render.Label) -> fact.Author {
  case label {
    render.Person(name:, principal:) -> fact.ByPerson(name, principal)
    render.Agent -> fact.ByAgent
    render.SubagentReport | render.AgentNotes -> fact.BySubagent
    render.ToolResult(tool:, ..) -> fact.ByTool(tool)
    other -> fact.ByOther(render.label_words(other) <> " wrote")
  }
}

/// The time of the newest cited record.
fn latest(records: List(Rendered)) -> Int {
  list.fold(records, 0, fn(newest, one) { int.max(newest, one.ts) })
}

// ---------------------------------------------------------------------------
// Claims
// ---------------------------------------------------------------------------

/// Validates one claim item and adds it to the result.
fn add_claim(
  done: Validated,
  item: ClaimItem,
  part: Part,
  context: Context,
) -> Validated {
  let number = context.next_claim + list.length(done.claims)

  // A refused claim adds only its counts.
  case valid_claim(item, number, part) {
    Accepted(one, counted) ->
      Validated(
        done.facts,
        [one, ..done.claims],
        drops.merge(done.drops, counted),
      )
    Refused(counted) ->
      Validated(done.facts, done.claims, drops.merge(done.drops, counted))
  }
}

/// Checks one claim. Its message must be a person's, its quote must be inside
/// the part that person sent, and an `accepts` quote must be in the nearest
/// agent message before it.
fn valid_claim(item: ClaimItem, number: Int, part: Part) -> Verdict(Claim) {
  case fact.act_of_word(item.act), claim_words_ok(item) {
    Error(Nil), _ -> Refused(Drops(..drops.none, bad_act: 1))
    _, Error(reason) -> Refused(reason)
    Ok(act), Ok(Nil) ->
      case list.find(part.records, fn(one) { one.rid == item.message }) {
        Error(Nil) -> Refused(Drops(..drops.none, no_cite: 1))
        Ok(message) -> claim_from(item, number, act, message, part)
      }
  }
}

/// Checks the length of a claim's words.
fn claim_words_ok(item: ClaimItem) -> Result(Nil, Drops) {
  // A quote that holds the clip marker spans a cut, so part of it was never
  // typed by anyone.
  use <- bool.guard(
    string.contains(item.quote, render.clip_marker)
      || string.contains(item.quote, mask.omitted_marker_start),
    Error(Drops(..drops.none, quote_unmatched: 1)),
  )

  // A claim needs words, and its words and quote must fit their limits.
  case string.trim(item.text) {
    "" -> Error(Drops(..drops.none, empty_text: 1))
    text ->
      case
        string.length(text) > insight.claim_chars
        || string.length(item.quote) > insight.quote_chars
        || insight.bytes(text) > insight.quote_bytes
        || insight.bytes(item.quote) > insight.quote_bytes
      {
        True -> Error(Drops(..drops.none, too_long: 1))
        False -> Ok(Nil)
      }
  }
}

/// Finds the person's message that holds the quote, then checks `accepts`.
fn claim_from(
  item: ClaimItem,
  number: Int,
  act: fact.Act,
  message: Rendered,
  part: Part,
) -> Verdict(Claim) {
  case person_message(message, item.quote, part) {
    Error(reason) -> Refused(reason)
    Ok(#(found, name, principal, repaired)) ->
      case accepts_of(item.accepts, found), person_fits(name, principal) {
        Error(reason), _ -> Refused(reason)
        _, False -> Refused(Drops(..drops.none, too_long: 1))
        Ok(accepts), True ->
          Accepted(
            fact.Claim(
              n: number,
              act:,
              text: string.trim(item.text),
              principal:,
              name:,
              message: found.id,
              quote: item.quote,
              accepts:,
              at: found.ts,
            ),
            Drops(..drops.none, repaired: repaired),
          )
      }
  }
}

/// Whether a person's name and principal fit what a claim cell stores. A name
/// is cut to fit where it is drawn, and a principal over the limit is never
/// known, so this refuses only a value that could not come from the daemon.
fn person_fits(name: String, principal: String) -> Bool {
  insight.bytes(name) <= insight.name_bytes
  && insight.bytes(principal) <= insight.principal_bytes
}

/// The person's message whose sent part holds the quote, with the person's
/// name and principal. The cited message is tried first. When it does not hold
/// the quote, exactly one other message of the same principal that does may
/// stand in for it.
fn person_message(
  message: Rendered,
  quote: String,
  part: Part,
) -> Result(#(Rendered, String, String, Int), Drops) {
  // Only a person's message can hold a claim. The person's name and principal
  // travel with the message, so no later step has to read the label again.
  case message.label {
    render.Person(name:, principal:) ->
      case words.contains_quote(message.claimable, quote) {
        True -> long_enough(message, name, principal, quote, 0)
        False ->
          case holder(quote, part, principal) {
            Ok(#(only, only_name)) ->
              long_enough(only, only_name, principal, quote, 1)
            Error(reason) -> Error(reason)
          }
      }
    _ -> Error(Drops(..drops.none, not_a_person: 1))
  }
}

/// Checks the quote against the minimum length for the message that holds it:
/// 8 characters, or the whole of a shorter message. The minimum is read from
/// the holder, because a repaired claim rests on the holder's words.
fn long_enough(
  holder: Rendered,
  name: String,
  principal: String,
  quote: String,
  repaired: Int,
) -> Result(#(Rendered, String, String, Int), Drops) {
  let least =
    int.min(
      insight.quote_least_chars,
      string.length(words.normalize(holder.claimable)),
    )

  // A quote shorter than the message allows is too short to prove anything.
  case quote_length_ok(quote, int.max(least, 1)) {
    True -> Ok(#(holder, name, principal, repaired))
    False -> Error(Drops(..drops.none, quote_short: 1))
  }
}

/// The only message of the part, from the same principal as the cited one,
/// that holds a quote. Another person's message never stands in, because that
/// would credit one person with another's words.
fn holder(
  quote: String,
  part: Part,
  principal: String,
) -> Result(#(Rendered, String), Drops) {
  let holders =
    list.filter_map(part.records, fn(one) {
      case one.label {
        render.Person(name:, principal: who) if who == principal ->
          case words.contains_quote(one.claimable, quote) {
            True -> Ok(#(one, name))
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })

  // Exactly one holder is a repair. None or several is no match.
  case holders {
    [only] -> Ok(only)
    _ -> Error(Drops(..drops.none, quote_unmatched: 1))
  }
}

/// Checks an `accepts` quote against the nearest agent message before the
/// person's, which the renderer attached. The model does not choose which
/// record that is.
fn accepts_of(
  quote: Option(String),
  message: Rendered,
) -> Result(Option(fact.Accepts), Drops) {
  // A claim that accepted nothing has nothing to check.
  case quote {
    None -> Ok(None)
    Some(words_quoted) -> {
      // A quote past the byte limit is too long, whatever it matches.
      use <- bool.guard(
        insight.bytes(words_quoted) > insight.quote_bytes,
        Error(Drops(..drops.none, too_long: 1)),
      )

      // The quote must be in the agent message the renderer attached.
      case message.before {
        Some(render.Proposal(id:, text:)) ->
          case
            words.contains_quote(text, words_quoted)
            && string.length(words_quoted) <= insight.quote_chars
            && quote_length_ok(
              words_quoted,
              int.min(
                insight.quote_least_chars,
                string.length(words.normalize(text)),
              ),
            )
          {
            True -> Ok(Some(fact.Accepts(id, words_quoted)))
            False -> Error(Drops(..drops.none, accepts_unmatched: 1))
          }
        None -> Error(Drops(..drops.none, accepts_unmatched: 1))
      }
    }
  }
}
