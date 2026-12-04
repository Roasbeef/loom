//// `<loom-insight-focus>`: moves the focus into the Insights page's
//// confirmation and back, and brings an opened card into view.
////
//// A server component cannot move the focus or scroll, so the confirmation of
//// "Mark all caught up" would open with the focus still on the button behind it
//// and an opened card could unfold below the window. The server draws this
//// empty, hidden element inside each of the two. When it joins the page inside
//// the confirmation, it focuses the Cancel button, and when it leaves, it
//// focuses "Mark all caught up" again. Inside a card, it asks the browser to
//// show the card, by the least scrolling that shows all of it, once.
////
//// The element takes no attribute, so it holds no session text. It listens
//// for no key, it draws nothing and it sends the server nothing
//// (protocol-change/051, the addendum on the Insights pane; the owner's answer
//// of 2026-12-03 that one element moves this focus).
////
//// ## Flow
////
//// `register` → `update` → `arrive`, then `leave`
////
//// 1. `update` hears the element join and leave the page.
//// 2. `arrive` reads the element's place, as the rule module decides it, acts
////    on it, and for a confirmation keeps the root the page is drawn in.
//// 3. `leave` returns the focus in that root.

import gleam/result
import lustre
import lustre/component
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import web_client/insight_focus_rule as rule
import web_client/internal/ffi_dom

/// The element's tag.
pub const name = "loom-insight-focus"

/// What the element holds: the root to give the focus back in, when it moved
/// the focus into a confirmation.
pub type Model {
  Model(back: Result(ffi_dom.Element, Nil))
}

/// Everything the element can be told.
pub type Msg {
  /// The element joined the page.
  Connected

  /// The element left the page.
  Disconnected

  /// The focus moved into a confirmation drawn in this root.
  Entered(root: ffi_dom.Element)
}

/// Registers the element with the browser.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(Nil) = insight_focus.register()
/// ```
pub fn register() -> Result(Nil, lustre.Error) {
  lustre.component(init, update, view, [
    component.on_connect(Connected),
    component.on_disconnect(Disconnected),
  ])
  |> lustre.register(name)
}

fn init(_: Nil) -> #(Model, Effect(Msg)) {
  #(Model(back: Error(Nil)), effect.none())
}

/// Applies one message.
fn update(model: Model, message: Msg) -> #(Model, Effect(Msg)) {
  case message {
    Connected -> #(model, arrive())
    Entered(root:) -> #(Model(back: Ok(root)), effect.none())
    Disconnected -> #(Model(back: Error(Nil)), leave(model.back))
  }
}

/// Does what the element's place asks, once the page is painted.
fn arrive() -> Effect(Msg) {
  use dispatch, shadow <- effect.after_paint
  let host = ffi_dom.host(ffi_dom.as_element(shadow))

  // The place decides between a confirmation, a card and neither.
  case
    rule.purpose(
      ffi_dom.closest(host, rule.dialog_selector),
      ffi_dom.closest(host, rule.card_selector),
    )
  {
    // The root is read while the element is still in the page, because a
    // detached element can no longer find it.
    rule.Confirming(dialog:) -> {
      focus_in(dialog, rule.cancel_selector)
      dispatch(Entered(ffi_dom.root_node(host)))
    }
    rule.Showing(card:) -> ffi_dom.scroll_into_view(card)
    rule.Idle -> Nil
  }
}

/// Gives the focus back to the button that opened the confirmation, when the
/// element had taken it.
fn leave(back: Result(ffi_dom.Element, Nil)) -> Effect(Msg) {
  // Only an element that took the focus has anywhere to give it back.
  case back {
    Error(Nil) -> effect.none()
    Ok(root) -> {
      use _ <- effect.from
      focus_in(root, rule.return_selector)
    }
  }
}

/// Focuses the first element beneath `root` that the selector names, and does
/// nothing when there is none.
fn focus_in(root: ffi_dom.Element, selector: String) -> Nil {
  let _ = {
    use target <- result.map(ffi_dom.query_selector(root, selector))
    ffi_dom.focus(target)
  }
  Nil
}

// The element draws nothing: it acts on the box the server drew it in.
fn view(_: Model) -> Element(Msg) {
  element.none()
}
