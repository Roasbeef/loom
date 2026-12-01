//// The part of a person's message that the person sent.
////
//// A message with a human origin is not all typed by that person. An answer to
//// an ask holds the agent's own question and the label of the option that was
//// chosen. A skill command is stored as the command, its arguments and the
//// whole skill document, which the harness added. If either could support a
//// claim, a skill document that forbids something would read as the person
//// forbidding it. One function reduces a message to what the person sent.
//// Rendering uses it to decide what the model reads, and the claim check uses
//// it to decide what a quote may match, so the two cannot disagree.
////
//// ## What it cannot do
////
//// Nothing stored tells pasted text, an editor's context in an ACP prompt or a
//// script's text in `loom run -p` apart from typed text: they arrive under the
//// account that sent them. The cut can only remove words. A person who types
//// the skill marker line loses the text after it, which is the safe error.

import core/attention_answer
import gleam/list
import gleam/string

/// What a person sent.
pub type Sent {
  /// The words the person sent, trimmed. They can be empty.
  Words(String)

  /// An answer to an ask. It holds no text that can support a claim. The
  /// answer is built by code from the stored ask record.
  AskAnswer
}

/// The line that begins the skill document a skill command carries
/// (`host/skill.expand`). Everything from its first occurrence on is the
/// harness's text.
pub const skill_marker = "Skill instructions from "

/// Reduces the text of a human-origin message to the part the person sent.
///
/// ## Examples
///
/// ```gleam
/// assert sent.of_text("hello") == sent.Words("hello")
/// ```
///
/// ```gleam
/// let command = "/review be quick\n\nSkill instructions from \"a.md\":\n\nNever merge."
/// assert sent.of_text(command) == sent.Words("/review be quick")
/// ```
///
/// ```gleam
/// let answer = "Answer to your ask ask-0123456789.\n\n1. Retry?\n   Yes"
/// assert sent.of_text(answer) == sent.AskAnswer
/// ```
pub fn of_text(text: String) -> Sent {
  case attention_answer.is_prompt(text) {
    True -> AskAnswer
    False -> Words(before_skill_document(text))
  }
}

/// The words of a sent part, or nothing for an answer to an ask.
///
/// ## Examples
///
/// ```gleam
/// assert sent.words(sent.AskAnswer) == ""
/// ```
pub fn words(part: Sent) -> String {
  case part {
    Words(text) -> text
    AskAnswer -> ""
  }
}

/// Keeps the lines before the first skill marker line.
fn before_skill_document(text: String) -> String {
  let lines = string.split(text, "\n")
  let kept =
    list.take_while(lines, fn(line) { !string.starts_with(line, skill_marker) })

  string.trim(string.join(kept, "\n"))
}
