//// The strand panel: the right-hand column, a tabbed panel of seven panes,
//// the Insights, Strands, Changes, Session, Trace, Notes and Evolution tabs, with
//// the advisor's pending nudges drawn under them.
////
//// The panel is the page's last child (`view/shell`). It is an `aside` whose
//// children retain the original four panes and nudge region in the same order, so
//// no pane's place depends on what another holds, and then the advisor's
//// pending nudges, drawn by `view/nudges` as a section of their own under
//// the panes. The nudge card is not a pane: the tab rules hide a tab's
//// siblings, and the card belongs to none of them, so it shows whichever
//// tab is chosen — the queue is the advisor's, not a view of one pane's
//// data — and Notes and then Evolution are appended after it, so the paths the
//// panes hold (`component.strip_path`, `component.invite_path`) do not move.
//// The Evolution pane is the operator's: an observer's page passes
//// `element.none()` there, and the shell draws the tab only on a page that
//// carries the `evolution` attribute (`view/shell`). Its
//// visibility is the column's: the card is on screen while the panel is
//// open except on Notes, is hidden with the column when the reader closes it, and below
//// 980px the stylesheet hides it so the narrow row of cards is left alone
//// (the cost is recorded in protocol-change/051's addendum of 2026-10-02).
////
//// The Insights pane (`view/insights_view.tab`, protocol-change/135) is the last
//// child of the panel in the document, so no path above it moves
//// (`component.insights_path`), and the first tab on the shell's bar. A page that
//// does not hold the capability passes `element.none()`, and then the shell draws
//// no tab and the panel is what it was.
////
//// The Strands pane is the panel's first child. Its title comes first and the
//// strip's list second, and the list's `ul` is the path
//// `component.strip_path` names, so nothing may be placed between the title
//// and the list. While a strand other than `main` is in focus the pane's
//// third child is that strand's own view (`view/strand_detail`), and the pane
//// carries the class `detailed`, which the stylesheet reads to hide the title
//// and the list: the detail replaces them on screen and the list stays in the
//// page, because the marker relay clicks a card and the cards must exist to be
//// clicked. Notes owns only read and local presentation handlers, and
//// the panel carries no control that decides anything: a card that needs a
//// decision says so in its status line, and the approval card that answers it
//// stays in the dock, above the composer, where its rules hold
//// (docs/design-notes/web-design.md, section 6.1).
////
//// The pane's last child is the live rail, "Lifted from this session"
//// (`view/lifted`). It is last in the document so that the paths above it do
//// not move, and first on screen: the pane is a flex column and the
//// stylesheet orders the rail above the title. That puts the rail where a
//// reader looks first without changing the tab model or the paths the socket
//// admits. At 980px and up the stylesheet goes further and draws the rail above the
//// shell's tab bar, on every tab, as the final design draws the live mode's
//// column; the boxes between the two take no box of their own
//// (`web_client.css`, the session page's wide column). Like the nudge card it draws `element.none()` when it has nothing,
//// so the pane's child list keeps one length.
////
//// The title counts the strands the list holds, as text the component
//// computed from the strip (`strip.count`). No attribute here is built from
//// session text.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html

/// The panel around the four panes and the advisor's pending nudges,
/// the first pane being `strands` under a title saying how many strands
/// it lists.
///
/// With no strand listed the title is the word alone, so a page that has not
/// yet captured a session does not say "Strands · 0". `detail` is the view of
/// the strand in focus, when it has one, and the pane hides its title and list
/// while it is drawn. `changes` and `session` are whole panes, drawn by their
/// own modules; `trace` follows `session`, so the Session pane's path does not
/// move (`view/trace`). `nudges` is the advisor's pending-nudge card
/// (`view/nudges`), drawn under the panes on every tab, or
/// `element.none()` when nothing is waiting — which keeps the aside's child
/// list one length, so no handler's path moves when a nudge lands.
///
/// `insights` is the Insights pane, drawn last in the document, or
/// `element.none()` on a page that holds no capability for it.
///
/// ## Examples
///
/// ```gleam
/// // panel.view(strip.count(strip), strip.view(strip, focus), None, changes.view(board), session, trace.view(trace), nudges.view(board), commentary, lifted.view(rail), notes, evolution, insights)
/// ```
pub fn view(
  count: Int,
  strands: Element(message),
  detail: Option(Element(message)),
  changes: Element(message),
  session: Element(message),
  trace: Element(message),
  nudges: Element(message),
  commentary: Element(message),
  rail: Element(message),
  notes: Element(message),
  evolution: Element(message),
  insights: Element(message),
) -> Element(message) {
  html.aside(
    [
      attribute.class("panel"),
      attribute.aria_label("Strand panel"),
      attribute.attribute("slot", "right"),
    ],
    [
      html.section(
        list.append(
          [
            attribute.class("pane"),
            attribute.class("pane-strands"),
            attribute.aria_label("Strands"),
          ],
          case detail {
            Some(_) -> [attribute.class("detailed")]
            None -> []
          },
        ),
        [
          html.h2([attribute.class("panel-title")], [html.text(title(count))]),
          strands,
          case detail {
            Some(detail) -> detail
            None -> element.none()
          },
          commentary,
          rail,
        ],
      ),
      changes,
      session,
      trace,
      nudges,
      notes,
      evolution,
      insights,
    ],
  )
}

/// The Strands pane's title for `count` strands.
///
/// ## Examples
///
/// ```gleam
/// assert panel.title(0) == "Strands"
/// assert panel.title(3) == "Strands · 3"
/// ```
pub fn title(count: Int) -> String {
  case count {
    0 -> "Strands"
    _ -> "Strands · " <> int.to_string(count)
  }
}
