//// Counts of what validation left out, by reason.
////
//// A model's answer is never trusted whole, so some of it is dropped. A drop
//// that leaves no trace would make a bad model look like a quiet session.
//// Every reason is its own counter, so a person can see that a part lost
//// forty facts to missing quotes and not one to the person-decision check.
//// The same counters are used for an extract answer and for a brief, with
//// the reasons that do not apply left at zero.

/// How many items were dropped, or altered, for each reason.
pub type Drops {
  Drops(
    /// Items that were not objects of the expected shape.
    malformed: Int,
    /// Facts with a kind that is not one of the six.
    bad_kind: Int,
    /// Claims with an act that is not one of the six.
    bad_act: Int,
    /// Items with no text.
    empty_text: Int,
    /// Items whose text, reason or quote was over its limit, or whose stored
    /// cell would be over its size.
    too_long: Int,
    /// Items that cited no record of the part.
    no_cite: Int,
    /// A claim whose message is not a person's.
    not_a_person: Int,
    /// Items whose quote is too short to prove anything.
    quote_short: Int,
    /// Items whose quote was found in no cited record, or in more than one
    /// other record.
    quote_unmatched: Int,
    /// A claim whose `accepts` quote is not in the nearest agent message.
    accepts_unmatched: Int,
    /// Facts other than blockers and caveats that said what a person decided.
    person_decision: Int,
    /// Blockers and caveats kept with their words withheld for the same
    /// reason. These are kept, and are counted so a reader can see the check.
    withheld: Int,
    /// Links to a fact the request did not show, or to a later one.
    links_dropped: Int,
    /// Facts whose quote was found in another record, which was added to the
    /// citation. This is a repair and not a loss.
    repaired: Int,
    /// Brief lines that cited no fact.
    line_no_cite: Int,
    /// Brief lines that cited a fact that does not exist, is withheld or is
    /// off the lineage.
    line_unknown_fact: Int,
    /// Lines in "Open or untested" that cited no open fact.
    line_not_open: Int,
    /// Lines over the length limit, or holding a control character that JSON
    /// writes as six bytes (`insight.long_escapes`).
    line_too_long: Int,
    /// Lines that cited more than 12 facts.
    line_too_many_cites: Int,
    /// Lines cut to fit the line limit.
    line_cut: Int,
    /// Facts and claims past the most one part may add, which are not read.
    over_part_cap: Int,
  )
}

/// No drops.
pub const none =
  Drops(
    malformed: 0,
    bad_kind: 0,
    bad_act: 0,
    empty_text: 0,
    too_long: 0,
    no_cite: 0,
    not_a_person: 0,
    quote_short: 0,
    quote_unmatched: 0,
    accepts_unmatched: 0,
    person_decision: 0,
    withheld: 0,
    links_dropped: 0,
    repaired: 0,
    line_no_cite: 0,
    line_unknown_fact: 0,
    line_not_open: 0,
    line_too_long: 0,
    line_too_many_cites: 0,
    line_cut: 0,
    over_part_cap: 0,
  )

/// The sum of two counts, reason by reason.
///
/// ## Examples
///
/// ```gleam
/// let one = drops.Drops(..drops.none, bad_kind: 1)
/// assert drops.merge(one, one).bad_kind == 2
/// ```
pub fn merge(a: Drops, b: Drops) -> Drops {
  Drops(
    malformed: a.malformed + b.malformed,
    bad_kind: a.bad_kind + b.bad_kind,
    bad_act: a.bad_act + b.bad_act,
    empty_text: a.empty_text + b.empty_text,
    too_long: a.too_long + b.too_long,
    no_cite: a.no_cite + b.no_cite,
    not_a_person: a.not_a_person + b.not_a_person,
    quote_short: a.quote_short + b.quote_short,
    quote_unmatched: a.quote_unmatched + b.quote_unmatched,
    accepts_unmatched: a.accepts_unmatched + b.accepts_unmatched,
    person_decision: a.person_decision + b.person_decision,
    withheld: a.withheld + b.withheld,
    links_dropped: a.links_dropped + b.links_dropped,
    repaired: a.repaired + b.repaired,
    line_no_cite: a.line_no_cite + b.line_no_cite,
    line_unknown_fact: a.line_unknown_fact + b.line_unknown_fact,
    line_not_open: a.line_not_open + b.line_not_open,
    line_too_long: a.line_too_long + b.line_too_long,
    line_too_many_cites: a.line_too_many_cites + b.line_too_many_cites,
    line_cut: a.line_cut + b.line_cut,
    over_part_cap: a.over_part_cap + b.over_part_cap,
  )
}

/// How many whole items were lost. A withheld fact, a dropped link and a
/// repaired citation are not losses of an item.
///
/// ## Examples
///
/// ```gleam
/// assert drops.lost(drops.Drops(..drops.none, withheld: 3, bad_kind: 2)) == 2
/// ```
pub fn lost(counts: Drops) -> Int {
  counts.malformed
  + counts.bad_kind
  + counts.bad_act
  + counts.empty_text
  + counts.too_long
  + counts.no_cite
  + counts.not_a_person
  + counts.quote_short
  + counts.quote_unmatched
  + counts.accepts_unmatched
  + counts.person_decision
  + counts.line_no_cite
  + counts.line_unknown_fact
  + counts.line_not_open
  + counts.line_too_long
  + counts.line_too_many_cites
  + counts.line_cut
  + counts.over_part_cap
}
