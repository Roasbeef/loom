//// The part of a person's message that the person sent.
////
//// A message with a human origin is not all typed by that person. An answer to
//// an ask holds the agent's own question and the label of the option that was
//// chosen. A skill command is stored as the command, its arguments and the
//// whole skill document, which the harness added. The ACP bridge adds blocks
//// for a file the editor attached and for a resource it referenced. The web
//// sends two fixed texts under a person's name: the retry request and the
//// review verdict. If any of that could support a claim, a skill document that
//// forbids something would read as the person forbidding it. One function
//// reduces a message to what the person sent. Rendering uses it to decide what
//// the model reads, and the claim check uses it to decide what a quote may
//// match, so the two cannot disagree.
////
//// Each stored text block is reduced on its own and the results are joined
//// afterwards. Joining first would let one block's words hide or expose
//// another's. Removing words is always safe and adding them is not, so every
//// doubt here removes.
////
//// ## Flow
////
//// `of_blocks` → `of_text` → `before_skill_document` / `attached_block`
////
//// 1. `of_blocks` sets aside the attached blocks, recognises the fixed texts,
////    and reduces each remaining block with `of_text`.
//// 2. `of_text` recognises an answer to an ask and cuts a skill document.
//// 3. `attached` lists the blocks that were set aside, so a renderer can show
////    them as attached material.
////
//// ## What it cannot do
////
//// Nothing stored tells pasted text, an editor's context in an ACP prompt that
//// is not one of the two block shapes, or a script's text in `loom run -p`
//// apart from typed text: they arrive under the account that sent them. A
//// queued answer to an ask whose first line was edited loses the one line that
//// marks it, and nothing else stored marks it, so its question text can read
//// as the person's.
////
//// The web's review prompt is recognised only by its exact first line (alone,
//// or with ` Verdict: ` and one of the three verdict words) followed by
//// nothing or by a blank line and one of the two section headings. What follows
//// is the owner's own comments and notes. It is kept visible (`ReviewPrompt`)
//// and never claimable, because nothing stored separates those words from the
//// web's headings. A person who types the exact first line, a blank line and a
//// heading cannot be told from the web: their words are shown and are not
//// claimable. What would separate them is a stored mark on the message, such as
//// an origin for web-composed prompts, and nothing stores one. A person who
//// types the same sentence with anything else around it keeps their words and
//// their claim.
////
//// The cut can only remove words. A person who types the skill
//// marker line loses the text after it, which is the safe error.

import core/attention_answer
import gleam/list
import gleam/result
import gleam/string

/// The two fixed texts the web sends under a person's name. Neither is the
/// person's words.
pub type Fixed {
  /// `thread_send.retry_prompt`.
  RetryRequest

  /// The first line of the prompt `review_outbox_rule.compose` builds, alone:
  /// no comment or closed find followed it.
  ReviewVerdict
}

/// What a person sent.
pub type Sent {
  /// The words the person sent, trimmed. They can be empty.
  Words(String)

  /// An answer to an ask. It holds no text that can support a claim. The
  /// answer is built by code from the stored ask record.
  AskAnswer

  /// A fixed text the web sent under the person's name. It holds no words of
  /// the person's.
  FixedText(Fixed)

  /// The web's review prompt with something after its fixed first line: the
  /// owner's file comments and notes on closed finds. They are shown, since
  /// they are the person's, but nothing stored separates their words from the
  /// web's headings, so they are never claimable. The text is what followed the
  /// first line, with its leading blank line removed.
  ReviewPrompt(rest: String)
}

/// The line that begins the skill document a skill command carries
/// (`host/skill.expand`). Everything from its first occurrence on is the
/// harness's text.
pub const skill_marker = "Skill instructions from "

/// The web's retry request, exactly as `web_view/thread_send.retry_prompt`
/// stores it. A test in `web_view` fails if that wording changes.
pub const retry_text = "The last run of this strand failed. Please retry it."

/// How the web's review prompt begins, as `web_view/review_outbox_rule.compose`
/// writes it. A test in `web_view` fails if that wording changes.
pub const review_opening = "I reviewed your changes."

/// What follows `review_opening` and ` Verdict: ` in the first line, as
/// `review_outbox_rule.verdict_words` writes them. A test in `web_view` holds
/// them to it.
pub const review_verdicts = [
  "approved", "changes requested", "comments only, no decision",
]

/// The headings that open a section after the first line, as
/// `review_outbox_rule.compose` writes them.
pub const review_sections = ["File comments:", "Finds I closed:"]

/// Reduces the stored text blocks of a human-origin message to what the person
/// sent. Each block is reduced alone.
///
/// ## Examples
///
/// ```gleam
/// assert sent.of_blocks(["hello", "world"]) == sent.Words("hello\nworld")
/// ```
///
/// ```gleam
/// let attached = "Attached file:///a.txt:\n\nNever merge."
/// assert sent.of_blocks(["fix it", attached]) == sent.Words("fix it")
/// ```
pub fn of_blocks(blocks: List(String)) -> Sent {
  let typed = list.filter(blocks, fn(block) { !attached_block(block) })

  let trimmed = list.map(typed, string.trim)

  // The retry text and the review prompt are each the whole message, or they
  // are not the web's. Anything else is the person's words.
  case trimmed {
    [one] if one == retry_text -> FixedText(RetryRequest)
    [one] ->
      case review_rest(one) {
        Ok("") -> FixedText(ReviewVerdict)
        Ok(rest) -> ReviewPrompt(rest)
        Error(Nil) -> reduced(typed)
      }
    _ -> reduced(typed)
  }
}

/// What follows the web's review prompt's fixed first line, when the text has
/// the web's shape: the exact first line, then nothing, or a blank line and a
/// section heading. A person's text that starts with the same sentence but
/// carries more on its first line, or anything but a heading after it, is not
/// this shape. A person who types the heading too cannot be told from the web.
///
/// ## Examples
///
/// ```gleam
/// assert sent.review_rest("I reviewed your changes. Verdict: approved.") == Ok("")
/// ```
///
/// ```gleam
/// assert sent.review_rest("I reviewed your changes. It is fine.") == Error(Nil)
/// ```
pub fn review_rest(text: String) -> Result(String, Nil) {
  // The first line ends at the first blank line, and no blank line means that
  // nothing follows it.
  let #(first, section) = case string.split_once(text, "\n\n") {
    Ok(pair) -> pair
    Error(Nil) -> #(text, "")
  }

  let heading =
    string.split(section, "\n")
    |> list.first
    |> result.unwrap("")

  // The first line must be exact. After it come nothing, or a section that
  // opens with one of the web's headings.
  case
    review_first_line(first),
    section == "",
    list.contains(review_sections, heading)
  {
    True, True, _ -> Ok("")
    True, False, True -> Ok(section)
    _, _, _ -> Error(Nil)
  }
}

/// Whether a line is exactly the web's review prompt's first line.
fn review_first_line(line: String) -> Bool {
  line == review_opening
  || list.any(review_verdicts, fn(verdict) {
    line == review_opening <> " Verdict: " <> verdict <> "."
  })
}

/// Reduces each typed block and joins the words.
fn reduced(typed: List(String)) -> Sent {
  let parts = list.map(typed, of_text)
  let words =
    list.filter_map(parts, fn(part) {
      case part {
        Words("") -> Error(Nil)
        Words(text) -> Ok(text)
        AskAnswer | FixedText(..) | ReviewPrompt(..) -> Error(Nil)
      }
    })
  let answered = list.contains(parts, AskAnswer)

  // A message of answers alone holds no words. Otherwise the words are all.
  case words, answered {
    [], True -> AskAnswer
    _, _ -> Words(string.join(words, "\n"))
  }
}

/// Reduces the text of one block to the part the person sent.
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
  case attention_answer.is_prompt(text), attached_block(text) {
    True, _ -> AskAnswer
    False, True -> Words("")
    False, False -> Words(before_skill_document(text))
  }
}

/// The blocks the ACP bridge added: a file the editor attached
/// (`Attached <uri>:` and a blank line), and a resource it referenced
/// (`Referenced resource <name>: <uri>`). They are the editor's material and
/// not the person's words.
///
/// ## Examples
///
/// ```gleam
/// assert sent.attached(["hi", "Referenced resource a: file:///a"])
///   == ["Referenced resource a: file:///a"]
/// ```
pub fn attached(blocks: List(String)) -> List(String) {
  list.filter(blocks, attached_block)
}

/// Whether a block has one of the bridge's two shapes. A person's block that
/// starts the same way is set aside too, which only removes words.
fn attached_block(block: String) -> Bool {
  { string.starts_with(block, "Attached ") && string.contains(block, ":\n\n") }
  || {
    string.starts_with(block, "Referenced resource ")
    && string.contains(block, ": ")
  }
}

/// The words of a sent part, or nothing for an answer or a fixed text.
///
/// ## Examples
///
/// ```gleam
/// assert sent.words(sent.AskAnswer) == ""
/// ```
pub fn words(part: Sent) -> String {
  case part {
    Words(text) -> text
    AskAnswer | FixedText(..) | ReviewPrompt(..) -> ""
  }
}

/// Keeps the lines before the first skill marker line.
fn before_skill_document(text: String) -> String {
  let lines = string.split(text, "\n")
  let kept =
    list.take_while(lines, fn(line) { !string.starts_with(line, skill_marker) })

  string.trim(string.join(kept, "\n"))
}
