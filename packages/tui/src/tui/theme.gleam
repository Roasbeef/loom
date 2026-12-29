//// The Loom terminal palette.
////
//// The client uses an industrial control-room vocabulary: graphite fields,
//// a periwinkle focus colour for operator actions, amber only for
//// what is waiting on a person, and cold cyan for live agent output. The terminal remains legible when true colour is unavailable
//// because structure never depends on colour alone.

import etui/style

/// The background shared by the header and command rail.
pub const graphite = style.Rgb(24, 27, 31)

/// The selected row in an agent workspace.
pub const raised = style.Rgb(37, 48, 63)

/// Advisor-authored context has its own semantic accent.
pub const advisor = style.Rgb(192, 166, 245)

/// The foreground shared by the header and command rail.
pub const paper = style.Rgb(231, 237, 245)

/// The subtle background identifying user-authored transcript blocks.
pub const user_background = style.Rgb(38, 34, 29)

/// Operator-controlled actions, prompts and the focused row.
pub const signal = style.Rgb(138, 164, 255)

/// Something is waiting on a person. This is the only use of amber, so that
/// amber anywhere on the screen means the same thing.
pub const attention = style.Rgb(255, 189, 105)

/// Agent output and live activity.
pub const current = style.Rgb(110, 219, 232)

/// Structural dividers, deliberately quieter than readable annotations.
pub const divider = style.Rgb(60, 74, 91)

/// Secondary annotations and inactive controls.
pub const quiet = style.Rgb(160, 171, 184)

/// The footer's grey: `quiet` lifted for legibility against a dark
/// terminal at a glance.
pub const muted = style.Rgb(170, 176, 182)

/// Failures and refused actions.
pub const danger = style.Rgb(255, 142, 155)

/// Added source in a structured edit preview.
pub const added = style.Rgb(142, 214, 161)

/// The subdued background behind added source.
pub const added_bg = style.Rgb(24, 52, 35)

/// The subdued background behind removed source.
pub const removed_bg = style.Rgb(57, 27, 31)

/// A bold signal style for the Loom mark and command names.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled("/model", theme.signal_bold())
/// ```
pub fn signal_bold() -> style.Style {
  style.new(signal, style.Default, style.bold())
}

/// The mark and words of something waiting on a person.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled("◆", theme.attention_bold())
/// ```
pub fn attention_bold() -> style.Style {
  style.new(attention, style.Default, style.bold())
}

/// A bold "needs you" value on the shared modal background.
pub fn overlay_attention() -> style.Style {
  style.new(attention, graphite, style.bold())
}

/// A bold current style for assistant labels.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled("◆", theme.current_bold())
/// ```
pub fn current_bold() -> style.Style {
  style.new(current, style.Default, style.bold())
}

/// Inline code inside prose: the cold current hue, unbolded.
///
/// A code span used to be painted in `paper` with no modifier, which is
/// exactly the prose style, so a symbol name was indistinguishable from the
/// sentence around it. The hue separates the two without a background, which
/// would otherwise break up a wrapped paragraph into shaded fragments.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled("next_action", theme.inline_code())
/// ```
pub fn inline_code() -> style.Style {
  style.new(current, style.Default, style.none())
}

/// A readable annotation style for metadata.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled("thinking", theme.quiet_text())
/// ```
pub fn quiet_text() -> style.Style {
  style.new(quiet, style.Default, style.none())
}

/// The footer's text: the same quiet hue as the transcript's asides, one
/// step brighter and never dimmed, because the footer is read at a glance
/// against the terminal's own background and dim grey on black was
/// falling below what a glance can pick up.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled(" in 12k · out 678 ", theme.footer_text())
/// ```
pub fn footer_text() -> style.Style {
  style.new(muted, style.Default, style.none())
}

/// A quiet modal label whose background keeps its full terminal intensity.
///
/// Dim is useful on the ordinary transcript, but several terminals apply it
/// to the complete cell and visibly darken modal backgrounds.
pub fn overlay_quiet() -> style.Style {
  style.new(quiet, graphite, style.none())
}

/// A bold operator action on the shared modal background.
pub fn overlay_signal() -> style.Style {
  style.new(signal, graphite, style.bold())
}

/// A bold live value on the shared modal background.
pub fn overlay_current() -> style.Style {
  style.new(current, graphite, style.bold())
}

/// Ordinary modal text on the shared modal background.
pub fn overlay_plain() -> style.Style {
  style.new(paper, graphite, style.none())
}

/// A red failure style for refused commands and transport faults.
///
/// ## Examples
///
/// ```gleam
/// span.span_styled("refused", theme.danger_text())
/// ```
pub fn danger_text() -> style.Style {
  style.new(danger, style.Default, style.bold())
}

/// A green success mark for completed tool activity.
pub fn success_text() -> style.Style {
  style.new(added, style.Default, style.bold())
}

/// A readable added-line style for unified diffs.
pub fn diff_added() -> style.Style {
  style.new(added, added_bg, style.none())
}

/// A readable removed-line style for unified diffs.
pub fn diff_removed() -> style.Style {
  style.new(danger, removed_bg, style.none())
}
