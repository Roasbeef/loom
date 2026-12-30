//// What goes into the record of a tool call, and what is kept out of it.

import client/call_record
import core/clock
import core/ids
import core/json
import core/message
import core/msgpack
import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

/// The seed of the generated texts.
const text_seed = 159

/// The most a record may take, with the frame of its page around it.
const record_limit = 47_000

const held = "hunter2-hunter2"

const key_shaped = "zq1234567890ABCDEFGHIJ1234567890abcdefgh"

fn call() -> call_record.Call {
  let #(op, _) = ids.mint_op(ids.generator(clock.fixed(at: 0), seed: 1))
  call_record.Call(
    session: "s-1",
    strand: Some("main"),
    operation: op,
    step: "turn-1:tools",
    source_index: 2,
    name: "bash",
    maker: call_record.Model,
  )
}

/// The record of a call that begins with these arguments.
fn begun(secrets: List(String), arguments: json.JsonValue) -> String {
  call_record.masking(secrets)
  |> call_record.arguments(arguments)
  |> call_record.Started
  |> call_record.encode(call(), _)
}

fn command(text: String) -> json.JsonValue {
  json.Object([#("command", json.String(text))])
}

/// The numbers from 0 to below a limit.
fn counted(limit: Int) -> List(Int) {
  list.repeat(Nil, limit) |> list.index_map(fn(_, at) { at })
}

/// One field of a text in a record.
fn part(record: String, text: String, name: String) -> json.JsonValue {
  let assert Ok(json.Object(fields)) = json.parse(record) as "a record is JSON"
  let assert Ok(json.Object(inner)) = list.key_find(fields, text)
    as "the record has the text"
  case list.key_find(inner, name) {
    Ok(value) -> value
    Error(Nil) -> json.Null
  }
}

pub fn a_record_names_the_call_and_holds_its_arguments_test() {
  let record = begun([], command("ls -la"))
  let assert Ok(json.Object(fields)) = json.parse(record) as "a record is JSON"

  assert list.key_find(fields, "event") == Ok(json.String("started"))
  assert list.key_find(fields, "session") == Ok(json.String("s-1"))
  assert list.key_find(fields, "strand") == Ok(json.String("main"))
  assert list.key_find(fields, "index") == Ok(json.Int(2))
  assert list.key_find(fields, "tool") == Ok(json.String("bash"))
  assert part(record, "arguments", "text")
    == json.String("{\"command\":\"ls -la\"}")
  assert part(record, "arguments", "end") == json.Null
}

pub fn a_secret_the_daemon_holds_is_in_no_record_test() {
  // In a text, in a key's place, inside JSON inside JSON, and in base64.
  let encoded =
    bit_array.base64_encode(bit_array.from_string("me:" <> held), True)
  let given =
    json.Object([
      #("command", json.String("curl -u me:" <> held)),
      #(held, json.Int(1)),
      #("body", json.String(json.to_string(command(held)))),
      #("header", json.String("Basic " <> encoded)),
    ])
  let record = begun([held], given)

  assert !string.contains(record, held)
  assert !string.contains(record, encoded)
  assert string.contains(record, "curl -u me:")
}

pub fn a_secret_across_the_cut_leaves_no_half_test() {
  // A passphrase of several words, at every place around the end of the beginning
  // and the beginning of the end. A cut is made between words, so one made before
  // the mask would leave part of the phrase.
  let phrase = "plum.orchard.lantern.seven"
  let places =
    list.flat_map([12_240, 30_000 - 4146], fn(from) {
      list.map(counted(50), fn(step) { from + step })
    })

  list.each(places, fn(at) {
    let text =
      string.repeat(".", at) <> phrase <> string.repeat(".", 30_000 - at)
    let record = begun([phrase], command(text))

    list.each(["plum", "orchard", "lantern", "seven"], fn(word) {
      assert !string.contains(record, word)
    })
  })
}

pub fn a_key_shaped_word_across_the_cut_leaves_no_half_test() {
  // A half of it would be too short to be known for a key.
  list.each(counted(51), fn(step) {
    let at = 12_240 + step
    let text =
      string.repeat(". ", at / 2) <> key_shaped <> string.repeat(" ,", 10_000)
    let record = begun([], command(text))

    assert !string.contains(record, "zq12")
    assert !string.contains(record, "ABCDEFGHIJ")
  })
}

pub fn a_value_under_a_telling_name_is_left_out_test() {
  let given =
    json.Object([
      #("password", json.String("short")),
      #("deep", json.Array([json.Object([#("api_key", json.String("tiny"))])])),
      #("token", json.Object([#("inner", json.String("small"))])),
      #("max_tokens", json.Int(4096)),
    ])
  let record = begun([], given)

  assert !string.contains(record, "short")
  assert !string.contains(record, "tiny")
  assert !string.contains(record, "small")
  assert string.contains(record, "4096")
}

pub fn an_answers_value_under_a_telling_name_is_left_out_test() {
  let given = json.Object([#("password", json.String("short"))])
  let answer = call_record.masking([]) |> call_record.answer(given)
  let record =
    call_record.encode(
      call(),
      call_record.Finished(call_record.Succeeded, answer, 0),
    )

  assert part(record, "result", "text")
    == json.String("{\"password\":\"<redacted>\"}")
}

pub fn what_looks_like_a_key_is_left_out_everywhere_test() {
  // At both ends of a long text, and as the name of a tool, which a model can write
  // as it likes.
  let text =
    key_shaped <> " " <> string.repeat("word ", 20_000) <> " " <> key_shaped
  let named = call_record.Call(..call(), name: key_shaped)
  let record =
    call_record.masking([])
    |> call_record.sentence(text)
    |> call_record.Finished(call_record.Succeeded, _, 0)
    |> call_record.encode(named, _)

  let assert json.String(head) = part(record, "result", "text")
    as "there is a beginning"
  let assert json.String(tail) = part(record, "result", "end")
    as "there is an end"
  assert string.starts_with(head, "<redacted> word")
  assert string.ends_with(tail, "word  <redacted>")
  assert !string.contains(record, key_shaped)
}

pub fn a_digest_is_of_the_masked_text_test() {
  // A digest of the text as it was would let the reader test guesses at a short
  // secret.
  let digest = fn(secrets, text) {
    part(begun(secrets, command(text)), "arguments", "sha256")
  }
  assert digest([held], "echo " <> held) == digest([], "echo <redacted>")
}

pub fn a_long_text_keeps_both_ends_and_the_digest_of_the_whole_test() {
  let text = "first " <> string.repeat("word ", 20_000) <> "last"
  let given = command(text)
  let record = begun([], given)
  let whole = json.to_string(given)

  let assert json.String(head) = part(record, "arguments", "text")
    as "there is a beginning"
  let assert json.String(tail) = part(record, "arguments", "end")
    as "there is an end"
  assert string.starts_with(whole, head)
  assert string.ends_with(whole, tail)
  assert string.contains(tail, "last")
  assert part(record, "arguments", "bytes") == json.Int(string.byte_size(whole))
  assert part(record, "arguments", "sha256")
    == json.String(
      crypto.hash(crypto.Sha256, bit_array.from_string(whole))
      |> bit_array.base16_encode
      |> string.lowercase,
    )
}

pub fn when_the_secrets_cannot_be_looked_for_nothing_is_told_test() {
  // More values than the mask takes. The text stays out, and its size is told.
  let secrets =
    counted(400)
    |> list.map(fn(n) { "made-up-secret-" <> int.to_string(n) })
  let record = begun(secrets, command("echo hello"))

  assert !string.contains(record, "hello")
  assert part(record, "arguments", "withheld") == json.Bool(True)
  assert part(record, "arguments", "bytes") == json.Int(24)
}

pub fn any_record_fits_a_page_test() {
  // The texts that grow the most in JSON.
  [
    string.repeat("\u{0001}", 16_000),
    string.repeat("\u{0001} ", 50_000),
    string.repeat("a", 100_000) <> string.repeat(" \u{0001}", 5000),
    string.repeat("\"", 40_000),
    string.repeat("a", 60_000),
  ]
  |> list.each(fits)

  // Mixtures of characters that take one to four bytes, at sizes on both sides of
  // the limits.
  let character =
    qcheck.from_generators(qcheck.return("\u{0001}"), [
      qcheck.return("a"),
      qcheck.return("é"),
      qcheck.return("€"),
      qcheck.return("😀"),
      qcheck.return(" "),
      qcheck.return("\""),
      qcheck.return("\\"),
    ])
  use characters <- qcheck.run(
    qcheck.default_config()
      |> qcheck.with_seed(qcheck.seed(text_seed))
      |> qcheck.with_test_count(40),
    qcheck.generic_list(character, qcheck.bounded_int(1, 40)),
  )
  fits(string.repeat(string.concat(characters), 700))
}

/// A record that holds a text everywhere it can is still small enough, and is JSON.
fn fits(text: String) -> Nil {
  let masking = call_record.masking([])
  let refused =
    call_record.Refused(
      arguments: call_record.arguments(masking, command(text)),
      reason: call_record.sentence(masking, text),
    )
  let long =
    call_record.Call(
      ..call(),
      name: string.repeat("\u{0001}", 5000),
      strand: Some(text),
    )
  let record = call_record.encode(long, refused)

  assert string.byte_size(record) <= record_limit
  let assert Ok(_) = json.parse(record) as "a record is JSON"
  Nil
}

pub fn a_result_says_how_the_call_ended_test() {
  let masking = call_record.masking([held])
  let answer = fn(is_error) {
    message.ToolResultMessage(
      tool_call_id: "c",
      tool_name: "bash",
      content: [
        message.ToolResultText(text: "one " <> held, text_signature: None),
        message.ToolResultText(text: "two", text_signature: None),
      ],
      details: None,
      usage: None,
      added_tool_names: None,
      is_error:,
      timestamp: 0,
    )
  }
  let good =
    call_record.encode(call(), call_record.outcome(masking, answer(False)))
  let bad =
    call_record.encode(call(), call_record.outcome(masking, answer(True)))

  assert string.contains(good, "\"ending\":\"ok\"")
  assert string.contains(bad, "\"ending\":\"error\"")
  assert part(good, "result", "text") == json.String("one <redacted>\ntwo")
}

pub fn a_programs_bytes_are_shown_as_text_when_they_are_text_test() {
  let shown =
    call_record.shown(
      msgpack.MapValue([
        #(msgpack.StringValue("text"), msgpack.BinaryValue(<<"hi":utf8>>)),
        #(msgpack.StringValue("bytes"), msgpack.BinaryValue(<<255, 0>>)),
        #(msgpack.IntValue(3), msgpack.ArrayValue([msgpack.NilValue])),
      ]),
    )

  assert shown
    == json.Object([
      #("text", json.String("hi")),
      #("bytes", json.String("/wA=")),
      #("3", json.Array([json.Null])),
    ])
}
