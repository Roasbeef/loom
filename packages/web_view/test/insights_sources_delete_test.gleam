//// What the session tab does with `insights.source` and `insights.delete`
//// (protocol-change/135, section 7, and the addendum of protocol-change/051 on
//// the session's Insights tab): a card's records are read once for each time it
//// is opened and a refusal is said in place, and the owner's deletion asks for a
//// confirmation before it sends anything. The decisions are the pane's and are
//// table-tested without a daemon; the last two tests run the same presses through
//// the page component, for an owner's page and for one that is not.

import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import lustre/element
import page_fixture
import web_view/component
import web_view/insights_feed as feed
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

const gateway = rule.CardKey("s-gateway", "f60")

// The sample's gateway session alone, as its own page has it.
fn gateway_only() -> rule.Context {
  let all = fixture.context()
  let mine = fn(session: String) { session == "s-gateway" }

  rule.Context(
    sessions: list.filter(all.sessions, fn(known) { mine(known.session) }),
    needs: list.filter(all.needs, fn(needs) { mine(needs.session) }),
    heads: list.filter(all.heads, fn(head) { mine(head.session) }),
    rows: list.filter(all.rows, fn(row) { mine(row.session) }),
    failed: [],
  )
}

// A pane that has heard the gateway session, for the owner or for anyone else.
fn heard(owner: Bool) -> insights_pane.Pane {
  let pane = case owner {
    True -> insights_pane.owned(insights_pane.open(1_795_530_000_000))
    False -> insights_pane.open(1_795_530_000_000)
  }
  let #(pane, _) = insights_pane.heard(pane, gateway_only(), 1_795_530_000_000)

  pane
}

fn opened(
  pane: insights_pane.Pane,
) -> #(insights_pane.Pane, List(insights_pane.Action)) {
  insights_pane.update(pane, insights.CardToggled(gateway), 0)
}

fn drawn(pane: insights_pane.Pane) -> String {
  element.to_string(insights_pane.tab_view(pane))
}

fn the_records() -> feed.Sources {
  let assert [sources, ..] =
    list.filter(fixture.sources(), fn(read) {
      read.session == gateway.session && read.id == gateway.card
    })
    as "the sample has the records of the gateway card"

  sources
}

// A card asks for its records when it opens, once, and says what arrived. The
// records are headed "Sources", and a card that stays open asks nothing more.
pub fn an_opened_card_reads_its_records_once_and_heads_them_test() {
  let #(open, first) = opened(heard(False))
  assert first == [insights_pane.ReadSource(gateway)]
  assert string.contains(drawn(open), "No sources are loaded.")

  let read = insights_pane.sourced(open, gateway, Ok(the_records()))
  let html = drawn(read)
  assert string.contains(html, "Sources")
  assert string.contains(html, "insights-record")

  // Another message of the page, with the card still open, asks for nothing.
  let #(_, again) = insights_pane.update(read, insights.NowToggled, 0)
  assert again == []
}

// A refusal is drawn in place of the records, kept while the card is open and
// forgotten when it closes, so that opening it again asks again, once.
pub fn a_refused_read_is_said_in_place_and_asked_again_on_reopening_test() {
  let words = "This session is not running, so its sources cannot be read."
  let #(open, _) = opened(heard(False))
  let refused = insights_pane.sourced(open, gateway, Error(words))
  let html = drawn(refused)
  assert string.contains(html, words)
  assert !string.contains(html, "No sources are loaded.")

  // While it stays open the refusal is not retried by a redraw.
  let #(still, none) = insights_pane.update(refused, insights.NowToggled, 0)
  assert none == []
  assert string.contains(drawn(still), words)

  // Closing it forgets the refusal, and opening it again asks again.
  let #(closed, _) =
    insights_pane.update(still, insights.CardToggled(gateway), 0)
  assert dict.size(closed.state.refused) == 0
  let #(_, again) =
    insights_pane.update(closed, insights.CardToggled(gateway), 0)
  assert again == [insights_pane.ReadSource(gateway)]
}

// Deleting asks twice. The menu opens the confirmation and sends nothing, only
// the confirmation's button sends, and the answer reads the tab again.
pub fn the_deletion_runs_in_the_order_the_owner_confirms_it_test() {
  let owner = heard(True)

  // A confirmation nobody asked for sends nothing.
  let #(same, nothing) =
    insights_pane.update(owner, insights.DeleteConfirmed, 0)
  assert same.control == insights.Resting
  assert nothing == []

  let #(asking, none) = insights_pane.update(owner, insights.DeleteAsked, 0)
  assert asking.control == insights.Confirming
  assert none == []

  let #(deleting, sent) =
    insights_pane.update(asking, insights.DeleteConfirmed, 0)
  assert deleting.control == insights.Deleting
  assert sent == [insights_pane.Switch(insights_pane.Delete)]

  // A second press while the daemon works sends nothing more.
  let #(_, twice) = insights_pane.update(deleting, insights.DeleteConfirmed, 0)
  assert twice == []

  let #(done, read) = insights_pane.switched(deleting, insights_pane.Deleted)
  assert done.control == insights.Resting
  assert read == [insights_pane.Read]
}

// A deletion that succeeds forgets the records read for the cards it removed, so
// a card that returns later is asked for again.
pub fn a_deleted_tab_forgets_what_it_read_test() {
  let #(open, _) = opened(heard(True))
  let read = insights_pane.sourced(open, gateway, Ok(the_records()))
  assert dict.size(read.sources) == 1

  let #(deleting, _) =
    insights_pane.update(
      insights_pane.Pane(..read, control: insights.Deleting),
      insights.DeleteCancelled,
      0,
    )
  assert deleting.control == insights.Deleting

  let #(done, _) =
    insights_pane.switched(
      insights_pane.Pane(..read, control: insights.Deleting),
      insights_pane.Deleted,
    )
  assert dict.size(done.sources) == 0
  assert done.state.open_card == None
  assert done.asked == insights_pane.open(0).asked
}

// A refusal keeps the owner at the confirmation's place with the daemon's words
// and a way to try again; cancelling goes back to rest.
pub fn a_refused_deletion_says_its_words_and_can_be_tried_again_test() {
  let owner = heard(True)
  let #(asking, _) = insights_pane.update(owner, insights.DeleteAsked, 0)
  let #(deleting, _) = insights_pane.update(asking, insights.DeleteConfirmed, 0)
  let words = "The insights could not be read or written just now."
  let #(stopped, none) =
    insights_pane.switched(deleting, insights_pane.Declined(words))
  assert stopped.control == insights.DeleteStopped(words)
  assert none == []

  let html = drawn(stopped)
  assert string.contains(html, words)
  assert string.contains(html, "Try again")

  let #(again, _) = insights_pane.update(stopped, insights.DeleteAsked, 0)
  assert again.control == insights.Confirming
  let #(dismissed, _) =
    insights_pane.update(stopped, insights.DeleteCancelled, 0)
  assert dismissed.control == insights.Resting
}

// A pane that is not the owner's moves nothing and asks nothing for any of the
// three presses, and a deletion answer reaches it as no change.
pub fn a_pane_that_is_not_the_owners_ignores_the_deletion_test() {
  let pane = heard(False)

  list.each(
    [insights.DeleteAsked, insights.DeleteConfirmed, insights.DeleteCancelled],
    fn(message) {
      let #(next, actions) = insights_pane.update(pane, message, 0)
      assert next.control == insights.Unowned
      assert actions == []
    },
  )

  let #(next, actions) = insights_pane.switched(pane, insights_pane.Deleted)
  assert next.control == insights.Unowned
  assert actions == []
}

// The confirmation says what is removed and what is not, and the menu offers the
// deletion only to the owner and only while nothing else is in progress.
pub fn the_confirmation_says_what_is_removed_and_the_menu_offers_it_test() {
  let owner = heard(True)
  let #(asking, _) = insights_pane.update(owner, insights.DeleteAsked, 0)
  let html = drawn(asking)
  assert string.contains(html, "Delete insights for this session?")
  assert string.contains(html, "the cards")
  assert string.contains(html, "the saved copy")
  assert string.contains(html, "every reader&#39;s marks")
  assert string.contains(html, "transcript is not changed")
  assert string.contains(html, "Delete insights</button>")

  assert string.contains(drawn(owner), "Delete insights…")
  assert !string.contains(drawn(owner), "Delete insights for this session?")
  assert !string.contains(drawn(heard(False)), "Delete insights")
  assert string.contains(
    drawn(insights_pane.Pane(..owner, control: insights.Deleting)),
    "Deleting.",
  )
}

// The owner's page sends the deletion only once it is confirmed, through the
// switch it was handed.
pub fn the_owners_page_sends_the_deletion_after_the_confirmation_test() {
  let asked = process.new_subject()
  let model =
    page(
      Some(fn(change, _) { process.send(asked, change) }),
      process.new_subject(),
    )

  let asking =
    page_fixture.run(model, component.update, [
      component.InsightsPressed(insights.DeleteAsked),
    ])
  assert process.receive(asked, 0) == Error(Nil)
  assert string.contains(
    element.to_string(component.view(asking)),
    "Delete insights for this session?",
  )

  let _ =
    page_fixture.run(asking, component.update, [
      component.InsightsPressed(insights.DeleteConfirmed),
    ])
  assert process.receive(asked, 0) == Ok(insights_pane.Delete)
  assert process.receive(asked, 0) == Error(Nil)
}

// An observer's page, which holds no switch, draws no deletion and sends none,
// and still reads a card's records through the same closure as any reader.
pub fn an_observers_page_reads_sources_and_never_deletes_test() {
  let sourced = process.new_subject()
  let model = page(None, sourced)
  assert !string.contains(
    element.to_string(component.view(model)),
    "Delete insights",
  )

  let pressed =
    page_fixture.run(model, component.update, [
      component.InsightsPressed(insights.DeleteAsked),
      component.InsightsPressed(insights.DeleteConfirmed),
      component.InsightsPressed(insights.CardToggled(gateway)),
    ])

  // The card's records were asked for exactly once, and nothing was deleted.
  assert process.receive(sourced, 0) == Ok(gateway)
  assert process.receive(sourced, 0) == Error(Nil)
  let html = element.to_string(component.view(pressed))
  assert !string.contains(html, "Delete insights for this session?")
  assert !string.contains(html, "Deleting.")

  let read =
    page_fixture.run(pressed, component.update, [
      component.InsightsSourced(gateway, Ok(the_records())),
    ])
  assert string.contains(element.to_string(component.view(read)), "Sources")
}

// The capability sends the card it is asked records for to `sourced`, and the
// owner's switch the changes it is handed.
fn page(
  switch: option.Option(
    fn(insights_pane.Switch, fn(insights_pane.Switched) -> Nil) -> Nil,
  ),
  sourced: Subject(rule.CardKey),
) -> component.Model(page_fixture.Wire) {
  let start = page_fixture.start()
  let held =
    insights_pane.Local(
      reads: insights_pane.Insights(
        read: fn(deliver) { deliver(gateway_only()) },
        inbox: fn(_) { Nil },
        source: fn(key, _) { process.send(sourced, key) },
        mark: fn(_, _) { Nil },
        caught_up: fn(_, _) { Nil },
      ),
      clock: fn() { 1_795_530_000_000 },
      switch:,
    )

  component.Start(
    ..start,
    transport: component.Transport(..start.transport, insights: Some(held)),
  )
  |> component.new
  |> page_fixture.run(component.update, [
    component.InsightsHeard(gateway_only()),
  ])
}

// A deletion also forgets the heads and rows the tab had read, so a follow-up
// read that delivers nothing never draws the deleted generation's cards again.
pub fn a_deleted_tab_draws_no_old_card_when_the_next_read_fails_test() {
  let #(open, _) = opened(heard(True))
  assert string.contains(drawn(open), "The retry path has only a scripted test")

  let #(done, read) =
    insights_pane.switched(
      insights_pane.Pane(..open, control: insights.Deleting),
      insights_pane.Deleted,
    )
  assert read == [insights_pane.Read]
  assert done.context.heads == []
  assert done.context.rows == []
  assert !string.contains(
    drawn(done),
    "The retry path has only a scripted test",
  )
}

// A reply is applied only for a card that was asked for. A refusal that arrives
// after its card closed is dropped and the card is asked again when it opens.
pub fn a_stale_source_reply_is_not_applied_test() {
  let words = "Sources cannot be read right now. Open the card again shortly."
  let pane = heard(False)

  // Nobody asked for this card, so neither reply changes the pane.
  let unasked = insights_pane.sourced(pane, gateway, Error(words))
  assert dict.size(unasked.state.refused) == 0
  let unread = insights_pane.sourced(pane, gateway, Ok(the_records()))
  assert dict.size(unread.sources) == 0

  // The card was opened, closed, and then its refusal arrived.
  let #(open, _) = opened(pane)
  let #(closed, _) =
    insights_pane.update(open, insights.CardToggled(gateway), 0)
  let late = insights_pane.sourced(closed, gateway, Error(words))
  assert dict.size(late.state.refused) == 0
  let #(_, again) = insights_pane.update(late, insights.CardToggled(gateway), 0)
  assert again == [insights_pane.ReadSource(gateway)]
}
