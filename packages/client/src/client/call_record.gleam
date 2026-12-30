//// What the daemon writes down about one tool call for a reader outside it
//// (protocol-change/161), and what it leaves out.
////
//// The reader is a program that watches what agents do. It has to see what a call
//// was asked to do and what came of it, and neither is safe to hand on as it is:
//// a command can hold a password, a file that was read can be a key, and either
//// can be megabytes. So this module decides, in one place and with no effects, how
//// much of a text goes into a record and what is taken out of it first.
////
//// ## What is taken out
////
//// - **Values the daemon holds.** Every secret the session's configuration names is
////   known exactly, and is removed wherever it stands, also inside JSON, a URL or
////   base64 (`session_view/insight/exact`). It is done on the whole text, before
////   anything is cut, so no cut can leave half a secret that nothing recognises.
//// - **Arguments with a telling name.** A value under a key such as `password` or
////   `api_key` goes, whatever it looks like.
//// - **What looks like a credential.** The rule the daemon's log uses: a known
////   prefix, or 32 unbroken characters of the kind keys are made of. It also takes
////   out full commit hashes and digests. That is the price of a rule that needs no
////   list.
////
//// A secret the daemon does not hold, under an innocent name and in an ordinary
//// shape, gets through. A reader has to treat what it is given as private.
////
//// ## What is cut
////
//// A long text keeps its beginning and its end, and says how many bytes are missing
//// and the SHA-256 of the whole. The end is kept because a long program that hides
//// something hides it there. An image is left out and counted.
////
//// ## Flow
////
//// `masking` → `arguments` / `outcome` → `encode`
////
//// 1. `masking` builds the text filter from the secrets as they are now.
//// 2. `arguments` drops telling keys through `without_credentials` and prepares the
////    rest, and `outcome` does it for a result.
//// 3. `prepared` masks a text, cuts it with `window` and masks the pieces by shape.
//// 4. `encode` writes the record, which always fits a page of the reader's.

import core/ids.{type OpId}
import core/json.{type JsonValue}
import core/message
import core/msgpack.{type MsgPackValue}
import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/insight/exact
import telemetry/field

/// Which call a record is about.
pub type Call {
  Call(
    /// The session it was made in.
    session: String,
    /// The strand that made it. `None` for a call that was refused, since whoever
    /// refuses a call isn't told.
    strand: Option(String),
    /// The operation it belongs to.
    operation: OpId,
    /// The step within the operation.
    step: String,
    /// Its place among the step's calls.
    source_index: Int,
    /// The tool, or the capability if a program made the call.
    name: String,
    /// Who made it.
    maker: Maker,
  )
}

/// Who made a call.
pub type Maker {
  /// The model, as a call of its own.
  Model

  /// A program the model wrote, while it ran as the call at the same place.
  Program(
    /// Which call of this capability it was in the run, from 0.
    ordinal: Int,
  )
}

/// What happened to a call.
pub type Event {
  /// It is about to run, with these arguments.
  Started(arguments: Prepared)

  /// It was refused before it ran.
  Refused(arguments: Prepared, reason: Prepared)

  /// It ended.
  Finished(ending: Ending, result: Prepared, images: Int)
}

/// How a call ended.
pub type Ending {
  /// The tool did what it was asked.
  Succeeded

  /// The tool answered with an error, a refusal by the sandbox among them.
  Errored

  /// The tool gave no answer of its own.
  Broke

  /// Where it ran stopped with it, so nobody knows what it did.
  Lost

  /// It never reached the machine it was sent to.
  NeverRan
}

/// A text that is ready for a record.
pub opaque type Prepared {
  /// Masked, and cut if it was long.
  Prepared(
    head: String,
    tail: String,
    bytes: Int,
    sha256: String,
    limits: Limits,
  )

  /// The secrets could not be looked for, so the text stays here.
  Withheld(bytes: Int)
}

/// Removes the secrets the daemon holds from a text.
pub opaque type Masking {
  Masking(secrets: Option(exact.Exact))
}

/// How much of a long text is kept.
type Limits {
  Limits(head: Int, tail: Int)
}

const argument_limits = Limits(head: 12_288, tail: 4096)

const result_limits = Limits(head: 6144, tail: 2048)

/// The most bytes a text takes in a record, as JSON. A record holds two at the most
/// and must fit the reader's page.
const encoded_limit = 20_000

/// The most bytes of a name. A model can call a tool by any name at all.
const name_limit = 200

/// The text filter for these secrets. When there are too many or too large ones to
/// look for, every text it is given is withheld and only its size is told.
///
/// ## Examples
///
/// ```gleam
/// let masking = call_record.masking(["hunter2-hunter2"])
/// ```
pub fn masking(secrets: List(String)) -> Masking {
  Masking(secrets: option.from_result(exact.build(secrets)))
}

// --- texts --------------------------------------------------------------------

/// A call's arguments, ready for a record.
///
/// ## Examples
///
/// ```gleam
/// // call_record.arguments(masking, json.Object([#("password", json.String("x"))]))
/// // its text is {"password":"<redacted>"}
/// ```
pub fn arguments(masking: Masking, given: JsonValue) -> Prepared {
  prepared(masking, json.to_string(without_credentials(given)), argument_limits)
}

/// What a program's call answered, ready for a record.
///
/// ## Examples
///
/// ```gleam
/// // call_record.answer(masking, call_record.shown(value))
/// ```
pub fn answer(masking: Masking, given: JsonValue) -> Prepared {
  prepared(masking, json.to_string(without_credentials(given)), result_limits)
}

/// A sentence the daemon wrote about a call, such as why it was refused.
///
/// ## Examples
///
/// ```gleam
/// // call_record.sentence(masking, "unknown tool")
/// ```
pub fn sentence(masking: Masking, text: String) -> Prepared {
  prepared(masking, text, result_limits)
}

/// How a tool's own answer reads in a record.
///
/// ## Examples
///
/// ```gleam
/// // call_record.outcome(masking, message.ToolResultMessage(..))
/// ```
pub fn outcome(masking: Masking, result: message.AgentMessage) -> Event {
  case result {
    message.ToolResultMessage(content:, is_error:, ..) -> {
      let texts =
        list.filter_map(content, fn(block) {
          case block {
            message.ToolResultText(text:, ..) -> Ok(text)
            message.ToolResultImage(..) -> Error(Nil)
          }
        })

      // The tool says itself whether it failed. A refusal by the sandbox is such an
      // answer too.
      let ending = case is_error {
        True -> Errored
        False -> Succeeded
      }

      Finished(
        ending:,
        result: prepared(masking, string.join(texts, "\n"), result_limits),
        images: list.length(content) - list.length(texts),
      )
    }

    // A tool answers with a tool result. Anything else is recorded as an end
    // without an answer, since the reader should see that something was wrong.
    message.UserMessage(..)
    | message.AssistantMessage(..)
    | message.CustomMessage(..) ->
      Finished(
        ending: Broke,
        result: sentence(masking, "the tool's answer was not a tool result"),
        images: 0,
      )
  }
}

/// A program's value as JSON, for a record and nothing else. Bytes that are text
/// are shown as text, since that is how a file is written, and other bytes and odd
/// keys are shown in a way that need not read back.
///
/// ## Examples
///
/// ```gleam
/// assert call_record.shown(msgpack.IntValue(3)) == json.Int(3)
/// ```
pub fn shown(value: MsgPackValue) -> JsonValue {
  case value {
    msgpack.NilValue -> json.Null
    msgpack.BoolValue(value:) -> json.Bool(value)
    msgpack.IntValue(value:) -> json.Int(value)
    msgpack.FloatValue(value:) -> json.Float(value)
    msgpack.StringValue(value:) -> json.String(value)
    msgpack.BinaryValue(bytes:) ->
      bit_array.to_string(bytes)
      |> result.lazy_unwrap(fn() { bit_array.base64_encode(bytes, True) })
      |> json.String
    msgpack.ArrayValue(items:) -> json.Array(list.map(items, shown))
    msgpack.MapValue(entries:) ->
      json.Object(
        list.map(entries, fn(entry) { #(shown_key(entry.0), shown(entry.1)) }),
      )
  }
}

/// A map's key as text.
fn shown_key(key: MsgPackValue) -> String {
  case key {
    msgpack.StringValue(value:) -> value
    msgpack.NilValue
    | msgpack.BoolValue(..)
    | msgpack.IntValue(..)
    | msgpack.FloatValue(..)
    | msgpack.BinaryValue(..)
    | msgpack.ArrayValue(..)
    | msgpack.MapValue(..) -> json.to_string(shown(key))
  }
}

/// Replaces every value whose key says that it is a credential. A number or a plain
/// yes under such a key stays: `max_tokens` is no secret.
fn without_credentials(value: JsonValue) -> JsonValue {
  case value {
    json.Object(fields:) ->
      json.Object(
        list.map(fields, fn(entry) {
          case field.secret_key(entry.0), entry.1 {
            True, json.String(_) | True, json.Array(_) | True, json.Object(_) -> #(
              entry.0,
              json.String(field.redacted_marker),
            )
            _, inner -> #(entry.0, without_credentials(inner))
          }
        }),
      )
    json.Array(items:) -> json.Array(list.map(items, without_credentials))
    json.String(_) | json.Int(_) | json.Float(_) | json.Bool(_) | json.Null ->
      value
  }
}

/// Masks a text and cuts it. The secrets go first and from all of it. The rule for
/// shapes reads character by character, so it is used on what is kept.
fn prepared(masking: Masking, text: String, limits: Limits) -> Prepared {
  // With no mask there is no text. Its size is all that is safe to tell.
  case masking.secrets {
    None -> Withheld(bytes: string.byte_size(text))
    Some(secrets) -> {
      let text = exact.masked(secrets, text, field.redacted_marker)
      let #(head, tail) = window(text, limits)

      Prepared(
        head: field.scrub_text(head),
        tail: field.scrub_text(tail),
        bytes: string.byte_size(text),
        sha256: digest(text),
        limits:,
      )
      |> fitted
    }
  }
}

/// Makes a text fit a record. Control characters take six bytes each in JSON, so a
/// text within its limits can still be too long.
fn fitted(text: Prepared) -> Prepared {
  // A text that is withheld is a number.
  case text {
    Withheld(..) -> text
    Prepared(head:, tail:, limits:, ..) -> {
      let encoded = fn(part) {
        string.byte_size(json.to_string(json.String(part)))
      }

      // Each round keeps half as much, so there are only a few.
      case encoded(head) + encoded(tail) > encoded_limit {
        False -> text
        True -> {
          let limits = Limits(limits.head / 2, limits.tail / 2)

          // A text that was whole becomes two parts, and one in two parts keeps them.
          let #(head, tail) = case tail {
            "" -> window(head, limits)
            _ -> #(beginning(head, limits.head), end(tail, limits.tail))
          }

          fitted(Prepared(..text, head:, tail:, limits:))
        }
      }
    }
  }
}

/// The beginning and the end of a text, or all of it and nothing if it is short. A
/// cut never goes through a word: a key that lost some of its characters would no
/// longer look like one. The part of the word on this side of the cut goes too.
fn window(text: String, limits: Limits) -> #(String, String) {
  case string.byte_size(text) <= limits.head + limits.tail {
    True -> #(text, "")
    False -> #(beginning(text, limits.head), end(text, limits.tail))
  }
}

/// The first words of a text, in at most so many bytes.
fn beginning(text: String, most: Int) -> String {
  let bits = bit_array.from_string(text)

  // A text that fits needs no cut and so no search for a place.
  case bit_array.byte_size(bits) <= most {
    True -> text
    False -> part(bits, 0, back_to_boundary(bits, most))
  }
}

/// The last words of a text, in at most so many bytes.
fn end(text: String, most: Int) -> String {
  let bits = bit_array.from_string(text)
  let size = bit_array.byte_size(bits)

  // A text that fits needs no cut and so no search for a place.
  case size <= most {
    True -> text
    False -> part(bits, on_to_boundary(bits, size - most, size), size)
  }
}

/// The bytes from one place to another as text. Both are at the start of a
/// character, so there is always a text.
fn part(bits: BitArray, from: Int, to: Int) -> String {
  bit_array.slice(bits, from, to - from)
  |> result.try(bit_array.to_string)
  |> result.unwrap("")
}

/// The last boundary at or before a place.
fn back_to_boundary(bits: BitArray, at: Int) -> Int {
  case at <= 0 || is_boundary(bits, at) {
    True -> int.max(at, 0)
    False -> back_to_boundary(bits, at - 1)
  }
}

/// The first boundary at or after a place.
fn on_to_boundary(bits: BitArray, at: Int, size: Int) -> Int {
  case at >= size || is_boundary(bits, at) {
    True -> int.min(at, size)
    False -> on_to_boundary(bits, at + 1, size)
  }
}

/// Whether a character that can't be part of a key begins at this byte. A text cut
/// there has no key that is only half on one side.
fn is_boundary(bits: BitArray, at: Int) -> Bool {
  case bit_array.slice(bits, at, 1) {
    // The middle of a character that takes several bytes is no place to cut.
    Ok(<<byte>>) if byte >= 0x80 -> byte >= 0xc0
    Ok(<<byte>>) ->
      !{
        { byte >= 0x30 && byte <= 0x39 }
        || { byte >= 0x41 && byte <= 0x5a }
        || { byte >= 0x61 && byte <= 0x7a }
        || list.contains([0x2b, 0x2d, 0x3d, 0x5f], byte)
      }
    Ok(_) | Error(Nil) -> True
  }
}

/// The SHA-256 of a text, in hexadecimal.
fn digest(text: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(text))
  |> bit_array.base16_encode
  |> string.lowercase
}

// --- the record ---------------------------------------------------------------

/// The record of one event of one call, as the JSON the reader is given.
///
/// ## Examples
///
/// ```gleam
/// // call_record.encode(call, call_record.Started(arguments))
/// // -> {"event":"started","session":"…","tool":"bash","arguments":{"text":"…"}}
/// ```
pub fn encode(call: Call, event: Event) -> String {
  // Each event has a name and the texts that belong to it.
  let #(name, about) = case event {
    Started(arguments:) -> #("started", [
      #("arguments", text_json(arguments)),
    ])
    Refused(arguments:, reason:) -> #("refused", [
      #("arguments", text_json(arguments)),
      #("reason", text_json(reason)),
    ])
    Finished(ending:, result:, images:) -> #("finished", [
      #("ending", json.String(ending_word(ending))),
      #("result", text_json(result)),
      #("images", json.Int(images)),
    ])
  }

  // A program's call has the place of its program, so the count tells it from the
  // others there.
  let maker = case call.maker {
    Model -> [#("maker", json.String("model"))]
    Program(ordinal:) -> [
      #("maker", json.String("program")),
      #("ordinal", json.Int(ordinal)),
    ]
  }

  list.flatten([
    [
      #("event", json.String(name)),
      #("session", json.String(clipped(call.session))),
      #("strand", case call.strand {
        Some(strand) -> json.String(clipped(strand))
        None -> json.Null
      }),
      #("operation", json.String(ids.op_id_to_string(call.operation))),
      #("step", json.String(clipped(call.step))),
      #("index", json.Int(call.source_index)),
      #("tool", json.String(clipped(call.name))),
    ],
    maker,
    about,
  ])
  |> json.Object
  |> json.to_string
}

/// A text as the reader is given it. If it has an `end`, something is missing between
/// that and `text`, and `bytes` is the size of the whole.
fn text_json(text: Prepared) -> JsonValue {
  case text {
    Withheld(bytes:) ->
      json.Object([
        #("withheld", json.Bool(True)),
        #("bytes", json.Int(bytes)),
      ])
    Prepared(head:, tail: "", bytes:, sha256:, ..) ->
      json.Object([
        #("text", json.String(head)),
        #("bytes", json.Int(bytes)),
        #("sha256", json.String(sha256)),
      ])
    Prepared(head:, tail:, bytes:, sha256:, limits: _) ->
      json.Object([
        #("text", json.String(head)),
        #("end", json.String(tail)),
        #("bytes", json.Int(bytes)),
        #("sha256", json.String(sha256)),
      ])
  }
}

/// How an ending is spelled.
fn ending_word(ending: Ending) -> String {
  case ending {
    Succeeded -> "ok"
    Errored -> "error"
    Broke -> "broke"
    Lost -> "lost"
    NeverRan -> "never_ran"
  }
}

/// A name, masked by shape and cut to what a record has room for. The mask comes
/// first, on a little more than is kept, so the cut can't hide half a key from it.
fn clipped(name: String) -> String {
  string.slice(name, 0, name_limit * 4)
  |> field.scrub_text
  |> string.slice(0, name_limit)
}
