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
//// `decides_for_person` → `tokens` → `has_person` / `has_decision`
////
//// 1. `tokens` lowercases the text and splits it into words.
//// 2. `has_person` and `has_decision` each look for one kind of word, and
////    `decides_for_person` requires both.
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

/// The lowercase words of a text, split at anything that is not a letter or a
/// digit. A codepoint outside ASCII counts as a letter.
///
/// ## Examples
///
/// ```gleam
/// assert words.tokens("The owner's OK!") == ["the", "owner", "s", "ok"]
/// ```
pub fn tokens(text: String) -> List(String) {
  text
  |> string.lowercase
  |> string.to_graphemes
  |> list.fold(#([], []), fn(state, grapheme) {
    let #(done, current) = state

    // A word character extends the current word. Anything else ends it.
    case word_character(grapheme) {
      True -> #(done, [grapheme, ..current])
      False -> #(close(current, done), [])
    }
  })
  |> fn(state) { close(state.1, state.0) }
  |> list.reverse
}

/// Ends the word being collected.
fn close(current: List(String), done: List(String)) -> List(String) {
  case current {
    [] -> done
    _ -> [string.concat(list.reverse(current)), ..done]
  }
}

/// Whether a grapheme is part of a word.
fn word_character(grapheme: String) -> Bool {
  // A multi-codepoint grapheme counts as a word character.
  case string.to_utf_codepoints(grapheme) {
    [codepoint] -> {
      let n = string.utf_codepoint_to_int(codepoint)

      { n >= 48 && n <= 57 } || { n >= 97 && n <= 122 } || n > 127
    }
    _ -> True
  }
}

// The words that name a person in a session's own vocabulary.
const person_words = [
  "owner", "owners", "user", "users", "human", "humans", "operator", "operators",
  "you", "your", "yours", "yourself",
]

// The words for what a person does that a model must not write down. Each
// stem is listed with its forms, since a prefix test would also catch
// "directory" and "allowance".
const decision_words = [
  "ask", "asks", "asked", "asking", "want", "wants", "wanted", "wanting", "tell",
  "tells", "told", "telling", "choose", "chooses", "chose", "chosen", "choosing",
  "decide", "decides", "decided", "deciding", "decision", "decisions", "approve",
  "approves", "approved", "approving", "approval", "approvals", "authorize",
  "authorizes", "authorized", "authorizing", "authorise", "authorises",
  "authorised", "authorising", "authorization", "authorisation", "allow",
  "allows", "allowed", "allowing", "require", "requires", "required",
  "requiring", "limit", "limits", "limited", "limiting", "direct", "directs",
  "directed", "directing", "request", "requests", "requested", "requesting",
]

/// Whether a model-written text says what a person decided: it has a word for a
/// person (or one of `names`, the principals' names in the session) and a
/// word for a decision.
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
pub fn decides_for_person(text: String, names: List(String)) -> Bool {
  let found = tokens(text)
  let named =
    list.filter(list.flat_map(names, tokens), fn(word) {
      string.length(word) >= 2
    })

  has_person(found, named) && has_decision(found)
}

/// Whether any word names a person.
fn has_person(found: List(String), named: List(String)) -> Bool {
  list.any(found, fn(word) {
    list.contains(person_words, word) || list.contains(named, word)
  })
}

/// Whether any word is a decision word, or "ruled out" appears.
fn has_decision(found: List(String)) -> Bool {
  list.any(found, list.contains(decision_words, _)) || ruled_out(found)
}

/// Whether a form of "rule" is followed by "out".
fn ruled_out(found: List(String)) -> Bool {
  case found {
    [word, "out", ..] if word == "rule" || word == "rules" -> True
    [word, "out", ..] if word == "ruled" || word == "ruling" -> True
    [_, ..rest] -> ruled_out(rest)
    [] -> False
  }
}
