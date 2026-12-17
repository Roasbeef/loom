//// The cell codecs and the model-answer decoders: round trips, refusals, and
//// the property that every decoder is total on arbitrary JSON.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck
import session_view/insight/answer
import session_view/insight/brief
import session_view/insight/codec
import session_view/insight/drops
import session_view/insight/fact
import session_view/insight/progress
import session_view/insight/state

const sweep_seed = 20_261_133

fn a_fact() -> fact.Fact {
  fact.Fact(
    n: 5,
    kind: fact.Caveat,
    says: fact.Says("not tested on CI", Some("the run was skipped")),
    basis: fact.FromResult,
    cites: ["e1", "e2"],
    quote: "skipped",
    links: [fact.Link(fact.Resolves, 2), fact.Link(fact.Corrects, 4)],
    at: 1_796_049_600_000,
  )
}

fn a_withheld_fact() -> fact.Fact {
  fact.Fact(..a_fact(), says: fact.Withheld(fact.ByPerson("Alice", "p-1")))
}

fn a_claim() -> fact.Claim {
  fact.Claim(
    n: 3,
    act: fact.Approved,
    text: "approved the first part",
    principal: "principal-alice",
    name: "Alice",
    message: "e9",
    quote: "do the first part",
    accepts: Some(fact.Accepts("e8", "fix the retry loop")),
    at: 1_796_049_600_000,
  )
}

fn a_progress() -> progress.Progress {
  progress.Progress(
    ends: [
      progress.End("e20", 20, 1_796_049_500_000),
      progress.End("e40", 40, 1_796_049_600_000),
    ],
    gaps: [
      progress.Gap(10, 20, "e20", 1_796_049_700_000, Some(progress.CutOff)),
    ],
    unseen: [state.Unseen(2, 1_796_049_650_000)],
    drops: drops.Drops(..drops.none, withheld: 2, quote_unmatched: 9),
    harness: state.Counts(69, 11),
    briefs: 3,
  )
}

// A state cell written before gaps carried a reason has a gap with no
// "reason" member. It must still read, and read as a gap with no reason.
pub fn a_gap_stored_before_reasons_still_reads_test() {
  let old =
    string.replace(
      codec.progress_to_string(progress.start()),
      "\"gaps\":[]",
      "\"gaps\":[{\"from\":4226,\"to\":4761,\"through\":\"e4761\",\"at\":5}]",
    )

  let assert Ok(one) = codec.progress_of_string(old) as "an old gap cell reads"

  assert one.gaps == [progress.Gap(4226, 4761, "e4761", 5, None)]
}

// Each reason reads back as written, a word this build does not know reads as
// no reason, and a reason of the wrong type is refused.
pub fn a_gap_reason_reads_back_or_degrades_test() {
  let cell = fn(member: String) {
    let text =
      codec.progress_to_string(
        progress.Progress(..progress.start(), gaps: [
          progress.Gap(1, 2, "e2", 3, None),
        ]),
      )

    string.replace(text, "\"at\":3}", "\"at\":3" <> member <> "}")
  }

  assert codec.progress_of_string(cell(",\"reason\":\"cut_off\""))
    == Ok(
      progress.Progress(..progress.start(), gaps: [
        progress.Gap(1, 2, "e2", 3, Some(progress.CutOff)),
      ]),
    )
  assert codec.progress_of_string(cell(",\"reason\":\"unreadable\""))
    == Ok(
      progress.Progress(..progress.start(), gaps: [
        progress.Gap(1, 2, "e2", 3, Some(progress.Unreadable)),
      ]),
    )
  assert codec.progress_of_string(cell(",\"reason\":\"from_the_future\""))
    == Ok(
      progress.Progress(..progress.start(), gaps: [
        progress.Gap(1, 2, "e2", 3, None),
      ]),
    )
  assert codec.progress_of_string(cell(",\"reason\":7"))
    == Error(codec.Wrong("reason"))
}

fn a_brief() -> brief.Brief {
  let line =
    brief.Line("done", [1, 2], [
      #(1, state.Current),
      #(2, state.ClaimedClosed(fact.Resolves, 3)),
    ])
  let row = brief.Line("open", [4], [#(4, state.Closed(fact.Replaces, 6))])

  brief.Brief(
    at: 1_796_049_600_000,
    through: 6,
    where: [line],
    decisions: [],
    results: [line],
    open: [row],
    changes: [],
    covers: Some(brief.Covers("e40", 40, 1_796_049_600_000)),
    number: 3,
    model: "glm-5.2",
    since: [#(1, 2), #(2, 3), #(4, 3)],
  )
}

pub fn every_cell_round_trips_test() {
  assert codec.fact_of_string(codec.fact_to_string(a_fact())) == Ok(a_fact())
  assert codec.fact_of_string(codec.fact_to_string(a_withheld_fact()))
    == Ok(a_withheld_fact())
  assert codec.claim_of_string(codec.claim_to_string(a_claim()))
    == Ok(a_claim())
  assert codec.progress_of_string(codec.progress_to_string(a_progress()))
    == Ok(a_progress())
  assert codec.progress_of_string(codec.progress_to_string(progress.start()))
    == Ok(progress.start())
  assert codec.spend_of_string(
      codec.spend_to_string(progress.Spend(7, 8, 9, 10)),
    )
    == Ok(progress.Spend(7, 8, 9, 10))
  assert codec.brief_of_string(codec.brief_to_string(a_brief()))
    == Ok(a_brief())
}

pub fn every_author_round_trips_test() {
  list.each(
    [
      fact.ByAgent,
      fact.BySubagent,
      fact.ByPerson("Eve", "p-9"),
      fact.ByTool("bash"),
      fact.ByAttachment,
      fact.ByOther("HARNESS wrote"),
    ],
    fn(author) {
      let one = fact.Fact(..a_fact(), says: fact.Withheld(author))

      assert codec.fact_of_string(codec.fact_to_string(one)) == Ok(one)
    },
  )
}

pub fn a_claim_without_accepts_round_trips_test() {
  let one = fact.Claim(..a_claim(), accepts: None)

  assert codec.claim_of_string(codec.claim_to_string(one)) == Ok(one)
}

pub fn text_that_is_not_json_is_unreadable_test() {
  assert codec.fact_of_string("{") == Error(codec.Unreadable)
  assert codec.spend_of_string("") == Error(codec.Unreadable)
}

pub fn a_value_that_is_not_an_object_is_refused_test() {
  assert codec.fact_of_json(json.Array([])) == Error(codec.NotAnObject)
  assert codec.brief_of_json(json.Null) == Error(codec.NotAnObject)
}

pub fn an_unknown_version_is_refused_and_not_read_as_the_nearest_test() {
  let newer = replace(codec.fact_to_json(a_fact()), "v", json.Int(2))

  assert codec.fact_of_json(newer) == Error(codec.UnknownVersion(2))
  assert codec.fact_of_json(drop_field(codec.fact_to_json(a_fact()), "v"))
    == Error(codec.Missing("v"))
}

pub fn a_decoder_keeps_the_invariants_validation_set_test() {
  let value = codec.fact_to_json(a_fact())

  assert codec.fact_of_json(replace(value, "cites", json.Array([])))
    == Error(codec.Wrong("n or cites"))
  let five = json.Array(list.map(["a", "b", "c", "d", "e"], json.String))

  assert codec.fact_of_json(replace(value, "cites", five))
    == Error(codec.Wrong("n or cites"))

  // A link may not point forward or at the fact itself.
  let forward =
    json.Array([
      json.Object([#("rel", json.String("resolves")), #("to", json.Int(5))]),
    ])

  assert codec.fact_of_json(replace(value, "links", forward))
    == Error(codec.Wrong("links"))
  assert codec.fact_of_json(replace(value, "n", json.Int(0)))
    == Error(codec.Wrong("links"))
}

pub fn a_negative_count_is_refused_test() {
  let value = codec.spend_to_json(progress.Spend(1, 2, 3, 4))

  assert codec.spend_of_json(replace(value, "extract", json.Int(-1)))
    == Error(codec.Wrong("extract"))
}

pub fn a_line_with_no_cite_is_refused_test() {
  let value = codec.brief_to_json(a_brief())
  let line =
    json.Object([
      #("text", json.String("x")),
      #("cites", json.Array([])),
      #("from", json.String("model")),
      #("states", json.Array([])),
    ])

  assert codec.brief_of_json(replace(value, "where", json.Array([line])))
    == Error(codec.Wrong("cites"))
}

pub fn a_counter_added_later_reads_as_zero_in_an_older_cell_test() {
  let value = codec.progress_to_json(a_progress())
  let older = replace(value, "drops", json.Object([#("withheld", json.Int(2))]))
  let assert Ok(read) = codec.progress_of_json(older)

  assert read.drops == drops.Drops(..drops.none, withheld: 2)
}

pub fn the_extract_answer_decodes_and_counts_what_it_skips_test() {
  let text =
    "Here you go:\n```json\n{\"facts\":[{\"kind\":\"event\",\"text\":\"t\",\"why\":\"null\",\"cites\":[\"r1\"],\"quote\":\"q\",\"links\":[{\"rel\":\"resolves\",\"to\":\"f1\"},7]},{\"kind\":3},\"x\"],\"claims\":[{\"act\":\"asked\",\"text\":\"t\",\"message\":\"r2\",\"quote\":\"q\",\"accepts\":\"\"},{}]}\n```"
  let assert Ok(read) = answer.parse_extract(text)

  assert read.malformed == 4
  assert read.facts
    == [
      answer.FactItem(
        "event",
        "t",
        None,
        ["r1"],
        "q",
        [answer.LinkItem("resolves", "f1")],
        1,
      ),
    ]
  assert read.claims == [answer.ClaimItem("asked", "t", "r2", "q", None)]
}

pub fn an_extract_answer_must_hold_a_facts_list_test() {
  assert answer.parse_extract("{\"claims\": []}") == Error(answer.WrongShape)
  assert answer.parse_extract("[]") == Error(answer.NotJson)
  assert answer.parse_extract("{\"facts\": 1}") == Error(answer.WrongShape)
}

pub fn the_brief_answer_decodes_five_lists_test() {
  let assert Ok(read) =
    answer.parse_brief(
      "{\"where\":[{\"text\":\"a\",\"facts\":[\"f1\"]}],\"open\":[{\"text\":\"b\"}],\"changes\":[]}",
    )

  assert read.where == [answer.LineItem("a", ["f1"])]
  assert read.open == []
  assert read.malformed == 1
  assert answer.parse_brief("{\"nothing\": 1}") == Error(answer.WrongShape)
}

// Every decoder reads any JSON value without crashing, and what it reads is
// stable: encoding it and decoding again gives it back.
pub fn every_decoder_is_total_on_arbitrary_json_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(500)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))

  qcheck.run(config, json_generator(3), fn(value) {
    assert_stable(
      codec.fact_of_json(value),
      codec.fact_of_json,
      codec.fact_to_json,
    )
    assert_stable(
      codec.claim_of_json(value),
      codec.claim_of_json,
      codec.claim_to_json,
    )
    assert_stable(
      codec.progress_of_json(value),
      codec.progress_of_json,
      codec.progress_to_json,
    )
    assert_stable(
      codec.spend_of_json(value),
      codec.spend_of_json,
      codec.spend_to_json,
    )
    assert_stable(
      codec.brief_of_json(value),
      codec.brief_of_json,
      codec.brief_to_json,
    )

    let _ = answer.extract_of_json(value)
    let _ = answer.brief_of_json(value)
    Nil
  })
}

// A valid cell with one field replaced by anything reads or is refused. The
// plain random values above rarely get past the version check, so this
// reaches the field readers.
pub fn a_valid_cell_with_one_field_replaced_is_still_read_totally_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(500)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator =
    qcheck.tuple3(qcheck.bounded_int(0, 6), field_name(), json_generator(2))

  qcheck.run(config, generator, fn(drawn) {
    let #(which, key, value) = drawn

    case which {
      0 ->
        assert_stable(
          codec.fact_of_json(replace(codec.fact_to_json(a_fact()), key, value)),
          codec.fact_of_json,
          codec.fact_to_json,
        )
      1 ->
        assert_stable(
          codec.fact_of_json(replace(
            codec.fact_to_json(a_withheld_fact()),
            key,
            value,
          )),
          codec.fact_of_json,
          codec.fact_to_json,
        )
      2 ->
        assert_stable(
          codec.claim_of_json(replace(
            codec.claim_to_json(a_claim()),
            key,
            value,
          )),
          codec.claim_of_json,
          codec.claim_to_json,
        )
      3 ->
        assert_stable(
          codec.progress_of_json(replace(
            codec.progress_to_json(a_progress()),
            key,
            value,
          )),
          codec.progress_of_json,
          codec.progress_to_json,
        )
      4 ->
        assert_stable(
          codec.brief_of_json(replace(
            codec.brief_to_json(a_brief()),
            key,
            value,
          )),
          codec.brief_of_json,
          codec.brief_to_json,
        )
      5 ->
        assert_stable(
          codec.spend_of_json(replace(
            codec.spend_to_json(progress.Spend(1, 2, 3, 4)),
            key,
            value,
          )),
          codec.spend_of_json,
          codec.spend_to_json,
        )
      _ -> {
        let _ =
          answer.extract_of_json(replace(
            json.Object([#("facts", json.Array([]))]),
            key,
            value,
          ))
        Nil
      }
    }
  })
}

// Arbitrary text, including text that is nearly JSON, never crashes the text
// entry points either.
pub fn the_text_entry_points_are_total_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 2))

  qcheck.run(config, qcheck.string(), fn(text) {
    let _ = codec.fact_of_string(text)
    let _ = codec.claim_of_string(text)
    let _ = codec.progress_of_string(text)
    let _ = codec.spend_of_string(text)
    let _ = codec.brief_of_string(text)
    let _ = answer.parse_extract(text)
    let _ = answer.parse_brief("{" <> text <> "}")
    Nil
  })
}

fn assert_stable(
  read: Result(a, codec.Refusal),
  decode: fn(JsonValue) -> Result(a, codec.Refusal),
  encode: fn(a) -> JsonValue,
) -> Nil {
  case read {
    Ok(cell) -> {
      assert decode(encode(cell)) == Ok(cell)
      Nil
    }
    Error(_) -> Nil
  }
}

fn replace(value: JsonValue, key: String, new: JsonValue) -> JsonValue {
  case value {
    json.Object(fields) ->
      json.Object(case list.key_find(fields, key) {
        Ok(_) ->
          list.map(fields, fn(field) {
            case field.0 == key {
              True -> #(key, new)
              False -> field
            }
          })
        Error(Nil) -> list.append(fields, [#(key, new)])
      })
    other -> other
  }
}

fn drop_field(value: JsonValue, key: String) -> JsonValue {
  case value {
    json.Object(fields) ->
      json.Object(list.filter(fields, fn(field) { field.0 != key }))
    other -> other
  }
}

/// Keys the cells use, so replacements land on real fields.
fn field_name() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("v"), [
    qcheck.return("n"),
    qcheck.return("kind"),
    qcheck.return("says"),
    qcheck.return("basis"),
    qcheck.return("cites"),
    qcheck.return("quote"),
    qcheck.return("links"),
    qcheck.return("at"),
    qcheck.return("act"),
    qcheck.return("accepts"),
    qcheck.return("cursor"),
    qcheck.return("gaps"),
    qcheck.return("unseen"),
    qcheck.return("drops"),
    qcheck.return("harness"),
    qcheck.return("where"),
    qcheck.return("open"),
    qcheck.return("extract"),
    qcheck.return("withheld"),
    qcheck.return("text"),
    qcheck.return("why"),
  ])
}

/// Arbitrary JSON of nesting at most `depth`.
fn json_generator(depth: Int) -> qcheck.Generator(JsonValue) {
  let leaf = [
    qcheck.map(qcheck.bool(), json.Bool),
    qcheck.map(qcheck.bounded_int(-5, 80), json.Int),
    qcheck.map(qcheck.string(), json.String),
    qcheck.map(
      qcheck.from_generators(qcheck.return("agent"), [
        qcheck.return("result"),
        qcheck.return("decision"),
        qcheck.return("resolves"),
        qcheck.return("model"),
        qcheck.return("current"),
      ]),
      json.String,
    ),
  ]

  case depth {
    0 -> qcheck.from_generators(qcheck.return(json.Null), leaf)
    _ -> {
      let inner = json_generator(depth - 1)
      let array =
        qcheck.map(
          qcheck.generic_list(inner, qcheck.bounded_int(0, 3)),
          json.Array,
        )
      let object =
        qcheck.map(
          qcheck.generic_list(
            qcheck.tuple2(field_name(), inner),
            qcheck.bounded_int(0, 5),
          ),
          fn(fields) { json.Object(unique_keys(fields)) },
        )

      qcheck.from_generators(qcheck.return(json.Null), [array, object, ..leaf])
    }
  }
}

/// Drops repeated keys, which `json.to_string` of a hand-built value would
/// write and `json.parse` would refuse.
fn unique_keys(
  fields: List(#(String, JsonValue)),
) -> List(#(String, JsonValue)) {
  list.fold(fields, [], fn(kept, field) {
    case list.key_find(kept, field.0) {
      Ok(_) -> kept
      Error(Nil) -> list.append(kept, [field])
    }
  })
}

pub fn a_reopened_standing_round_trips_test() {
  let line =
    brief.Line("x", [1, 2, 3], [
      #(1, state.Reopened(fact.Corrects, 2, 3)),
    ])
  let one =
    brief.Brief(
      at: 1,
      through: 3,
      where: [],
      decisions: [],
      results: [],
      open: [line],
      changes: [],
      covers: None,
      number: 1,
      model: "m",
      since: [#(1, 1), #(2, 1), #(3, 1)],
    )

  assert codec.brief_of_string(codec.brief_to_string(one)) == Ok(one)
}

// What the encoder writes the decoder reads back, for times of either sign and
// for text outside ASCII.
pub fn generated_cells_round_trip_with_negative_times_and_wide_text_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 9))
  let generator =
    qcheck.tuple3(
      qcheck.bounded_int(-5000, 5000),
      qcheck.string(),
      qcheck.bounded_int(1, 8),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(at, text, n) = drawn
    let long = string.repeat("é字🙂", 70)
    let one =
      fact.Fact(
        n: n + 1,
        kind: fact.Event,
        says: fact.Says(text <> long, Some(long)),
        basis: fact.FromClaim,
        cites: ["e1"],
        quote: text,
        links: [fact.Link(fact.Corrects, n)],
        at: at,
      )
    let mine =
      fact.Claim(
        n: n,
        act: fact.Chose,
        text: long,
        principal: string.slice(text, 0, 10),
        name: string.repeat("é字🙂", 17),
        message: "e2",
        quote: text,
        accepts: None,
        at: at,
      )

    assert codec.fact_of_string(codec.fact_to_string(one)) == Ok(one)
    assert codec.claim_of_string(codec.claim_to_string(mine)) == Ok(mine)

    let stored =
      progress.Progress(
        ..progress.start(),
        ends: [progress.End(text, 5, at)],
        gaps: [progress.Gap(1, 2, text, at, None)],
        unseen: [state.Unseen(1, at)],
      )

    assert codec.progress_of_string(codec.progress_to_string(stored))
      == Ok(stored)
  })
}
