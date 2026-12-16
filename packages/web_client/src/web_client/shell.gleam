//// `<loom-shell sidebar="listed" needing="0">`: the page's frame, with a
//// button at each end of the top bar that hides or shows a side column, and
//// the tabs of the strand panel.
////
//// The server draws the regions (`web_view/view/shell`) as this element's
//// light-DOM children, each in a slot: `bar` for the top bar, `left` for the
//// sessions sidebar, `right` for the strand panel, and the centre in the
//// default slot. The shadow root here lays them out and draws the two
//// buttons and the panel's tab bar. Which columns are open, and which tab
//// the panel shows, are the reader's preference and nothing the server
//// holds, so the server never renders them and a patch leaves the reader's
//// choice alone, as it does a fold's.
////
//// The preference is kept in the browser's storage, per workspace
//// (protocol-change/051, the addendum on the storage decision). When the
//// element connects it reads the `workspace` attribute the server wrote, a
//// digest the daemon computed, and asks `layout_rule` what the stored layout
//// for it is; the rule answers the default for a missing, blocked or
//// malformed item. Every change the reader makes writes the layout back. The
//// page draws its default first and the stored layout a frame later, since
//// the read runs after the paint. The frame carries the class `still` until
//// that later frame has been painted (`shell_rule.Motion`), and the
//// stylesheet turns the columns' width transition off while it does, so a
//// sidebar saved as closed is closed on the frame that shows it and does not
//// visibly slide shut on every load. The reader's own presses animate as
//// before. Nothing session-derived is kept: the focused
//// strand is not, and a reload shows `main`. A page with no `workspace`
//// attribute keeps nothing, reads nothing and never touches another
//// workspace's layout. The server never learns the layout.
////
//// A page with a sidebar also gets a `Search ⌘K` chip before the Theme button
//// (`search_chip`). It is a button the switcher recognises by an attribute and
//// opens from (`web_client/switcher`), so the shell holds no state for it.
////
//// The bar also draws a Theme button. Each press moves the page from following
//// the system's colour setting to light, then dark, then back
//// (`layout_rule.next_theme`), by setting or removing `data-theme` on the
//// document's root, which the stylesheet reads. The root is where the
//// attribute must go: custom properties inherit into every shadow root under
//// it, the server component's and each client component's, and the stylesheet
//// makes each of those take its tokens from the root (`web_client.css`, the
//// light tokens). The choice is kept per browser, not per workspace, under
//// its own storage item, and a missing or unknown value follows the system.
//// The button is a real button and sends the server nothing. A hidden column is drawn by the server
//// all the same, because the server does not know, so the column's wrapper
//// is what makes it inert: it takes no width, is not painted, and is out of
//// the tab order (`shell_rule.reach`), so the keyboard never lands on a
//// control the reader cannot see.
////
//// Below 1212 px the sidebar is a drawer (`shell_rule.Frame`). The element
//// asks the browser whether the page is narrow (`matchMedia`, one query,
//// `shell_rule.narrow_query`) when it connects and again on every change, and
//// keeps the answer in the model. While the page is narrow the sidebar's button
//// and `Command` or `Control` with `B` open and close a drawer, a second state
//// held beside the layout and never saved: the sidebar's wrapper is placed over
//// the centre by the stylesheet, a scrim is drawn behind it, a click on the scrim
//// or a press of a button inside the sidebar closes it, and `Escape` closes it
//// before it does anything else. The drawer starts closed on every page and
//// closes again when the page changes frame. It touches nothing the server holds
//// and no stored layout, and the `Still` motion of the restore does not apply
//// to it.
////
//// The panel's panes are the server's children of the `right` slot: one
//// section for each tab, all of them drawn. The element shows one by
//// setting a custom state on itself, `tab-strands`, `tab-changes`,
//// `tab-session`, `tab-trace`, `tab-notes`, `tab-evolution` or `tab-insights` (Lustre's
//// `component.set_pseudo_state`), which the stylesheet reads to hide the
//// other panes (`loom-shell:state(tab-changes)`).
//// A hidden pane is `display: none`, so its controls leave the tab order. A
//// browser without custom states shows every pane, stacked, which is
//// readable and loses nothing.
////
//// The attributes are fixed words and numbers the server writes: `sidebar`
//// is `listed` or `none`, saying whether the page has a sidebar, and
//// `proposals` is how many proposed standing rules wait for the daemon's owner
//// (protocol-change/086), the number on the Session tab, which holds the
//// review; the server writes it on the owner's page alone, and it decodes as
//// `needing` does. `needing` is how many strands wait on a decision, the number on the
//// Strands tab. `evolution` is how many governed-evolution candidates wait for
//// a person (protocol-change/099); the server writes it on an operator's page
//// alone, even as `0`, and the Evolution tab is drawn only on a page that has
//// it. `insights` is the word `trial` on a page that offers the session's saved
//// insights (protocol-change/135) while the daemon's development flag is on; the
//// Insights tab is drawn first, labelled just "Insights" (the page says "Trial" in the tab's own header), only where the
//// attribute is, and a page that has it opens on that tab until the reader
//// chooses another. An observer's page has no sidebar, and the bar draws no button for it. The element renders no session text, takes no focus, and
//// sends the server nothing. Its buttons and tabs are real buttons, so a
//// keyboard presses them as it presses any button, and nothing is
//// keyboard-only.
////
//// The element acts on three keys (protocol-change/051, the addendum on the
//// keyboard): Command or Control with `B` hides or shows the sessions
//// sidebar, with Alt too the strand panel, and `Escape` puts the page back on
//// `main`. It listens for `keydown` on the document while it is connected,
//// because the page's usual state has focus on `body`, where a listener on the
//// frame would hear nothing. It decodes the keystroke into plain values, reads
//// where the key was pressed from the event's composed path, and lets
//// `shell_rule.intent` say whether it counts. Any other key is dropped before
//// the element looks at where it was pressed, and the listener is removed when
//// the element disconnects. The toggles
//// change the element's own layout and nothing the server holds. `Escape`
//// clicks the breadcrumb's `All strands` link, the click a pointer makes, so it
//// goes through the relay below and does nothing when there is no breadcrumb.
//// The element sends no event of its own and none of the keys decides an
//// approval or takes focus.
////
//// The element relays clicks (protocol-change/051, the addendum on the marker
//// relay). A server-drawn control that focuses a strand and has no handler of
//// its own, such as a dot or a tag in the transcript, the breadcrumb's `All
//// strands` or a strand view's back link, carries `data-loom-focus` with the
//// position of a strand card. The element hears a click that reaches the
//// centre or the panel through its slots, decodes the marker totally
//// (`shell_rule.relay`), shows the panel on its Strands tab where the rule
//// says to, and presses the card with that position. The press is an
//// ordinary click on the card's ordinary handler, so what the server hears is
//// what it hears when a person presses the card, and the observer's socket
//// admits nothing new. A click on anything else fails the decoder and does
//// nothing.
////
//// The element wraps the dock, and so holds an approval card in its
//// subtree, as `<loom-follow>` holds the lane. That is a fact about the
//// tree and not about behaviour: the element listens for no click but its own
//// buttons' and a marked control's, and for a key only in the three ways above,
//// and it never moves focus. A click on a marker inside an approval card cannot
//// decide it: the card carries no marker, and the card pressed is always a
//// strand card, whose only effect is to focus its strand. A key pressed inside
//// the region of approval cards is dropped by the rule, whatever the key. The
//// dock is in the centre column, which has no button, and the panel carries no
//// decision control.
////
//// The strand panel's width is the reader's too. A grip on the column's left
//// edge (`grip`) is dragged left to widen the panel, so a diff in the Changes
//// tab can be read without its lines running off the edge, and right to narrow
//// it. It is a separator in the ARIA sense: it takes focus, the arrow keys move
//// it, Home and End go to the narrowest and widest, and a double click puts the
//// width back (`web_client/grip_rule` decides all of it). A drag listens on the
//// document, not on the grip, since the pointer leaves a 9 px target the moment
//// it moves; the listeners exist only while a button is down and the element
//// removes them on release, on a cancelled gesture and on disconnect. The width
//// reaches the stylesheet as the custom property `--panel-width` on the frame's
//// root, which the column and the context popover (drawn by the server beside
//// the bar) both read. It is kept per browser (`layout_rule.width_key`), once at
//// the end of a gesture and not on every move. The server never learns it.
////
//// The sessions sidebar has the same control on its right edge, dragged right
//// to widen it. It is drawn only where the sidebar is a column: a drawer has
//// no neighbour to trade width with, so the narrow frame omits the grip and
//// shows the drawer at the default width. Its width reaches the stylesheet as
//// `--sidebar-width` on the same root and is kept under its own item
//// (`layout_rule.sidebar_width_key`). One drag, one set of document listeners
//// and one set of messages serve both grips, and the `Region` a message names
//// says which column it moves.
////
//// ## Flow
////
//// `register` → `init` → `update` → `view` → `column`
////
//// 1. `register` defines the element and subscribes to the server's two
////    attributes and to connecting and disconnecting.
//// 2. `init` starts both columns open, the drawer closed and the frame wide.
//// 3. `update` is the one reducer: a press, a tab, a relayed click, a shortcut
////    or an answer from the browser each become a new `Model` and effects.
//// 4. `restore` reads the saved layout and theme after the first paint,
////    `watch_frame` reads whether the page is narrow and listens for it
////    to change, and `listen` hears the document's keys through `hear`
////    and `respond`.
//// 5. `view` draws the bar, the three body regions and, while a drawer is
////    open, the `scrim`; `column` wraps a side column, `region_state` says
////    which state the sidebar follows, and `row` and `marker` decode the
////    clicks the element relays or acts on.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import lustre
import lustre/attribute
import lustre/component
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event
import web_client/grip_rule
import web_client/internal/ffi_dom.{type Listener}
import web_client/layout_rule.{type Theme, type Workspace}
import web_client/proposals_rule
import web_client/shell_rule.{
  type Frame, type Intent, type Layout, type Motion, type Presence, type Region,
  type Relay, type State, type Tab,
}
import web_client/switcher_rule

/// The element's tag.
pub const name = "loom-shell"

/// What the element knows: which columns are open and which tab shows,
/// whether the page has a sidebar, and how many strands wait on a decision.
pub type Model {
  Model(
    layout: Layout,
    sidebar: Presence,
    needing: Int,
    /// How many proposed standing rules wait for the owner, the number on the
    /// Session tab. Zero on every page but the owner's.
    proposals: Int,
    /// How many governed-evolution candidates wait for a person, the number on
    /// the Evolution tab, or `None` on a page that draws no such tab: the
    /// observer's, which never has the attribute.
    evolution: Option(Int),
    /// Whether the page offers the Insights tab, from the `insights` attribute.
    insights: shell_rule.Insights,
    /// Whether the reader's tab is known, which decides whether a page that
    /// offers Insights opens on it.
    habit: shell_rule.Habit,
    /// The workspace the layout is kept for, known once the stored layout has
    /// been read. Until then, and for a page with no digest, it is
    /// `Anonymous` and nothing is written.
    workspace: Workspace,
    /// The page's theme, which the document's root carries as `data-theme`.
    theme: Theme,
    /// The listener on the document while the element is connected.
    keys: Option(Listener),
    /// Whether a change of layout animates. It is `Still` until the saved
    /// layout has been drawn, so the restore is not seen as a slide.
    motion: Motion,
    /// Whether the page is wide enough for a sidebar column, from the
    /// browser's media query. A page assumes `Wide` until the query answers.
    frame: Frame,
    /// Whether the sidebar drawer is open. It means something only while the
    /// frame is `Narrow`, it is never saved, and a change of frame closes it.
    drawer: State,
    /// The listener on the media query while the element is connected.
    watch: Option(Watch),
    /// How wide the strand panel is, in pixels. The stylesheet may draw it
    /// narrower when the window cannot hold it and the transcript's floor.
    width: Int,
    /// How wide the sessions sidebar is, in pixels. Where the sidebar is not a
    /// column, or the page fixes its width, the stylesheet ignores it.
    sidebar_width: Int,
    /// The drag of a column's grip in progress, if the reader holds it.
    grip: Option(Grip),
  )
}

/// A drag in progress: which column it resizes, where it began and the
/// document listeners that follow the pointer. `hooks` is `None` from the press until the effect that
/// registers them has reported back, which the runtime does in the same turn,
/// before any pointer event can be heard.
pub type Grip {
  Grip(region: Region, drag: grip_rule.Drag, hooks: Option(Hooks))
}

/// The document's listeners for a drag: pointer moves, and the end of the
/// gesture by release or cancellation (one handler hears both events).
pub type Hooks {
  Hooks(moved: Listener, released: Listener)
}

/// A running listener on the narrow-page media query, with the query it
/// listens to, which `remove_listener` needs to name to stop it.
pub type Watch {
  Watch(query: ffi_dom.Element, listener: Listener)
}

/// Everything the element can be told.
pub type Msg {
  /// The reader pressed a column's button.
  Toggled(region: Region)

  /// The reader pressed a tab.
  Chosen(tab: Tab)

  /// The server set the `sidebar` attribute.
  SidebarChanged(presence: Presence)

  /// The server set the `needing` attribute.
  NeedingChanged(count: Int)

  /// The server set the `proposals` attribute.
  ProposalsChanged(count: Int)

  /// The server set the `evolution` attribute, or took it away.
  EvolutionChanged(count: Option(Int))

  /// The server set the `insights` attribute, or took it away.
  InsightsChanged(insights: shell_rule.Insights)

  /// A click reached the centre or the panel on a control that carries a
  /// strand marker, and asks for the strand card at that position to be
  /// pressed.
  Relayed(relay: Relay)

  /// A key was pressed that `shell_rule.intent` took as a shortcut.
  Pressed(intent: Intent)

  /// The element joined the page.
  Connected

  /// The element left the page.
  Disconnected

  /// The document's key listener is in place.
  Listening(listener: Listener)

  /// The reader pressed the Theme button.
  ThemeCycled

  /// The storage has been read for the page's workspace. `saved` is the
  /// layout to show, or `None` for a page that has no workspace, which keeps
  /// the layout it has. `theme` is the browser's saved theme, which does not
  /// depend on the workspace. `tab` is the browser's saved panel tab, which
  /// does not either, and replaces the layout's tab when there is one. `width`
  /// and `sidebar_width` are the browser's saved panel and sidebar widths, per
  /// browser as well.
  Restored(
    workspace: Workspace,
    saved: Option(Layout),
    theme: Theme,
    tab: Option(Tab),
    width: Option(Int),
    sidebar_width: Option(Int),
  )

  /// The frame that drew the restored layout has been painted, so later
  /// changes of layout may animate.
  Settled

  /// The browser said whether the page is narrow, on connecting and whenever
  /// the window crossed the breakpoint.
  Framed(frame: Frame)

  /// The media query's listener is in place.
  Watching(watch: Watch)

  /// The reader dismissed the drawer: a click on the scrim, or a press of a
  /// button inside the sidebar.
  DrawerDismissed

  /// The reader pressed `region`'s grip at `origin`, with the columns laid
  /// out as `room` says.
  GripPressed(region: Region, origin: Int, room: grip_rule.Room)

  /// The document's drag listeners are in place.
  GripHooked(hooks: Hooks)

  /// The pointer moved while a drag was open, to `pointer`.
  GripMoved(pointer: Int, contact: grip_rule.Contact)

  /// The gesture ended: the button was released or the browser cancelled it.
  GripReleased

  /// A key press on `region`'s grip, or a double click, asked for
  /// `adjustment`, with the columns laid out as `room` says.
  GripAdjusted(
    region: Region,
    adjustment: grip_rule.Adjustment,
    room: grip_rule.Room,
  )
}

/// Registers the element with the browser.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(Nil) = shell.register()
/// ```
pub fn register() -> Result(Nil, lustre.Error) {
  lustre.component(init, update, view, [
    component.on_attribute_change("sidebar", sidebar),
    component.on_attribute_change("needing", needing),
    component.on_attribute_change("proposals", proposals),
    component.on_attribute_change("evolution", evolution),
    component.on_attribute_change("insights", insights),
    component.on_connect(Connected),
    component.on_disconnect(Disconnected),
  ])
  |> lustre.register(name)
}

// The attribute's word decoded totally: anything but `listed` is no sidebar.
fn sidebar(value: String) -> Result(Msg, Nil) {
  Ok(SidebarChanged(shell_rule.presence(value)))
}

// The attribute's count decoded totally: anything but a small plain number
// is none.
fn needing(value: String) -> Result(Msg, Nil) {
  Ok(NeedingChanged(shell_rule.needing(value)))
}

// The proposals count, decoded as the strand count is: anything but a small
// plain number is none.
fn proposals(value: String) -> Result(Msg, Nil) {
  Ok(ProposalsChanged(shell_rule.needing(value)))
}

// The evolution attribute, decoded totally: a plain short number draws the
// tab with that count, and anything else draws no tab.
fn evolution(value: String) -> Result(Msg, Nil) {
  Ok(EvolutionChanged(shell_rule.offered(value)))
}

// The insights attribute, decoded totally: the word `trial` draws the tab and
// anything else draws none.
fn insights(value: String) -> Result(Msg, Nil) {
  Ok(InsightsChanged(shell_rule.insights_offered(value)))
}

// A page starts with both columns open on the first tab, no sidebar and no
// strand waiting. The sidebar's button appears when the server's attribute
// arrives, which is at once for a page that has one; assuming the opposite
// would draw a button that hides nothing on an observer's page for as long as
// the attribute took. The first tab's state is set here, since the stylesheet
// hides the other panes by the state of the tab that shows.
/// Initializes default shell layout model and marks initial tab pseudo-state.
fn init(_: Nil) -> #(Model, Effect(Msg)) {
  let layout = shell_rule.initial()
  #(
    Model(
      layout:,
      sidebar: shell_rule.Unlisted,
      needing: 0,
      proposals: 0,
      evolution: None,
      insights: shell_rule.NoInsights,
      habit: shell_rule.HabitUnknown,
      workspace: layout_rule.Anonymous,
      theme: layout_rule.System,
      keys: None,
      motion: shell_rule.Still,
      frame: shell_rule.Wide,
      drawer: shell_rule.Closed,
      watch: None,
      width: grip_rule.default_width,
      sidebar_width: grip_rule.sidebar_default_width,
      grip: None,
    ),
    component.set_pseudo_state(shell_rule.tab_state(layout.tab)),
  )
}

/// Reduces shell layout, drawer, theme, and drag resize events.
fn update(model: Model, message: Msg) -> #(Model, Effect(Msg)) {
  case message {
    // The sidebar's press is the frame's to interpret: a column changes the
    // saved layout, and a drawer changes only the drawer, which is not saved.
    Toggled(shell_rule.Sidebar) -> {
      let #(layout, drawer) =
        shell_rule.sidebar_pressed(model.layout, model.frame, model.drawer)
      let model = Model(..model, drawer:)

      // Apply layout change when toggling sidebar outside narrow drawer mode.
      case layout == model.layout {
        True -> #(model, effect.none())
        False -> changed(model, layout, effect.none())
      }
    }
    Toggled(region:) ->
      changed(model, shell_rule.toggled(model.layout, region), effect.none())

    // The state of the tab that stops showing is removed and the new one
    // added in the same turn, so the stylesheet never sees two tabs showing.
    Chosen(tab:) ->
      changed(
        Model(..model, habit: shell_rule.HabitKnown),
        shell_rule.chosen(model.layout, tab),
        effect.batch([
          save_tab(tab),
          tab_changed(model.layout.tab, tab),
          show_tab(),
        ]),
      )
    SidebarChanged(presence:) -> #(
      Model(..model, sidebar: presence),
      effect.none(),
    )
    NeedingChanged(count:) -> #(Model(..model, needing: count), effect.none())
    ProposalsChanged(count:) -> #(
      Model(..model, proposals: count),
      effect.none(),
    )

    // A page that has no Evolution tab cannot be showing it: a tab saved in
    // the browser by another page is replaced by the first, so the panel is
    // never left with every pane hidden.
    EvolutionChanged(count:) -> {
      let model = Model(..model, evolution: count)
      let layout = shell_rule.reconcile(model.layout, count)
      #(Model(..model, layout:), tab_changed(model.layout.tab, layout.tab))
    }

    // A page that offers Insights opens on it until the reader's tab is known,
    // and a page that does not cannot be left showing it.
    InsightsChanged(insights:) -> {
      let model = Model(..model, insights:)
      let layout =
        shell_rule.settle_insights(model.layout, insights, model.habit)
      #(Model(..model, layout:), tab_changed(model.layout.tab, layout.tab))
    }

    // One listener per connection: moving the element stops the old one
    // before it starts another, so a page that replaced the element leaves
    // nothing listening on the document.
    Connected -> #(
      model,
      effect.batch([
        stop_keys(model.keys),
        stop_watch(model.watch),
        listen(),
        watch_frame(),
        restore(),
      ]),
    )

    // `listen` registers after the paint, so this can arrive after a later
    // `Connected` or a `Disconnected` has already run. Whatever listener the
    // model still holds is stopped as the new one is kept, so a reconnect
    // within one frame leaves exactly one listener on the document.
    Listening(listener:) -> #(
      Model(..model, keys: Some(listener)),
      stop_keys(model.keys),
    )
    Disconnected -> #(
      Model(..model, keys: None, watch: None, grip: None),
      effect.batch([
        stop_keys(model.keys),
        stop_watch(model.watch),
        stop_grip(model.grip),
      ]),
    )

    // The same arrangement for the media query's listener as for the keys'.
    Watching(watch:) -> #(
      Model(..model, watch: Some(watch)),
      stop_watch(model.watch),
    )

    // A drawer open across a change of frame would be a drawer the reader
    // never asked for on the other side of it, so the change closes it.
    Framed(frame:) -> #(
      Model(..model, frame:, drawer: shell_rule.Closed),
      effect.none(),
    )
    DrawerDismissed -> #(
      Model(..model, drawer: shell_rule.Closed),
      effect.none(),
    )

    // The two toggles are the buttons' own turn, so a shortcut and a press
    // cannot differ. `Escape` presses the breadcrumb's link, which is the
    // click a pointer makes, and the relay takes it from there.
    Pressed(intent:) ->
      case intent {
        shell_rule.ToggleSidebar -> update(model, Toggled(shell_rule.Sidebar))
        shell_rule.TogglePanel -> update(model, Toggled(shell_rule.Panel))
        shell_rule.LeaveStrand ->
          case shell_rule.dismissal(model.frame, model.drawer) {
            shell_rule.Dismiss -> update(model, DrawerDismissed)
            shell_rule.Leave -> #(model, press_crumb())
          }
      }

    // The layout changes first, so a panel that was closed is open when the
    // card is pressed, and the press follows the render. The card's own
    // handler does the rest: the strand is focused by the server, exactly as
    // when a person presses the card. The panel a relay opened is saved like
    // one the reader opened.
    Relayed(relay:) -> {
      let layout = shell_rule.relayed(model.layout, relay)
      changed(
        model,
        layout,
        effect.batch([
          tab_changed(model.layout.tab, layout.tab),
          press_card(relay.card),
        ]),
      )
    }

    // The stored layout replaces the default the page drew first. The tab's
    // custom state moves with it, so the stylesheet shows the pane the
    // restored tab names. The saved theme is applied to the root in the same
    // turn, and is not written back: it is what the storage already holds.
    // The frame is still while the restored layout is drawn, so the width
    // transition does not run for it, and the settle that follows the paint
    // turns motion on for the reader's own changes.
    Restored(workspace:, saved:, theme:, tab:, width:, sidebar_width:) -> {
      let layout = option.unwrap(saved, model.layout)
      let layout =
        shell_rule.Layout(..layout, tab: option.unwrap(tab, layout.tab))
        |> shell_rule.reconcile(model.evolution)

      // A saved tab is the reader's habit. Without one, the workspace's layout
      // may hold a tab chosen before Insights existed, and a page that offers
      // Insights opens on it instead.
      let habit = case tab {
        Some(_) -> shell_rule.HabitKnown
        None -> model.habit
      }

      let layout = shell_rule.settle_insights(layout, model.insights, habit)
      #(
        Model(
          ..model,
          workspace:,
          habit:,
          layout:,
          theme:,
          width: option.unwrap(width, model.width),
          sidebar_width: option.unwrap(sidebar_width, model.sidebar_width),
        ),
        effect.batch([
          tab_changed(model.layout.tab, layout.tab),
          show_tab(),
          apply_theme(theme),
          settle(),
        ]),
      )
    }

    Settled -> #(Model(..model, motion: shell_rule.Animated), effect.none())

    // A press on a grip starts a drag of its column from the layout as it was
    // measured in the event. Any drag still held is stopped as the new one
    // starts, so a press that follows a lost release leaves one set of
    // listeners.
    GripPressed(region:, origin:, room:) -> #(
      Model(
        ..model,
        grip: Some(Grip(
          region:,
          drag: grip_rule.begin_in(region, origin, room),
          hooks: None,
        )),
      ),
      effect.batch([stop_grip(model.grip), follow_pointer()]),
    )

    // The listeners are registered by the effect the press returned, and the
    // runtime reports back before it hears another event, so a drag is there
    // to take them. The arm for no drag keeps the match total and stops the
    // listeners rather than leave them on the document.
    GripHooked(hooks:) ->
      case model.grip {
        Some(grip) -> #(
          Model(..model, grip: Some(Grip(..grip, hooks: Some(hooks)))),
          effect.none(),
        )
        None -> #(model, stop_hooks(hooks))
      }

    // A move with no button down means the release happened where the page
    // could not hear it, outside the window for one, so it ends the drag.
    GripMoved(pointer:, contact:) ->
      case model.grip, contact {
        None, _ -> #(model, effect.none())
        Some(_), grip_rule.Lifted -> released(model)
        Some(Grip(region:, drag:, ..)), grip_rule.Pressing -> #(
          with_width(model, region, grip_rule.dragged_in(region, drag, pointer)),
          effect.none(),
        )
      }

    GripReleased ->
      case model.grip {
        None -> #(model, effect.none())
        Some(_) -> released(model)
      }

    // A key or a double click steps from the width the model holds, so a held
    // arrow key accumulates even before the browser has drawn the last step.
    GripAdjusted(region:, adjustment:, room:) -> {
      let width =
        grip_rule.adjusted_in(region, width_of(model, region), adjustment, room)
      #(with_width(model, region, width), save_width(region, width))
    }

    // The next theme is applied to the root and written to the storage in the
    // same turn, so a reload after the press shows the theme the reader chose.
    ThemeCycled -> {
      let theme = layout_rule.next_theme(model.theme)
      #(
        Model(..model, theme:),
        effect.batch([apply_theme(theme), save_theme(theme)]),
      )
    }
  }
}

// Reports that the frame just drawn has been painted. The effect runs after
// the paint that follows the update returning it, and the update is the one
// that applied the restored layout, so by the time `Settled` arrives the
// browser has already computed the closed column's width without a
// transition.
fn settle() -> Effect(Msg) {
  use dispatch, _ <- effect.after_paint
  dispatch(Settled)
}

/// Sets up media query listener monitoring the narrow window breakpoint.
fn watch_frame() -> Effect(Msg) {
  use dispatch <- effect.from
  let query = ffi_dom.media_query(shell_rule.narrow_query())
  dispatch(Framed(frame_of(ffi_dom.media_matches(query))))
  let listener =
    ffi_dom.add_listener(query, "change", fn(event) {
      case
        decode.run(event, decode.field("matches", decode.bool, decode.success))
      {
        Ok(narrow) -> dispatch(Framed(frame_of(narrow)))
        Error(_) -> Nil
      }
    })
  dispatch(Watching(Watch(query:, listener:)))
}

/// Disconnects window resize media query listener.
fn stop_watch(watch: Option(Watch)) -> Effect(Msg) {
  // Remove registered media query change listener.
  case watch {
    None -> effect.none()
    Some(Watch(query:, listener:)) -> {
      use _ <- effect.from
      ffi_dom.remove_listener(query, "change", listener)
    }
  }
}

// The frame a query answer names: matching the narrow query is narrow.
fn frame_of(matches: Bool) -> Frame {
  case matches {
    True -> shell_rule.Narrow
    False -> shell_rule.Wide
  }
}

/// Sets or removes data-theme attribute on root document element.
fn apply_theme(theme: Theme) -> Effect(Msg) {
  use _ <- effect.from
  let root = ffi_dom.document_element()

  // Set theme attribute word or remove attribute for system preference.
  case layout_rule.data_theme(theme) {
    Some(word) -> ffi_dom.set_attribute(root, "data-theme", word)
    None -> ffi_dom.remove_attribute(root, "data-theme")
  }
}

/// Stores selected color theme in local browser storage.
fn save_theme(theme: Theme) -> Effect(Msg) {
  use _ <- effect.from
  let _ =
    ffi_dom.storage_write(
      layout_rule.theme_key,
      layout_rule.encode_theme(theme),
    )
  Nil
}

/// Updates layout state in model and persists layout change to storage.
fn changed(
  model: Model,
  layout: Layout,
  effects: Effect(Msg),
) -> #(Model, Effect(Msg)) {
  #(
    Model(..model, layout:),
    effect.batch([save(model.workspace, layout), effects]),
  )
}

/// Persists the tab the reader chose. Only a press on a tab writes it: a column
/// toggled or a panel a relay opened must not store whichever tab was showing,
/// or the default of a new tab set (the `v2` key) would be defeated by a reader
/// who never chose a tab.
fn save_tab(tab: Tab) -> Effect(Msg) {
  use _ <- effect.from
  let _ =
    ffi_dom.storage_write(layout_rule.tab_key, layout_rule.encode_tab(tab))
  Nil
}

/// Persists the workspace layout configuration to local storage.
fn save(workspace: Workspace, layout: Layout) -> Effect(Msg) {
  use _ <- effect.from

  // Persist workspace layout when workspace is identified.
  case layout_rule.layout_key(workspace) {
    None -> Nil
    Some(key) -> {
      let _ = ffi_dom.storage_write(key, layout_rule.encode(layout))
      Nil
    }
  }
}

/// Restores stored layout and color theme from local storage after paint.
fn restore() -> Effect(Msg) {
  use dispatch, root <- effect.after_paint
  let host = ffi_dom.host(ffi_dom.as_element(root))
  let workspace =
    layout_rule.workspace(result.unwrap(
      ffi_dom.attribute(host, "workspace"),
      "",
    ))
  let saved =
    layout_rule.layout_key(workspace)
    |> option.map(fn(key) { layout_rule.restore(ffi_dom.storage_read(key)) })
  let theme = layout_rule.theme(ffi_dom.storage_read(layout_rule.theme_key))
  let tab = layout_rule.restored_tab(ffi_dom.storage_read(layout_rule.tab_key))
  let width =
    layout_rule.restored_width(ffi_dom.storage_read(layout_rule.width_key))
  let sidebar_width =
    layout_rule.restored_sidebar_width(ffi_dom.storage_read(
      layout_rule.sidebar_width_key,
    ))
  dispatch(Restored(workspace:, saved:, theme:, tab:, width:, sidebar_width:))
}

/// The end of a drag: the grip is let go, its listeners are stopped, and the
/// width the pointer left the column at is written once. Writing on every move
/// would be a storage call for each pixel; the width on screen is right either
/// way, and a write the storage refuses costs the reader only the next load.
fn released(model: Model) -> #(Model, Effect(Msg)) {
  // Only a column that was being dragged has a width to write.
  let save = case model.grip {
    Some(Grip(region:, ..)) -> save_width(region, width_of(model, region))
    None -> effect.none()
  }

  #(Model(..model, grip: None), effect.batch([stop_grip(model.grip), save]))
}

// The width the model holds for `region`.
fn width_of(model: Model, region: Region) -> Int {
  case region {
    shell_rule.Sidebar -> model.sidebar_width
    shell_rule.Panel -> model.width
  }
}

// The model with `region`'s width replaced.
fn with_width(model: Model, region: Region, width: Int) -> Model {
  case region {
    shell_rule.Sidebar -> Model(..model, sidebar_width: width)
    shell_rule.Panel -> Model(..model, width:)
  }
}

/// Persists a column's resize width to local browser storage, under the item
/// that belongs to `region`.
fn save_width(region: Region, width: Int) -> Effect(Msg) {
  use _ <- effect.from

  // Each column's width has its own item, so one is never read as the other.
  let key = case region {
    shell_rule.Sidebar -> layout_rule.sidebar_width_key
    shell_rule.Panel -> layout_rule.width_key
  }

  let _ = ffi_dom.storage_write(key, layout_rule.encode_width(width))
  Nil
}

/// Binds document pointer listeners for active panel resizing drag gestures.
fn follow_pointer() -> Effect(Msg) {
  use dispatch <- effect.from
  let document = ffi_dom.get_document()
  let moved =
    ffi_dom.add_listener(document, "pointermove", fn(event) {
      case decode.run(event, moving()) {
        Ok(message) -> dispatch(message)
        Error(_) -> Nil
      }
    })
  let release = fn(_) { dispatch(GripReleased) }
  let released = ffi_dom.add_listener(document, "pointerup", release)
  let _ = ffi_dom.add_listener(document, "pointercancel", release)
  dispatch(GripHooked(Hooks(moved:, released:)))
}

// Stops a drag's listeners, if it has any in place.
fn stop_grip(grip: Option(Grip)) -> Effect(Msg) {
  case grip {
    Some(Grip(hooks: Some(hooks), ..)) -> stop_hooks(hooks)
    Some(Grip(hooks: None, ..)) | None -> effect.none()
  }
}

/// Removes document pointermove, pointerup, and pointercancel listeners.
fn stop_hooks(hooks: Hooks) -> Effect(Msg) {
  use _ <- effect.from
  let document = ffi_dom.get_document()
  ffi_dom.remove_listener(document, "pointermove", hooks.moved)
  ffi_dom.remove_listener(document, "pointerup", hooks.released)
  ffi_dom.remove_listener(document, "pointercancel", hooks.released)
}

/// Decodes pointer coordinates and contact button state during drag moves.
fn moving() -> decode.Decoder(Msg) {
  use pointer <- decode.field("clientX", decode.float)
  use buttons <- decode.field("buttons", decode.int)
  decode.success(GripMoved(
    pointer: float.round(pointer),
    contact: grip_rule.contact(buttons),
  ))
}

/// Updates component tab pseudo-states when switching active panels.
fn tab_changed(from: Tab, to: Tab) -> Effect(Msg) {
  case from == to {
    True -> effect.none()
    False ->
      effect.batch([
        component.remove_pseudo_state(shell_rule.tab_state(from)),
        component.set_pseudo_state(shell_rule.tab_state(to)),
      ])
  }
}

/// Scrolls the chosen tab into view after paint. The bar keeps to one row and
/// scrolls when its tabs do not fit, so a tab chosen or restored may be off the
/// edge.
fn show_tab() -> Effect(Msg) {
  use _, root <- effect.after_paint
  let host = ffi_dom.host(ffi_dom.as_element(root))

  // A bar whose chosen tab is not drawn yet has nothing to scroll.
  case ffi_dom.query_selector(host, shell_rule.pressed_tab()) {
    Ok(tab) -> ffi_dom.scroll_into_view(tab)
    Error(Nil) -> Nil
  }
}

/// Programmatically clicks all-strands breadcrumb navigation link after paint.
fn press_crumb() -> Effect(Msg) {
  use _, root <- effect.after_paint
  let host = ffi_dom.host(ffi_dom.as_element(root))

  // Click breadcrumb link when present in DOM.
  case ffi_dom.query_selector(host, shell_rule.crumb_link()) {
    Ok(link) -> ffi_dom.click(link)
    Error(Nil) -> Nil
  }
}

/// Programmatically clicks strand card matching index after paint.
fn press_card(card: Int) -> Effect(Msg) {
  use _, root <- effect.after_paint
  let host = ffi_dom.host(ffi_dom.as_element(root))

  // Click selected strand card element if found.
  case ffi_dom.query_selector(host, shell_rule.card_selector(card)) {
    Ok(element) -> ffi_dom.click(element)
    Error(Nil) -> Nil
  }
}

/// Renders top shell bar, responsive columns, and resize grip separator.
fn view(model: Model) -> Element(Msg) {
  html.div(frame_attributes(model), [
    html.div([attribute.class("shell-bar")], [
      button(model, shell_rule.Sidebar),
      component.named_slot("bar", [], []),
      search_chip(model),
      theme_button(model),
      button(model, shell_rule.Panel),
    ]),
    html.div([attribute.class("shell-body")], [
      column(model, shell_rule.Sidebar),
      grip(model, shell_rule.Sidebar),
      html.div([attribute.class("shell-centre")], [
        component.default_slot([event.on("click", marker())], []),
      ]),
      grip(model, shell_rule.Panel),
      column(model, shell_rule.Panel),
      scrim(model),
    ]),
  ])
}

// The frame's own attributes: its motion classes, `dragging` while the grip is
// held (the stylesheet turns the width transition and text selection off), and
// the panel's width and the sidebar's as custom properties. The properties are
// on the frame's root because the server draws the context popover in the
// bar's slot, outside the panel's column, and it needs the width too; a
// slotted element inherits from its slot's ancestors. A closed panel takes no
// width, so its property is zero and the popover sits at the page's edge. The
// sidebar's property is always its width: the stylesheet's `closed` rule sets
// a closed column's width and does not read it.
/// Assembles CSS classes and panel width styling for root frame container.
fn frame_attributes(model: Model) -> List(attribute.Attribute(Msg)) {
  let classes =
    list.map(shell_rule.frame_classes(model.motion), attribute.class)

  // Add dragging class while panel grip drag interaction is active.
  let held = case model.grip {
    Some(_) -> [attribute.class("dragging")]
    None -> []
  }

  // Calculate panel width custom property value based on reachability.
  let width = case
    shell_rule.reach(shell_rule.state(model.layout, shell_rule.Panel))
  {
    shell_rule.Reachable -> int.to_string(model.width) <> "px"
    shell_rule.Unreachable -> "0px"
  }

  let sidebar = int.to_string(model.sidebar_width) <> "px"

  list.flatten([
    classes,
    held,
    [
      attribute.style("--panel-width", width),
      attribute.style("--sidebar-width", sidebar),
    ],
  ])
}

/// Renders the vertical separator that resizes `region`'s column, when that
/// column is on the page and is a column. The panel's grip is on its left edge
/// and the sidebar's on its right; the sidebar has none where it is a drawer,
/// since a drawer is a sheet with no neighbour to trade width with.
fn grip(model: Model, region: Region) -> Element(Msg) {
  let reach = shell_rule.reach(region_state(model, region))

  // A narrow frame draws the sidebar as a drawer, which has no grip.
  let drawn = case region, model.frame {
    shell_rule.Sidebar, shell_rule.Narrow -> False
    _, _ -> shell_rule.has_button(model.sidebar, region)
  }

  // The grip is drawn only for a column that is open and is a column.
  case reach, drawn {
    shell_rule.Reachable, True ->
      html.div(
        [
          attribute.class(grip_class(region)),
          attribute.role("separator"),
          attribute.aria("orientation", "vertical"),
          attribute.aria_label("Resize the " <> region_noun(region)),
          attribute.aria("valuenow", int.to_string(width_of(model, region))),
          attribute.aria("valuemin", int.to_string(grip_rule.least_in(region))),
          attribute.aria("valuemax", int.to_string(grip_rule.most_in(region))),
          attribute.tabindex(0),
          attribute.title(
            "Drag to resize the "
            <> region_noun(region)
            <> ". Double-click to reset.",
          ),
          event.advanced("pointerdown", pressed(region)),
          event.advanced("keydown", keyed(region)),
          event.on("dblclick", doubled(region)),
        ],
        [],
      )
    _, _ -> element.none()
  }
}

// The stylesheet class of `region`'s grip.
fn grip_class(region: Region) -> String {
  case region {
    shell_rule.Sidebar -> "panel-grip sidebar-grip"
    shell_rule.Panel -> "panel-grip"
  }
}

// The word for `region`'s column in a grip's title and label.
fn region_noun(region: Region) -> String {
  case region {
    shell_rule.Sidebar -> "sidebar"
    shell_rule.Panel -> "panel"
  }
}

/// Decodes primary pointerdown press on `region`'s resize grip.
fn pressed(region: Region) -> decode.Decoder(event.Handler(Msg)) {
  use event <- decode.then(decode.dynamic)
  use origin <- decode.field("clientX", decode.float)
  use button <- decode.field("button", decode.int)

  // Start drag only on primary mouse button press with measurable room.
  case button, room_of(region, event) {
    0, Ok(room) ->
      decode.success(event.handler(
        GripPressed(region:, origin: float.round(origin), room:),
        prevent_default: True,
        stop_propagation: False,
      ))
    _, _ ->
      decode.failure(
        event.handler(
          GripReleased,
          prevent_default: False,
          stop_propagation: False,
        ),
        "a primary press on the grip",
      )
  }
}

/// Decodes keyboard adjustment navigation keys focused on `region`'s grip.
fn keyed(region: Region) -> decode.Decoder(event.Handler(Msg)) {
  use event <- decode.then(decode.dynamic)
  use key <- decode.field("key", decode.string)
  use shift <- decode.field("shiftKey", modifier())

  // Adjust width according to arrow key direction and modifier scale.
  case grip_rule.adjustment_in(region, key, shift), room_of(region, event) {
    Some(adjustment), Ok(room) ->
      decode.success(event.handler(
        GripAdjusted(region:, adjustment:, room:),
        prevent_default: True,
        stop_propagation: False,
      ))
    _, _ ->
      decode.failure(
        event.handler(
          GripReleased,
          prevent_default: False,
          stop_propagation: False,
        ),
        "a key the grip takes",
      )
  }
}

/// Decodes double-click on `region`'s grip to reset its width to the default.
fn doubled(region: Region) -> decode.Decoder(Msg) {
  use event <- decode.then(decode.dynamic)

  // Reset the width to the default when room can be measured.
  case room_of(region, event) {
    Ok(room) ->
      decode.success(GripAdjusted(region:, adjustment: grip_rule.Reset, room:))
    Error(Nil) -> decode.failure(GripReleased, "a measurable layout")
  }
}

/// Measures the current pixel widths of `region`'s column and the centre
/// transcript column.
fn room_of(region: Region, event: Dynamic) -> Result(grip_rule.Room, Nil) {
  use target <- result.try(list.first(ffi_dom.composed_path(event)))
  use body <- result.try(ffi_dom.closest(target, ".shell-body"))
  use column <- result.try(ffi_dom.query_selector(body, region_selector(region)))
  use centre <- result.try(ffi_dom.query_selector(body, ".shell-centre"))
  Ok(grip_rule.Room(
    panel: float.round(ffi_dom.offset_width(column)),
    centre: float.round(ffi_dom.offset_width(centre)),
  ))
}

// The selector of `region`'s column inside the shell body.
fn region_selector(region: Region) -> String {
  case region {
    shell_rule.Sidebar -> ".region-sidebar"
    shell_rule.Panel -> ".region-panel"
  }
}

/// Renders backdrop scrim behind open drawer on narrow screens.
fn scrim(model: Model) -> Element(Msg) {
  case shell_rule.scrimmed(model.frame, model.drawer) {
    True ->
      html.div(
        [
          attribute.class("drawer-scrim"),
          attribute.aria_hidden(True),
          event.on_click(DrawerDismissed),
        ],
        [],
      )
    False -> element.none()
  }
}

/// Resolves open or closed state for sidebar or panel columns.
fn region_state(model: Model, region: Region) -> State {
  case region {
    shell_rule.Sidebar ->
      shell_rule.sidebar_state(model.layout, model.frame, model.drawer)
    shell_rule.Panel -> shell_rule.state(model.layout, region)
  }
}

// Listens for `keydown` on the document. The document hears every key pressed
// in the page whatever has focus, `body` included, which is the usual state
// after a load or after a click on text or on a button in a browser that does
// not focus buttons. The callback runs in the event, so it can cancel the
// browser's action, and it drops every key but the two the rule may read
// before it looks at where the key was pressed. The event is never stopped.
/// Attaches global keydown listener to window document.
fn listen() -> Effect(Msg) {
  use dispatch, root <- effect.after_paint
  let host = ffi_dom.host(ffi_dom.as_element(root))
  let listener =
    ffi_dom.add_listener(ffi_dom.get_document(), "keydown", fn(event) {
      hear(host, event, dispatch)
    })
  dispatch(Listening(listener))
}

/// Cleans up global document keydown listener.
fn stop_keys(keys: Option(Listener)) -> Effect(Msg) {
  // Remove registered keydown listener.
  case keys {
    None -> effect.none()
    Some(listener) -> {
      use _ <- effect.from
      ffi_dom.remove_listener(ffi_dom.get_document(), "keydown", listener)
    }
  }
}

/// Filters and dispatches candidate keyboard shortcut events.
fn hear(
  host: ffi_dom.Element,
  event: Dynamic,
  dispatch: fn(Msg) -> Nil,
) -> Nil {
  case decode.run(event, heard()) {
    Ok(#(key, code, modifiers, composition, prevention, repetition)) ->
      case shell_rule.candidate(key, code) {
        True ->
          respond(
            host,
            event,
            dispatch,
            shell_rule.Keystroke(
              key:,
              code:,
              modifiers:,
              target: target_of(event),
              composition:,
              prevention:,
              repetition:,
            ),
          )
        False -> Nil
      }
    Error(_) -> Nil
  }
}

// What a keystroke the rule may read asks for. Whether the page has a
// sidebar is read from the host's own attribute, since the event cannot wait
// for a message to be reduced before the browser's action is cancelled or
// not.
/// Evaluates intent for recognized shortcut keystroke and cancels default if needed.
fn respond(
  host: ffi_dom.Element,
  event: Dynamic,
  dispatch: fn(Msg) -> Nil,
  keystroke: shell_rule.Keystroke,
) -> Nil {
  let presence =
    shell_rule.presence(result.unwrap(ffi_dom.attribute(host, "sidebar"), ""))

  // Dispatch shortcut intent and cancel browser default if consumed.
  case shell_rule.intent(keystroke, presence) {
    None -> Nil
    Some(intent) -> {
      cancel(event, intent)
      dispatch(Pressed(intent))
    }
  }
}

// Cancels the browser's action for the two toggles.
fn cancel(event: Dynamic, intent: Intent) -> Nil {
  case shell_rule.cancels(intent) {
    shell_rule.Cancelled -> ffi_dom.prevent_default(event)
    shell_rule.Untouched -> Nil
  }
}

/// Decodes key, code, modifier flags, and repetition state from keydown event.
fn heard() -> decode.Decoder(
  #(
    String,
    String,
    shell_rule.Modifiers,
    shell_rule.Composition,
    shell_rule.Prevention,
    shell_rule.Repetition,
  ),
) {
  use key <- decode.field("key", decode.string)
  use code <- decode.field("code", decode.string)
  use meta <- decode.field("metaKey", modifier())
  use ctrl <- decode.field("ctrlKey", modifier())
  use alt <- decode.field("altKey", modifier())
  use shift <- decode.field("shiftKey", modifier())
  use composing <- decode.field("isComposing", composition())
  use handled <- decode.field("defaultPrevented", prevention())
  use repeating <- decode.field("repeat", repetition())
  decode.success(#(
    key,
    code,
    shell_rule.Modifiers(meta:, ctrl:, alt:, shift:),
    composing,
    handled,
    repeating,
  ))
}

/// Decodes boolean modifier state into Held or Free variant.
fn modifier() -> decode.Decoder(shell_rule.Modifier) {
  decode.map(decode.bool, fn(down) {
    case down {
      True -> shell_rule.Held
      False -> shell_rule.Free
    }
  })
}

/// Decodes IME composition state flag into Composing or Settled.
fn composition() -> decode.Decoder(shell_rule.Composition) {
  decode.map(decode.bool, fn(composing) {
    case composing {
      True -> shell_rule.Composing
      False -> shell_rule.Settled
    }
  })
}

/// Decodes defaultPrevented event flag into Handled or Unhandled.
fn prevention() -> decode.Decoder(shell_rule.Prevention) {
  decode.map(decode.bool, fn(prevented) {
    case prevented {
      True -> shell_rule.Prevented
      False -> shell_rule.Unhandled
    }
  })
}

/// Decodes repeat key flag into Repeating or Fresh.
fn repetition() -> decode.Decoder(shell_rule.Repetition) {
  decode.map(decode.bool, fn(repeating) {
    case repeating {
      True -> shell_rule.Repeating
      False -> shell_rule.Fresh
    }
  })
}

// Where the key was pressed, from the nodes the event passed through. At the
// document an event's target is the outermost shadow host, so the page's own
// composer and approval cards would look like one element; the composed path
// has every node from the focused one outward, shadow trees included. Each is
// read for the three facts the rule needs, and the rule decides.
fn target_of(event: Dynamic) -> shell_rule.Target {
  ffi_dom.composed_path(event)
  |> list.map(step)
  |> shell_rule.target
}

/// Inspects DOM element to extract tag name and approval/editing attributes.
fn step(node: ffi_dom.Element) -> shell_rule.Step {
  shell_rule.Step(
    tag: result.unwrap(ffi_dom.tag_name(node), ""),
    approvals: case ffi_dom.attribute(node, "data-loom-approvals") {
      Ok(_) -> shell_rule.Marked
      Error(Nil) -> shell_rule.Unmarked
    },
    editing: case ffi_dom.is_content_editable(node) {
      Ok(True) -> shell_rule.Editable
      Ok(False) | Error(Nil) -> shell_rule.Fixed
    },
  )
}

/// Decodes strand focus marker attribute from clicked element.
fn marker() -> decode.Decoder(Msg) {
  use value <- decode.subfield(
    ["target", "dataset", "loomFocus"],
    decode.string,
  )

  // Parse target strand card index and reveal flag.
  case shell_rule.relay(value) {
    Ok(relay) -> decode.success(Relayed(relay))
    Error(Nil) ->
      decode.failure(
        Relayed(shell_rule.Relay(card: 0, reveal: shell_rule.Keep)),
        "a strand marker",
      )
  }
}

/// Decodes navigation clicks inside drawer that dismiss the mobile overlay.
fn row() -> decode.Decoder(Msg) {
  use event <- decode.then(decode.dynamic)
  let path =
    ffi_dom.composed_path(event)
    |> list.filter_map(fn(node) {
      use tag <- result.map(ffi_dom.tag_name(node))
      let class = ffi_dom.attribute(node, "class") |> result.unwrap("")
      shell_rule.Pressed(tag:, class:)
    })

  // Dismiss drawer when click targets a navigation door element.
  case shell_rule.presses_door(path) {
    True -> decode.success(DrawerDismissed)
    False -> decode.failure(DrawerDismissed, "a press on a sidebar door")
  }
}

/// Renders column collapse toggle button in shell top bar.
fn button(model: Model, region: Region) -> Element(Msg) {
  // Render toggle button only when region has button enabled.
  case shell_rule.has_button(model.sidebar, region) {
    False -> element.none()
    True -> {
      let state = region_state(model, region)
      html.button(
        [
          attribute.type_("button"),
          attribute.class("shell-toggle"),
          button_class(region),
          attribute.aria_label(shell_rule.label(region, state)),
          attribute.title(shell_rule.title(region, state)),
          attribute.aria("keyshortcuts", shell_rule.shortcuts(region)),
          attribute.aria_expanded(state == shell_rule.Open),
          event.on_click(Toggled(region)),
        ],
        toggle_face(region),
      )
    }
  }
}

// What a toggle draws: its icon and the visible key hint beside it. The
// hint sits on the side facing the centre, so the icon stays at the edge of
// the bar. Both are decoration, since the button's label and its
// `aria-keyshortcuts` are what assistive technology reads.
/// Constructs icon and keyboard shortcut hint decoration for column toggle button.
fn toggle_face(region: Region) -> List(Element(Msg)) {
  let icon =
    html.span([attribute.class("toggle-icon"), attribute.aria_hidden(True)], [])
  let hint =
    html.kbd([attribute.class("toggle-hint"), attribute.aria_hidden(True)], [
      html.text(shell_rule.hint(region)),
    ])

  // Arrange icon and shortcut hint according to column placement.
  case region {
    shell_rule.Sidebar -> [icon, hint]
    shell_rule.Panel -> [hint, icon]
  }
}

/// Renders switcher search shortcut chip button in top bar.
fn search_chip(model: Model) -> Element(Msg) {
  case shell_rule.has_search(model.sidebar) {
    False -> element.none()
    True ->
      html.button(
        [
          attribute.type_("button"),
          attribute.class("bar-search"),
          attribute.attribute(
            switcher_rule.summon_attribute,
            switcher_rule.summon_value,
          ),
          attribute.aria_label("Search sessions and pages"),
          attribute.title("Search sessions and pages"),
          attribute.aria("keyshortcuts", "Control+K Meta+K"),
        ],
        [
          html.span([attribute.class("bar-search-word")], [html.text("Search")]),
          html.kbd(
            [attribute.class("bar-search-hint"), attribute.aria_hidden(True)],
            [html.text("⌘K")],
          ),
        ],
      )
  }
}

// The Theme button: a real button drawn as a ghost button with the word
// "Theme", as the final design draws it. Its label says what pressing it does,
// including which theme the page shows. The label is fixed words from the rule
// and holds nothing from the session.
/// Renders color theme cycling toggle button in top bar.
fn theme_button(model: Model) -> Element(Msg) {
  html.button(
    [
      attribute.type_("button"),
      attribute.class("shell-theme"),
      attribute.aria_label(layout_rule.label(model.theme)),
      attribute.title(layout_rule.label(model.theme)),
      event.on_click(ThemeCycled),
    ],
    [html.text("Theme")],
  )
}

fn button_class(region: Region) -> attribute.Attribute(Msg) {
  case region {
    shell_rule.Sidebar -> attribute.class("toggle-sidebar")
    shell_rule.Panel -> attribute.class("toggle-panel")
  }
}

// A column: the wrapper around its slot. A closed one is `inert`, which
// takes its whole subtree, the slotted content included, out of the tab
// order and away from assistive technology, and the stylesheet gives it no
// width and no paint. The sidebar's wrapper is not drawn when the page has
// no sidebar. The panel's wrapper holds the tab bar above the slot, so the
// tabs leave the tab order with the panes when the panel is closed.
/// Renders side column container with assigned named slot content.
fn column(model: Model, region: Region) -> Element(Msg) {
  case shell_rule.has_button(model.sidebar, region) {
    False -> element.none()
    True ->
      html.div(column_attributes(model, region), case region {
        shell_rule.Sidebar -> [
          component.named_slot(slot(region), [event.on("click", row())], []),
        ]
        shell_rule.Panel -> [
          tab_bar(model),
          html.div([attribute.class("panel-body")], [
            component.named_slot(
              slot(region),
              [event.on("click", marker())],
              [],
            ),
          ]),
        ]
      })
  }
}

/// Constructs responsive attributes and inertness flags for side columns.
fn column_attributes(
  model: Model,
  region: Region,
) -> List(attribute.Attribute(Msg)) {
  let base = [attribute.class("region"), region_class(region)]
  let state = region_state(model, region)

  // Configure drawer and accessibility inert state based on column visibility.
  case shell_rule.reach(state) {
    shell_rule.Reachable ->
      case region, model.frame {
        shell_rule.Sidebar, shell_rule.Narrow -> [
          attribute.class("drawer"),
          ..base
        ]
        _, _ -> base
      }
    shell_rule.Unreachable -> [
      attribute.class("closed"),
      attribute.attribute("inert", ""),
      ..base
    ]
  }
}

fn region_class(region: Region) -> attribute.Attribute(Msg) {
  case region {
    shell_rule.Sidebar -> attribute.class("region-sidebar")
    shell_rule.Panel -> attribute.class("region-panel")
  }
}

fn slot(region: Region) -> String {
  case region {
    shell_rule.Sidebar -> "left"
    shell_rule.Panel -> "right"
  }
}

/// The panel's tab bar: one real button per tab, the shown one marked
/// pressed, with Insights first on a page that offers it. The words are fixed by
/// the rule; the Strands tab's badge is a number the server wrote, drawn beside
/// the label and named in the button's own label, since the number alone says
/// nothing to a screen reader.
fn tab_bar(model: Model) -> Element(Msg) {
  html.nav(
    [attribute.class("panel-tabs"), attribute.aria_label("Panel views")],
    list.map(shell_rule.bar(model.evolution, model.insights), tab_button(
      model,
      _,
    )),
  )
}

/// Renders an individual panel tab selector button with badge indicators.
fn tab_button(model: Model, tab: Tab) -> Element(Msg) {
  let shown = model.layout.tab == tab

  // Format aria-pressed state as string boolean.
  let pressed = case shown {
    True -> "true"
    False -> "false"
  }

  // Generate badge element for tabs requiring operator decision attention.
  let badge = case
    tab,
    shell_rule.badge(model.needing),
    shell_rule.badge(model.proposals),
    option.then(model.evolution, fn(count) { shell_rule.badge(count) })
  {
    shell_rule.Strands, Some(count), _, _ -> [
      html.span([attribute.class("tab-badge"), attribute.aria_hidden(True)], [
        html.text(count),
      ]),
    ]

    // The Session tab holds the proposals review, so its badge is the pending
    // count and the tab press is the link to it. It is drawn in the quiet
    // signal colour, not the danger colour of a strand that needs a decision.
    shell_rule.Session, _, Some(count), _ -> [
      html.span(
        [
          attribute.class("tab-badge"),
          attribute.class("tab-badge-proposals"),
          attribute.aria_hidden(True),
        ],
        [html.text(count)],
      ),
    ]

    // The Evolution tab's badge is the candidates and selections waiting for a
    // person, in the same quiet signal colour as the proposals' badge.
    shell_rule.Evolution, _, _, Some(count) -> [
      html.span(
        [
          attribute.class("tab-badge"),
          attribute.class("tab-badge-proposals"),
          attribute.aria_hidden(True),
        ],
        [html.text(count)],
      ),
    ]

    _, _, _, _ -> []
  }

  // Format accessible button label text for tab.
  let words = case tab {
    shell_rule.Strands -> shell_rule.strands_words(model.needing)
    shell_rule.Session -> proposals_rule.session_words(model.proposals)
    shell_rule.Evolution ->
      shell_rule.evolution_words(option.unwrap(model.evolution, 0))
    _ -> shell_rule.tab_label(tab)
  }

  html.button(
    [
      attribute.type_("button"),
      attribute.class("panel-tab"),
      attribute.aria_pressed(pressed),
      attribute.aria_label(words),
      event.on_click(Chosen(tab)),
    ],
    [html.text(shell_rule.tab_label(tab)), ..badge],
  )
}
