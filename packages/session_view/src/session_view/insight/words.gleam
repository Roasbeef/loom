//// Word-level checks that several insight steps share: whitespace
//// normalization for quotes, and the check for text that says what a person
//// decided.
////
//// A fact written by a model may not say what a person asked for, chose,
//// approved or limited, because a reader would take an agent's choice for the
//// person's. Such a statement belongs in a claim, which names a message and
//// quotes it. This module decides whether a model-written text makes that
//// kind of statement. The check is broad on purpose. It trips on any text with
//// both a word for a person and a word for a decision, in any order, because
//// a narrower word order would miss "the merge was approved by the owner". It
//// also trips on harmless text such as "the page the user requested", and the
//// callers count both kinds so the cost stays visible.
////
//// ## Flow
////
//// `decides_for_person` → `tokens` → `has_strong` / `has_decision`
////
//// 1. `tokens` lowercases the text and splits it into words.
//// 2. `has_strong`, `has_weak` and `has_decision` each look for one kind of word, and
////    `decides_for_person` combines them.
////
//// The text is lowercased and split into words at anything that is not a
//// letter or digit. Words from outside ASCII count as letters, so a name in
//// another script is one word.

import gleam/list
import gleam/string

/// Collapses every run of whitespace to one space and trims the ends. Quotes
/// are compared in this form, so a line break in the record does not make a
/// correct quote fail.
///
/// ## Examples
///
/// ```gleam
/// assert words.normalize("  a\n\n  b\tc ") == "a b c"
/// ```
pub fn normalize(text: String) -> String {
  text
  |> string.replace("\r", " ")
  |> string.replace("\n", " ")
  |> string.replace("\t", " ")
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
  |> string.join(" ")
}

/// Whether `quote` occurs in `haystack` once both are whitespace-normalized.
/// An empty quote occurs nowhere.
///
/// ## Examples
///
/// ```gleam
/// assert words.contains_quote("one  two\nthree", "two three")
/// ```
///
/// ```gleam
/// assert !words.contains_quote("one two", "")
/// ```
pub fn contains_quote(haystack: String, quote: String) -> Bool {
  case normalize(quote) {
    "" -> False
    needle -> string.contains(normalize(haystack), needle)
  }
}

/// The lowercase words of a text. Zero-width and other format characters are
/// ignored first, so they can neither split a word nor join two. Then the
/// text splits at ASCII punctuation and space and at the Unicode punctuation
/// and space blocks (U+00A0 to U+00BF, U+2000 to U+206F, U+2E00 to U+2E7F,
/// U+3000 to U+303F and the fullwidth punctuation). Curly apostrophes are
/// punctuation, so they split like the straight one. Any other codepoint
/// outside ASCII counts as a letter.
///
/// ## Examples
///
/// ```gleam
/// assert words.tokens("The owner's OK!") == ["the", "owner", "s", "ok"]
/// ```
///
/// ```gleam
/// assert words.tokens("own\u{200B}er\u{2019}s") == ["owner", "s"]
/// ```
pub fn tokens(text: String) -> List(String) {
  text
  |> string.lowercase
  |> string.to_utf_codepoints
  |> list.filter(fn(codepoint) {
    !ignorable(string.utf_codepoint_to_int(codepoint))
  })
  |> list.fold(#([], []), fn(state, codepoint) {
    let #(done, current) = state

    // A word character extends the current word. Anything else ends it.
    case word_character(string.utf_codepoint_to_int(codepoint)) {
      True -> #(done, [codepoint, ..current])
      False -> #(close(current, done), [])
    }
  })
  |> fn(state) { close(state.1, state.0) }
  |> list.reverse
}

/// Ends the word being collected.
fn close(current: List(UtfCodepoint), done: List(String)) -> List(String) {
  case current {
    [] -> done
    _ -> [string.from_utf_codepoints(list.reverse(current)), ..done]
  }
}

/// Codepoints that draw nothing: zero-width spaces and joiners, direction
/// marks, the word joiner and invisible operators, the byte-order mark, the
/// soft hyphen and variation selectors.
fn ignorable(n: Int) -> Bool {
  n == 0xAD
  || n == 0x180E
  || n == 0xFEFF
  || { n >= 0x200B && n <= 0x200F }
  || { n >= 0x202A && n <= 0x202E }
  || { n >= 0x2060 && n <= 0x206F }
  || { n >= 0xFE00 && n <= 0xFE0F }
}

/// Whether a codepoint is part of a word.
fn word_character(n: Int) -> Bool {
  case n < 128 {
    True -> { n >= 48 && n <= 57 } || { n >= 97 && n <= 122 }
    False -> !separator(n)
  }
}

/// Whether a codepoint outside ASCII is punctuation or space.
fn separator(n: Int) -> Bool {
  { n >= 0xA0 && n <= 0xBF }
  || n == 0xD7
  || n == 0xF7
  || { n >= 0x2000 && n <= 0x206F }
  || { n >= 0x2E00 && n <= 0x2E7F }
  || { n >= 0x3000 && n <= 0x303F }
  || { n >= 0xFF01 && n <= 0xFF0F }
  || { n >= 0xFF1A && n <= 0xFF20 }
  || { n >= 0xFF3B && n <= 0xFF40 }
  || { n >= 0xFF5B && n <= 0xFF65 }
}

// Words that name the owner or the reader. Any one of these says who decided,
// so each trips the check by itself.
const strong_words = ["owner", "owners", "you", "your", "yours", "yourself"]

// Words for a kind of person. They name a person without saying which, so they
// trip only beside a decision word: "the user requested", not "the user agent".
const weak_words = [
  "user", "users", "human", "humans", "operator", "operators", "person",
  "persons", "people", "maintainer", "maintainers", "reviewer", "reviewers",
]

// The words for what a person does that a model must not write down. Each
// stem is listed with its forms, since a prefix test would also catch
// "directory" and "allowance". The list is a floor and not a wall: a passive
// sentence with no person in it is not caught.
const decision_words = [
  "ask", "asks", "asked", "asking", "want", "wants", "wanted", "wanting", "tell",
  "tells", "told", "telling", "choose", "chooses", "chose", "chosen", "choosing",
  "choice", "choices", "decide", "decides", "decided", "deciding", "decision",
  "decisions", "approve", "approves", "approved", "approving", "approval",
  "approvals", "authorize", "authorizes", "authorized", "authorizing",
  "authorise", "authorises", "authorised", "authorising", "authorization",
  "authorisation", "allow", "allows", "allowed", "allowing", "require",
  "requires", "required", "requiring", "requirement", "requirements", "limit",
  "limits", "limited", "limiting", "direct", "directs", "directed", "directing",
  "request", "requests", "requested", "requesting", "confirm", "confirms",
  "confirmed", "confirming", "confirmation", "accept", "accepts", "accepted",
  "accepting", "acceptance", "agree", "agrees", "agreed", "agreeing",
  "agreement", "reject", "rejects", "rejected", "rejecting", "pick", "picks",
  "picked", "picking", "prefer", "prefers", "preferred", "preferring",
  "preference", "preferences", "say", "says", "said", "saying", "instruct",
  "instructs", "instructed", "instructing", "instruction", "instructions",
  "grant", "grants", "granted", "granting", "permit", "permits", "permitted",
  "permitting", "permission", "permissions", "insist", "insists", "insisted",
  "insisting", "consent", "consents", "consented", "signoff", "goahead",
]

/// Whether a model-written text says what a person decided.
///
/// A strong person word (the owner, you, or the name or id of a principal of
/// the session, matched as a whole word sequence) trips it alone. A weak one
/// (user, human, operator, person, people, maintainer, reviewer) trips it only
/// beside a decision word. Passive wording with no person in it, such as "the
/// merge was approved", is not caught, and section 10 of the design note
/// measures what that costs.
///
/// ## Examples
///
/// ```gleam
/// assert words.decides_for_person("The merge was approved by the owner", [])
/// ```
///
/// ```gleam
/// assert words.decides_for_person("Alice approved the plan", ["Alice"])
/// ```
///
/// ```gleam
/// assert !words.decides_for_person("The agent chose option B", [])
/// ```
///
/// ```gleam
/// assert !words.decides_for_person("The merge was approved", [])
/// ```
pub fn decides_for_person(text: String, names: List(String)) -> Bool {
  let found = tokens(text)

  has_strong(found, names) || { has_weak(found) && has_decision(found) }
}

/// Whether a strong word or a name of the session appears.
fn has_strong(found: List(String), names: List(String)) -> Bool {
  list.any(found, list.contains(strong_words, _))
  || list.any(names, fn(name) { names_in(found, tokens(name)) })
}

/// Whether the name's words appear in order and together. A name of one word
/// needs at least two characters.
fn names_in(found: List(String), name: List(String)) -> Bool {
  case name {
    [] -> False
    [only] -> string.length(only) >= 2 && list.contains(found, only)
    _ -> has_run(found, name)
  }
}

/// Whether `run` appears as consecutive words of `found`.
fn has_run(found: List(String), run: List(String)) -> Bool {
  case found {
    [] -> False
    [_, ..rest] -> starts_with(found, run) || has_run(rest, run)
  }
}

/// Whether `found` begins with the words of `run`.
fn starts_with(found: List(String), run: List(String)) -> Bool {
  case found, run {
    _, [] -> True
    [word, ..more], [wanted, ..rest] ->
      word == wanted && starts_with(more, rest)
    [], _ -> False
  }
}

/// Whether any word is a weak person word.
fn has_weak(found: List(String)) -> Bool {
  list.any(found, list.contains(weak_words, _))
}

/// Whether any word is a decision word, or "ruled out" or "signed off" appears.
fn has_decision(found: List(String)) -> Bool {
  list.any(found, list.contains(decision_words, _)) || phrase(found)
}

/// Whether a two-word decision phrase appears: "ruled out", "signed off",
/// "go ahead".
fn phrase(found: List(String)) -> Bool {
  case found {
    [word, "out", ..] if word == "rule" || word == "rules" -> True
    [word, "out", ..] if word == "ruled" || word == "ruling" -> True
    ["sign", "off", ..] | ["signed", "off", ..] | ["go", "ahead", ..] -> True
    [_, ..rest] -> phrase(rest)
    [] -> False
  }
}
