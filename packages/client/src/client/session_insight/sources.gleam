//// The records behind one card of a resident session: the session's half of
//// `insights.source` (protocol-change/135, section 7).
////
//// ## Order
////
//// `read` → `survey.read` → `source.wanted` → `render.parts` → `source.sources`
////
//// 1. `read` reads the session's cells and asks, and builds the mask of this
////    moment from the secrets the daemon holds. Without a mask nothing is
////    shown, as nothing is sent.
//// 2. The primary branch is read whole, the same way a wake reads it, so a
////    principal this daemon does not hold is no person here either.
//// 3. The id is looked up among the stored facts, claims, answers and brief
////    lines (`session_view/insight/source`), and the records it names are
////    picked out of the branch as the renderer shows them to a model: masked,
////    clipped, and reduced to what a person sent.
////
//// Nothing here writes a cell, calls a model or sends anything. The text is
//// masked by what the daemon holds now, so a secret added to the configuration
//// after a fact was stored is hidden in its source too.

import client/session_insight/host.{type Host}
import client/session_insight/store
import client/session_insight/survey
import core/attention
import gleam/list
import gleam/option.{type Option}
import gleam/result
import session/session.{type Session}
import session_view/insight/asked
import session_view/insight/mask
import session_view/insight/record
import session_view/insight/render
import session_view/insight/reply
import session_view/insight/source

/// What reading one session's sources needs.
pub type Deps {
  Deps(
    /// The session store, read directly.
    session: Session,
    /// The stored asks, whose answers can be cards.
    asks: fn() -> Result(List(attention.Ask), String),
    /// The home directory the mask replaces.
    home: Option(String),
    /// The values of the secrets the daemon holds.
    secrets: fn() -> List(String),
    /// The daemon's calls.
    host: Host,
  )
}

/// Why there are no sources to show.
pub type Refusal {
  /// The session holds no such fact, claim, answer or line, or the record it
  /// cites is not on the branch any more.
  NotFound

  /// The session could not be read: the store or the daemon did not answer,
  /// the history is not whole, or the secrets cannot all be masked.
  Unreadable
}

/// The records behind the card `id`.
///
/// ## Examples
///
/// ```gleam
/// // sources.read(deps, "f1") == Error(sources.NotFound) for an empty session.
/// ```
pub fn read(deps: Deps, id: String) -> Result(List(reply.Record), Refusal) {
  use cells <- result.try(
    store.cells(deps.session) |> result.replace_error(Unreadable),
  )
  use asks <- result.try(deps.asks() |> result.replace_error(Unreadable))
  use masking <- result.try(
    mask.sending([], deps.home, deps.secrets())
    |> result.replace_error(Unreadable),
  )
  use branch <- result.try(
    survey.read(deps.session, cells, asks, deps.host.senders)
    |> result.replace_error(Unreadable),
  )

  // An answer is credited only to a person this daemon holds, as the cards do.
  let answers =
    asked.of(asks, branch.records, strand: "main").chosen
    |> list.filter(fn(one) { record.is_known(branch.known, one.principal) })
  let stored =
    source.Stored(
      brief: option.map(cells.brief, fn(at) { at.value }),
      facts: cells.facts,
      claims: cells.claims,
      answers:,
    )

  use wants <- result.try(
    source.wanted(stored, id) |> result.replace_error(NotFound),
  )
  let rendered = render.parts(branch.records, option.None, masking)

  source.sources(wants, list.flat_map(rendered, fn(part) { part.records }))
  |> result.replace_error(NotFound)
}
