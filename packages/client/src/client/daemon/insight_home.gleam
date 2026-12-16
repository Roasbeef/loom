//// The Insights capability of a home page: what one load reads, what each
//// session needs from the reader, and how a mark leaves the page
//// (protocol-change/135, section 7, and the addendum of protocol-change/051 on
//// the Insights pane).
////
//// The page (`web_view/insights_pane`) asks for four things and knows nothing
//// of the daemon. This module answers them from two records of functions: the
//// daemon's own, which `server` builds over the Insights door for one
//// credential, and the page's, which the socket builds over its standing and
//// its own session list. Neither record is read at construction, so every
//// request checks the page and the credential again.
////
//// ## Flow
////
//// `capability` → `load` → `known_of` / `needs_of` → `heads_of` → `rows_of`;
//// `capability` → `save` / `catch_up`
////
//// 1. `capability` gives the page its four closures, each of which runs in a
////    task of the caller's and answers through the page's own function.
//// 2. `load` reads the sessions the page lists, what each needs, their heads,
////    and then as many rows as the read allowance has places left for.
//// 3. `needs_of` says what a session needs, and says "not checked" whenever the
////    daemon cannot say it whole.
//// 4. `heads_of` and `rows_of` spend one read for each request. A session whose
////    cards were wanted and not read is listed as failed, so the page never
////    says that cards are loading when nothing will load them. The page absorbs
////    a refusal: `insights_pane.heard` puts back what it last read for a
////    session this load did not read, so only a session never read stays
////    failed or without a head.
//// 5. `save` and `catch_up` take a place from the page's own allowance of marks
////    before they ask the door.
////
//// ## Sources and deletion
////
//// `insights.source` is read through the page's closure for each card the
//// reader opens, once (`source_of`). It takes one read of the credential's
//// allowance like the heads and the cards, and any role that holds the session
//// may read it. A refusal is delivered as its words (`source_words`), which the
//// card says in place of its records.
////
//// `insights.delete` is the owner's. It is pressed through the same switcher as
//// the turn-on and turn-off, so only a page that was handed the switch can send
//// it, and the door checks the owner again. Each refusal has its words
//// (`delete_words`).

import client/daemon/attention_door.{type Refusal}
import client/daemon/insight_allowance
import client/daemon/insight_door
import client/daemon/protocol
import client/insight_recipient
import core/json.{type JsonValue}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import web_view/attention_feed
import web_view/insights_feed as feed
import web_view/insights_host as host
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/saved_attention.{type Saved}
import web_view/session_brief
import web_view/sessions.{type Entry}
import web_view/view/insights_view

/// The most sessions one heads request names.
const heads_batch = protocol.insight_heads_limit

/// The most sessions one cards request names.
const rows_batch = protocol.insight_cards_limit

/// The most heads requests one load makes, which leaves at least one place of
/// the window for a cards request.
const heads_requests_most = 11

/// What the daemon answers for one home page's credential. Every function
/// authenticates the credential and reads authority from the registry when it
/// runs.
pub type Daemon {
  Daemon(
    /// What running sessions are doing, with the count of pending approvals of
    /// each, from the activity read. A session that did not answer has no entry.
    doing: fn(List(String)) -> List(#(String, sessions.Report, Int)),
    /// `sessions.insight_heads` for at most 24 sessions. It takes one read.
    heads: fn(List(String)) -> Result(JsonValue, Refusal),
    /// `sessions.insight_cards` for at most 8 sessions. It takes one read.
    cards: fn(List(String)) -> Result(JsonValue, Refusal),
    /// Takes one of the page's places for marks.
    place: fn() -> Result(Nil, Refusal),
    /// `insights.source` for one session's card. It takes one read.
    source: fn(String, String) -> Result(JsonValue, Refusal),
    /// `insights.mark`.
    mark: fn(String, String, protocol.InsightMarkKind, protocol.InsightView) ->
      Result(JsonValue, Refusal),
    /// `insights.caught_up` for at most 24 sessions.
    caught_up: fn(List(protocol.InsightCaughtUpMark)) ->
      Result(JsonValue, Refusal),
    /// `insights.switch` for one session, which only the owner may press. It
    /// refuses a credential that is not the session's owner.
    switch: fn(String, protocol.InsightSwitchChange) ->
      Result(JsonValue, insight_door.SwitchRefusal),
    /// `insights.delete` for one session, which only the owner may press. It
    /// refuses a credential that is not the session's owner.
    erase: fn(String) -> Result(JsonValue, insight_door.SwitchRefusal),
  )
}

/// What the page reads about itself, through its socket.
pub type Page {
  Page(
    /// `Ok` while the page is open and its credential still authenticates as
    /// the principal it was admitted for.
    standing: fn() -> Result(Nil, Nil),
    /// The sessions the page's credential holds, as the home lists them.
    sessions: fn() -> Result(List(Entry), Nil),
    /// What running sessions need, from the attention read.
    attention: fn(List(String)) -> List(#(String, attention_feed.Row)),
    /// The summary rows of sessions that are not running.
    saved: fn(List(String)) -> List(Saved),
  )
}

/// The capability a home page is handed. `spawn` runs one piece of work away
/// from the page's own runtime, so no closure makes the page wait. A load that
/// cannot be made at all, for a page that has ended or a list that was not
/// read, delivers nothing.
///
/// ## Examples
///
/// ```gleam
/// // insight_home.capability(daemon, page, spawn)
/// ```
pub fn capability(
  daemon: Daemon,
  page: Page,
  spawn: fn(fn() -> Nil) -> Nil,
) -> insights_pane.Insights {
  // The page and the inbox ask for the same load, each through its own closure.
  let reading = fn(deliver) {
    spawn(fn() {
      case load(daemon, page) {
        Ok(context) -> deliver(context)
        Error(Nil) -> Nil
      }
    })
  }

  insights_pane.Insights(
    read: reading,
    inbox: reading,
    source: fn(key, deliver) {
      spawn(fn() { deliver(source_of(daemon, page, key)) })
    },
    mark: fn(change, deliver) {
      spawn(fn() { deliver(save(daemon, page, change)) })
    },
    caught_up: fn(marks, deliver) {
      spawn(fn() { deliver(catch_up(daemon, page, marks)) })
    },
  )
}

/// One load of the page: every listed session with what it needs, the heads, and
/// the rows that fit in what the read allowance has left, taken in the order the
/// page draws the sessions.
///
/// ## Examples
///
/// ```gleam
/// // insight_home.load(daemon, page)
/// ```
pub fn load(daemon: Daemon, page: Page) -> Result(rule.Context, Nil) {
  use Nil <- result.try(page.standing())
  use entries <- result.try(page.sessions())
  let ids = list.map(entries, fn(entry) { entry.id })
  let batches =
    list.sized_chunk(ids, heads_batch) |> list.take(heads_requests_most)
  use heads <- result.map(heads_of(daemon, batches))

  let unread =
    rule.Context(
      sessions: list.map(entries, known_of),
      needs: needs_of(daemon, page, entries),
      heads: heads,
      rows: [],
      failed: [],
    )

  rows_of(
    daemon,
    unread,
    insight_allowance.reads_per_window - list.length(batches),
  )
}

/// One session as the page lists it.
fn known_of(entry: Entry) -> rule.Known {
  rule.Known(
    session: entry.id,
    name: session_brief.untrusted(sessions.label(entry)),
    workspace: session_brief.untrusted(sessions.place_of(entry)),
  )
}

/// The heads of each batch. A request that was refused, or a reply that does not
/// read, gives no head, and its sessions are drawn as not read. When there was
/// something to read and every request failed, nothing was read at all and the
/// answer is `Error(Nil)`: delivering an empty read would draw a session that is
/// already on as not read, and offer to turn it on.
fn heads_of(
  daemon: Daemon,
  batches: List(List(String)),
) -> Result(List(feed.Head), Nil) {
  let reads =
    list.map(batches, fn(batch) {
      daemon.heads(batch)
      |> result.replace_error(Nil)
      |> result.try(feed.decode_heads)
    })

  // With batches to read and none read, nothing arrived; otherwise the heads that
  // did arrive are the read, and a batch that failed adds none.
  case batches, list.any(reads, result.is_ok) {
    [_, ..], False -> Error(Nil)
    _, _ ->
      Ok(
        list.flat_map(reads, fn(read) {
          result.map(read, fn(h) { h.heads }) |> result.unwrap([])
        }),
      )
  }
}

/// The context with its rows. The sessions whose cards the page would wait for
/// are asked for in the page's own order, at most `places` requests. One that was
/// left over, refused or unreadable is listed as failed.
fn rows_of(daemon: Daemon, unread: rule.Context, places: Int) -> rule.Context {
  let wanted =
    rule.plan(unread).cards
    |> list.filter(fn(session) { session.reading == rule.Loading })
    |> list.map(fn(session) { session.known.session })
  let batches = list.sized_chunk(wanted, rows_batch)
  let left = list.flatten(list.drop(batches, places))

  list.take(batches, places)
  |> list.fold(rule.Context(..unread, failed: left), fn(context, batch) {
    let read =
      daemon.cards(batch)
      |> result.replace_error(Nil)
      |> result.try(feed.decode_rows)

    // A batch that was read adds its rows, and any other is failed whole.
    case read {
      Ok(rows) ->
        rule.Context(..context, rows: list.append(context.rows, rows.rows))
      Error(Nil) ->
        rule.Context(..context, failed: list.append(context.failed, batch))
    }
  })
}

/// What each listed session needs. A running session is asked what it is doing
/// and what it needs, and any other is read from its saved summary. The reads
/// keep to their own bounds, so a session past them is drawn as not checked.
fn needs_of(
  daemon: Daemon,
  page: Page,
  entries: List(Entry),
) -> List(rule.Needs) {
  let #(live, stopped) =
    list.partition(entries, fn(entry) { entry.residency == sessions.Live })
  let running = list.map(live, fn(entry) { entry.id })

  let doing =
    daemon.doing(running)
    |> list.map(fn(found) { #(found.0, #(found.1, found.2)) })
    |> dict.from_list
  let attention = dict.from_list(page.attention(running))
  let summaries =
    page.saved(list.map(stopped, fn(entry) { entry.id }))
    |> list.map(fn(row) { #(row.session_id, row) })
    |> dict.from_list

  list.append(
    list.map(live, fn(entry) { running_needs(entry.id, doing, attention) }),
    list.map(stopped, fn(entry) { saved_needs(entry.id, summaries) }),
  )
}

/// What a running session needs. The asks and the stuck strands are the
/// attention row's, and the approvals are the activity row's count. It is
/// checked only when both reads answered and the row holds every ask it counted.
fn running_needs(
  session: String,
  doing: Dict(String, #(sessions.Report, Int)),
  attention: Dict(String, attention_feed.Row),
) -> rule.Needs {
  let report = option.from_result(dict.get(doing, session))
  let row = option.from_result(dict.get(attention, session))
  let #(run, run_at) = run_of(option.map(report, fn(found) { found.0 }))

  // Without an attention row there is no ask and no stuck strand to draw.
  let #(asks, stuck, whole) = case row {
    Some(row) -> #(
      list.map(row.asks.items, ask_of),
      row.stuck.count,
      row.asks.count <= list.length(row.asks.items),
    )
    None -> #([], 0, False)
  }

  rule.Needs(
    session:,
    run:,
    run_at:,
    check: case report, whole {
      Some(_), True -> rule.Checked
      Some(_), False | None, _ -> rule.NotChecked
    },
    asks:,
    approvals: option.map(report, fn(found) { found.1 }) |> option.unwrap(0),
    stuck:,
  )
}

/// What a running session is doing, and since when for an idle one. A session
/// that did not answer is running: a process holds it.
fn run_of(report: Option(sessions.Report)) -> #(rule.Run, Option(Int)) {
  case report {
    None -> #(rule.Running, None)
    Some(found) ->
      case found.activity {
        sessions.Working | sessions.NeedsYou -> #(rule.Running, None)
        sessions.Failed -> #(rule.Stopped, None)
        sessions.Idle -> #(rule.Idle, found.last_message_at)
      }
  }
}

/// An open ask as the page draws it. The row carries no options.
fn ask_of(ask: attention_feed.Ask) -> rule.Ask {
  rule.Ask(
    id: ask.id,
    at: ask.created_at,
    head: session_brief.untrusted(ask.head),
    options: [],
    recommended: None,
  )
}

/// What a session that is not running needs. Its summary counts open asks and
/// says nothing of them, so a session with one is not checked.
fn saved_needs(session: String, summaries: Dict(String, Saved)) -> rule.Needs {
  let unchecked =
    rule.Needs(
      session:,
      run: rule.Saved,
      run_at: None,
      check: rule.NotChecked,
      asks: [],
      approvals: 0,
      stuck: 0,
    )

  // A session with no summary was never checked.
  case dict.get(summaries, session) {
    Error(Nil) -> unchecked
    Ok(row) ->
      rule.Needs(
        ..unchecked,
        approvals: row.pending_approvals,
        check: case row.open_asks {
          0 -> rule.Checked
          _ -> rule.NotChecked
        },
      )
  }
}

/// The records one card cites, or the words the card says instead. A page that
/// has ended or whose credential no longer authenticates is told so, and a reply
/// that is not the records of the card that was asked for is a read that failed.
///
/// ## Examples
///
/// ```gleam
/// // insight_home.source_of(daemon, page, rule.CardKey("0198...", "f41"))
/// ```
pub fn source_of(
  daemon: Daemon,
  page: Page,
  key: rule.CardKey,
) -> Result(feed.Sources, String) {
  use Nil <- result.try(
    page.standing()
    |> result.map_error(fn(_) { source_words("unauthorized") }),
  )
  use reply <- result.try(
    daemon.source(key.session, key.card)
    |> result.map_error(fn(refusal) { source_words(refusal.code) }),
  )

  // Only the records of the card that was asked for are its sources.
  case feed.decode_sources(reply) {
    Ok(sources) if sources.session == key.session && sources.id == key.card ->
      Ok(sources)
    Ok(_) | Error(Nil) -> Error(source_words("unreadable"))
  }
}

/// What a card says when its records could not be read, for each refusal code of
/// `insights.source`. Each is fixed text, so none carries a session's words.
///
/// ## Examples
///
/// ```gleam
/// assert insight_home.source_words("not_resident")
///   == "This session is not running, so its sources cannot be read."
/// ```
pub fn source_words(code: String) -> String {
  case code {
    "not_resident" ->
      "This session is not running, so its sources cannot be read."
    "not_found" -> "This line's sources are no longer on the session's branch."
    "unavailable" ->
      "Sources cannot be read right now. Open the card again shortly."
    "unauthorized" -> "This page can no longer read sources."
    _ -> "The sources could not be read."
  }
}

/// Stores or clears one card's mark for the page.
///
/// ## Examples
///
/// ```gleam
/// // insight_home.save(daemon, page, change) == insights_host.Refused
/// ```
pub fn save(
  daemon: Daemon,
  page: Page,
  change: insights_view.MarkChange,
) -> host.Reply {
  let stored = {
    use Nil <- result.try(page.standing())
    use view <- result.try(protocol.insight_view_token(change.view))
    use Nil <- result.try(daemon.place() |> result.replace_error(Nil))

    daemon.mark(change.session, change.card, kind_of(change.mark), view)
    |> result.replace_error(Nil)
  }

  // The page draws the mark it sent, so a stored reply carries no mark back.
  case stored {
    Ok(_) -> host.Stored(None)
    Error(Nil) -> host.Refused
  }
}

/// The request word of a mark the page pressed.
fn kind_of(mark: Option(feed.LineMark)) -> protocol.InsightMarkKind {
  case mark {
    None -> protocol.MarkClear
    Some(feed.Useful) -> protocol.MarkUseful
    Some(feed.Noise) -> protocol.MarkNoise
    Some(feed.Wrong) -> protocol.MarkWrong
  }
}

/// Marks every offered session caught up, in requests of at most 24, for one of
/// the page's places. A session the catalogue skips is not a failure: the page
/// reads again and draws what is stored.
///
/// ## Examples
///
/// ```gleam
/// // insight_home.catch_up(daemon, page, marks) == Ok(Nil)
/// ```
pub fn catch_up(
  daemon: Daemon,
  page: Page,
  marks: List(rule.Marking),
) -> Result(Nil, Nil) {
  use Nil <- result.try(page.standing())
  use wanted <- result.try(list.try_map(marks, requested))
  use Nil <- result.try(daemon.place() |> result.replace_error(Nil))

  list.sized_chunk(wanted, heads_batch)
  |> list.try_each(fn(batch) {
    daemon.caught_up(batch) |> result.replace_error(Nil)
  })
}

/// One offered session as the door takes it, with its view token read.
fn requested(
  marking: rule.Marking,
) -> Result(protocol.InsightCaughtUpMark, Nil) {
  use view <- result.map(protocol.insight_view_token(marking.view))

  protocol.InsightCaughtUpMark(
    session: marking.session,
    mark_to: protocol.InsightMarkTo(
      seq: marking.mark_to.seq,
      brief: marking.mark_to.brief,
      at: marking.mark_to.at,
    ),
    view:,
  )
}

/// The owner's switch for one session: the closure a session page's tab calls to
/// read the recipient, to turn insights on for the one it approved, and to turn
/// them off. It is for the owner's page alone; the daemon checks the owner again
/// when the press arrives, and a page whose credential no longer authenticates
/// is refused.
///
/// Reading the recipient is `insights.switch` `on` with a recipient the route can
/// never have. 135 says the refusal for a recipient that is not the current one
/// carries the current recipient and its sentence ("No read of a session's
/// recipient is served yet"), so the refusal is the read, and nothing is stored.
///
/// ## Examples
///
/// ```gleam
/// // insight_home.switcher(daemon, page, "0198...", spawn)
/// ```
pub fn switcher(
  daemon: Daemon,
  page: Page,
  session: String,
  spawn: fn(fn() -> Nil) -> Nil,
) -> fn(insights_pane.Switch, fn(insights_pane.Switched) -> Nil) -> Nil {
  fn(change, deliver) {
    spawn(fn() { deliver(switched(daemon, page, session, change)) })
  }
}

/// One switch press and how it ended.
fn switched(
  daemon: Daemon,
  page: Page,
  session: String,
  change: insights_pane.Switch,
) -> insights_pane.Switched {
  case page.standing(), change {
    Error(Nil), _ ->
      insights_pane.Declined("This page can no longer switch insights.")
    Ok(Nil), insights_pane.Delete -> erased(daemon.erase(session))
    Ok(Nil), _ ->
      case wire_change(change) {
        Error(words) -> insights_pane.Declined(words)
        Ok(wire) -> answered(change, daemon.switch(session, wire))
      }
  }
}

/// What the daemon's answer to a deletion means for the tab. A deletion that
/// took effect leaves insights off, and a refusal is said in its own words.
fn erased(
  answer: Result(JsonValue, insight_door.SwitchRefusal),
) -> insights_pane.Switched {
  case answer {
    Ok(_) -> insights_pane.Deleted
    Error(insight_door.SwitchRefusal(refusal:, ..)) ->
      insights_pane.Declined(delete_words(refusal.code))
  }
}

/// What the tab says when `insights.delete` is refused, for each refusal code
/// of 135. Each is fixed text. A `busy` or `conflict` stored nothing, and an
/// `unavailable` removed the cells already, so pressing again finishes it.
///
/// ## Examples
///
/// ```gleam
/// assert insight_home.delete_words("forbidden")
///   == "Only the owner can delete insights."
/// ```
pub fn delete_words(code: String) -> String {
  case code {
    "busy" ->
      "The insights could not be read or written just now, so nothing was deleted. Try again shortly."
    "conflict" ->
      "The session moved or changed while the insights were being deleted, so nothing was deleted. Try again."
    "unavailable" ->
      "The insights were removed, but the saved copy could not be replaced. Press delete again to finish."
    "not_resident" -> "Open the session first, then delete its insights."
    "forbidden" -> "Only the owner can delete insights."
    "not_found" -> "This session is not held here, so nothing was deleted."
    "stale_epoch" -> "This page is out of date. Reload it and try again."
    _ -> "Insights could not be deleted."
  }
}

/// The request a press becomes. An approval that is not a recipient the daemon
/// could have sent is refused here, before it leaves the page's side.
fn wire_change(
  change: insights_pane.Switch,
) -> Result(protocol.InsightSwitchChange, String) {
  case change {
    insights_pane.ReadRecipient -> Ok(protocol.SwitchOn(unlike_any_route))
    insights_pane.TurnOff -> Ok(protocol.SwitchOff)

    // A deletion is not a switch: `switched` sends it to `erased` and never here.
    insights_pane.Delete -> Error("Insights could not be switched.")
    insights_pane.TurnOn(recipient:) ->
      insight_recipient.of_json(recipient)
      |> result.map(protocol.SwitchOn)
      |> result.replace_error("The recipient could not be read. Ask again.")
  }
}

/// A recipient no summarize route has: its host is reserved by RFC 2606 and never
/// resolves, so the daemon always answers with the current one.
const unlike_any_route =
  insight_recipient.Recipient(
    dialect: insight_recipient.OpenAi,
    scheme: "https",
    host: "recipient-probe.invalid",
    port: 443,
    path: "/v1",
    key_name: Some("LOOM_RECIPIENT_PROBE"),
    profile: None,
  )

/// What the daemon's answer to a press means for the tab.
fn answered(
  change: insights_pane.Switch,
  answer: Result(JsonValue, insight_door.SwitchRefusal),
) -> insights_pane.Switched {
  case answer, change {
    Ok(_), insights_pane.TurnOff -> insights_pane.SwitchedOff
    Ok(_), insights_pane.TurnOn(_) -> insights_pane.SwitchedOn
    Ok(_), insights_pane.ReadRecipient | Ok(_), insights_pane.Delete ->
      insights_pane.Declined("Insights could not be switched.")
    Error(insight_door.SwitchRefusal(refusal:, detail:)), _ ->
      refused(refusal, detail)
  }
}

/// A conflict that carries no recipient. Only the door's no-route refusal is the
/// missing route; a session that moved away and a route too long to record are
/// said in their own words, because turning on cannot be retried for either.
fn conflicted(message: String) -> insights_pane.Switched {
  case message {
    words if words == insight_door.no_route_words ->
      insights_pane.NoSummarizeRoute
    words if words == insight_door.moved_away_words ->
      insights_pane.Declined(
        "This session has moved to another daemon. Switch insights there.",
      )
    _ ->
      insights_pane.Declined(
        "The route is too long to record, so insights cannot be turned on.",
      )
  }
}

/// A refusal in the tab's words. A conflict that carries the current recipient
/// is the approval; one that does not is the missing route, or a state the
/// daemon names.
fn refused(
  refusal: Refusal,
  detail: List(#(String, JsonValue)),
) -> insights_pane.Switched {
  case
    refusal.code,
    list.key_find(detail, "recipient"),
    list.key_find(detail, "words")
  {
    "conflict", Ok(recipient), Ok(json.String(words)) ->
      insights_pane.Approval(recipient:, words:)
    "conflict", _, _ -> conflicted(refusal.words)
    "not_resident", _, _ ->
      insights_pane.Declined("Open the session first, then try again.")
    "forbidden", _, _ ->
      insights_pane.Declined("Only the owner can switch insights.")
    "busy", _, _ ->
      insights_pane.Declined(
        "Insights are being deleted or written. Try again shortly.",
      )
    "unavailable", _, _ ->
      insights_pane.Declined("Insights cannot run for this session now.")
    _, _, _ -> insights_pane.Declined("Insights could not be switched.")
  }
}
