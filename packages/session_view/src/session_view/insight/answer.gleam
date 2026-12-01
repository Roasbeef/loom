//// What a model returns, decoded and not yet believed.
////
//// A model's answer is evidence about what to store and not a stored record.
//// These types keep every field as the model wrote it, as plain strings, so a
//// kind that is not one of the six or a link to a fact that does not exist
//// is something `validate` and `brief` can count. They never reach storage:
//// a stored `Fact` can be built only by `validate`. The decoders are total.
//// An item of the wrong shape is skipped and counted, and an answer that is
//// not an object of the expected shape is refused so the caller can ask again
//// once.
////
//// ## Flow
////
//// `parse_extract` / `parse_brief` → `json_in` → `extract_of_json` /
//// `brief_of_json`
////
//// 1. `json_in` finds the JSON object in the model's text, ignoring a Markdown
////    fence or a sentence around it.
//// 2. `extract_of_json` and `brief_of_json` read a parsed value, and are the
////    decoders that the tests run on arbitrary JSON.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Why an answer was refused.
pub type Refusal {
  /// No JSON object could be read from the text.
  NotJson

  /// The JSON was not an object, or lacked the list the answer is made of.
  WrongShape
}

/// A link as the model wrote it.
pub type LinkItem {
  LinkItem(rel: String, to: String)
}

/// A fact as the model wrote it. Its basis is not here: code sets it.
pub type FactItem {
  FactItem(
    kind: String,
    text: String,
    why: Option(String),
    cites: List(String),
    quote: String,
    links: List(LinkItem),
    /// Links that were not an object of two strings. They are counted as
    /// malformed, and not silently left out.
    bad_links: Int,
  )
}

/// A claim about a person as the model wrote it.
pub type ClaimItem {
  ClaimItem(
    act: String,
    text: String,
    /// The request-local id of the person's message.
    message: String,
    quote: String,
    /// A quote of the agent proposal the message accepted, when it did.
    accepts: Option(String),
  )
}

/// What an extraction request returned.
pub type Extract {
  Extract(
    facts: List(FactItem),
    claims: List(ClaimItem),
    /// Items, or links inside them, that were not of the expected shape.
    malformed: Int,
  )
}

/// One brief line as the model wrote it.
pub type LineItem {
  LineItem(text: String, facts: List(String))
}

/// What a brief request returned: five lists of lines.
pub type Brief {
  Brief(
    where: List(LineItem),
    decisions: List(LineItem),
    results: List(LineItem),
    open: List(LineItem),
    changes: List(LineItem),
    /// Lines that were not of the expected shape.
    malformed: Int,
  )
}

/// Reads an extraction answer from the model's text.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = answer.parse_extract("{\"facts\": []}")
/// assert found == answer.Extract([], [], 0)
/// ```
///
/// ```gleam
/// assert answer.parse_extract("no json here") == Error(answer.NotJson)
/// ```
pub fn parse_extract(text: String) -> Result(Extract, Refusal) {
  use value <- result.try(json_in(text))

  extract_of_json(value)
}

/// Reads a brief answer from the model's text.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = answer.parse_brief("{\"where\": []}")
/// assert found.where == []
/// ```
pub fn parse_brief(text: String) -> Result(Brief, Refusal) {
  use value <- result.try(json_in(text))

  brief_of_json(value)
}

/// Finds the JSON object in a model's text: from the first `{` to the last
/// `}`, so a fence or a sentence around it does not matter.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(json.Object([])) = answer.json_in("```json\n{}\n```")
/// ```
pub fn json_in(text: String) -> Result(JsonValue, Refusal) {
  case string.split_once(text, "{") {
    Error(Nil) -> Error(NotJson)
    Ok(#(_, rest)) ->
      case string.split(rest, "}") {
        [_] -> Error(NotJson)
        pieces -> {
          let inside = list.take(pieces, list.length(pieces) - 1)

          json.parse("{" <> string.join(inside, "}") <> "}")
          |> result.replace_error(NotJson)
        }
      }
  }
}

/// Reads an extraction answer from a parsed value. Total: any value is either
/// an answer or a refusal.
///
/// ## Examples
///
/// ```gleam
/// assert answer.extract_of_json(json.Null) == Error(answer.WrongShape)
/// ```
pub fn extract_of_json(value: JsonValue) -> Result(Extract, Refusal) {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, "facts") {
        Ok(json.Array(items)) -> {
          let #(facts, bad_facts) = read_items(items, fact_item)

          // The claims list is optional, because a part may hold facts only.
          let #(claims, bad_claims) = case list.key_find(fields, "claims") {
            Ok(json.Array(more)) -> read_items(more, claim_item)
            _ -> #([], 0)
          }

          let bad_links =
            list.fold(facts, 0, fn(total, one) { total + one.bad_links })

          Ok(Extract(facts, claims, bad_facts + bad_claims + bad_links))
        }
        _ -> Error(WrongShape)
      }
    _ -> Error(WrongShape)
  }
}

/// Reads a brief answer from a parsed value. Total.
///
/// ## Examples
///
/// ```gleam
/// assert answer.brief_of_json(json.Array([])) == Error(answer.WrongShape)
/// ```
pub fn brief_of_json(value: JsonValue) -> Result(Brief, Refusal) {
  // An answer is an object, and anything else is the wrong shape.
  case value {
    json.Object(fields) -> {
      let keys = ["where", "decisions", "results", "open", "changes"]

      // An answer with none of the five lists is not a brief.
      case
        list.any(keys, fn(key) { list.key_find(fields, key) != Error(Nil) })
      {
        False -> Error(WrongShape)
        True -> {
          let read = list.map(keys, section(fields, _))
          let bad = list.fold(read, 0, fn(total, one) { total + one.1 })

          // The five sections are read in the order the brief shows them.
          case read {
            [a, b, c, d, e] -> Ok(Brief(a.0, b.0, c.0, d.0, e.0, bad))
            _ -> Error(WrongShape)
          }
        }
      }
    }
    _ -> Error(WrongShape)
  }
}

/// One section's lines, and how many items were malformed.
fn section(
  fields: List(#(String, JsonValue)),
  key: String,
) -> #(List(LineItem), Int) {
  case list.key_find(fields, key) {
    Ok(json.Array(items)) -> read_items(items, line_item)
    _ -> #([], 0)
  }
}

/// Reads each item with `read`, keeping the good ones and counting the rest.
fn read_items(
  items: List(JsonValue),
  read: fn(JsonValue) -> Result(a, Nil),
) -> #(List(a), Int) {
  let results = list.map(items, read)

  #(result.values(results), list.count(results, result.is_error))
}

/// One fact item. The kind, text, cites and quote are required.
fn fact_item(value: JsonValue) -> Result(FactItem, Nil) {
  // A fact item is an object with its required fields, or it is malformed.
  case value {
    json.Object(fields) -> {
      use kind <- result.try(text_field(fields, "kind"))
      use text <- result.try(text_field(fields, "text"))
      use quote <- result.try(text_field(fields, "quote"))
      use cites <- result.try(strings_field(fields, "cites"))

      Ok(FactItem(
        kind:,
        text:,
        why: optional_text(fields, "why"),
        cites:,
        quote:,
        links: links_of(fields).0,
        bad_links: links_of(fields).1,
      ))
    }
    _ -> Error(Nil)
  }
}

/// One claim item. The act, text, message and quote are required.
fn claim_item(value: JsonValue) -> Result(ClaimItem, Nil) {
  // A claim item is an object with its required fields, or it is malformed.
  case value {
    json.Object(fields) -> {
      use act <- result.try(text_field(fields, "act"))
      use text <- result.try(text_field(fields, "text"))
      use message <- result.try(text_field(fields, "message"))
      use quote <- result.try(text_field(fields, "quote"))

      Ok(ClaimItem(
        act:,
        text:,
        message:,
        quote:,
        accepts: optional_text(fields, "accepts"),
      ))
    }
    _ -> Error(Nil)
  }
}

/// One brief line. The text and a list of fact ids are required.
fn line_item(value: JsonValue) -> Result(LineItem, Nil) {
  // A line item is an object with text and fact ids, or it is malformed.
  case value {
    json.Object(fields) -> {
      use text <- result.try(text_field(fields, "text"))
      use facts <- result.try(strings_field(fields, "facts"))

      Ok(LineItem(text, facts))
    }
    _ -> Error(Nil)
  }
}

/// A required string field.
fn text_field(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, Nil) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Ok(text)
    _ -> Error(Nil)
  }
}

/// A string field that may be absent, null, or the empty string, which a model
/// writes for "none".
fn optional_text(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Option(String) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) ->
      case string.trim(text) {
        "" -> None
        "null" -> None
        _ -> Some(text)
      }
    _ -> None
  }
}

/// A required list of strings. Anything else in the list makes the item
/// malformed, since a citation the model got wrong is not a citation.
fn strings_field(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(List(String), Nil) {
  case list.key_find(fields, key) {
    Ok(json.Array(items)) ->
      list.try_map(items, fn(item) {
        case item {
          json.String(text) -> Ok(text)
          _ -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

/// A fact's links, and how many entries of the list were not links. A link is
/// an object of two strings.
fn links_of(fields: List(#(String, JsonValue))) -> #(List(LinkItem), Int) {
  case list.key_find(fields, "links") {
    Ok(json.Array(items)) ->
      read_items(items, fn(item) {
        // A link must be an object of two strings. Anything else is left out.
        case item {
          json.Object(link) -> {
            use rel <- result.try(text_field(link, "rel"))
            use to <- result.try(text_field(link, "to"))

            Ok(LinkItem(rel, to))
          }
          _ -> Error(Nil)
        }
      })
    _ -> #([], 0)
  }
}
