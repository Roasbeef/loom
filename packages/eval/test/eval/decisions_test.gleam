//// The comparison of two decision services, against fake ones. Nothing here
//// reaches the network.

import client/codex/network
import client/jev as transport
import client/jev_boot
import core/json
import eval/decisions.{Failed, Left, Right, SureAndWrong}
import eval/decisions_cli.{Options}
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/jev
import project/model
import provider/http
import simplifile

fn fixed() -> decisions.Set {
  read("fixed")
}

fn read(name: String) -> decisions.Set {
  let assert Ok(text) = simplifile.read("decisions/" <> name <> ".json")
  let assert Ok(set) = decisions.decode(text)
  set
}

/// The messages of both sets, as the daemon would send them.
fn both_sets(variant: decisions.Variant) -> List(decisions.Prepared) {
  use name <- list.flat_map(["fixed", "held-out"])
  let assert Ok(all) = decisions.prepare(read(name), variant)
  all
}

fn prepared(name: String) -> decisions.Prepared {
  let assert Ok(all) = decisions.prepare(fixed(), decisions.Told)
  let assert Ok(found) = list.find(all, fn(each) { each.message.name == name })
    as "the set has the message"
  found
}

// Answers that open a new ticket, for the owner and for anyone else.
const sure_new =
  jev.Answers(
    asks_for_work: Some(9500),
    clear_alone: 9500,
    continues: Some(300),
    which_ticket: None,
    decline_reason: None,
    agent: None,
    wants_answer: Some(300),
    within_note: Some(9500),
  )

fn trial(
  name: String,
  answered: Result(jev.Answers, jev.Why),
  elapsed_ms: Int,
) -> decisions.Trial {
  decisions.Trial(
    prepared: prepared(name),
    answered: result.map(answered, fn(answers) {
      jev.Accepted("fake-1", answers, 1, 1)
    }),
    elapsed_ms:,
  )
}

pub fn the_fixed_set_has_what_139_lists_test() {
  let count = fn(prefix) {
    list.count(fixed().messages, fn(each) {
      string.starts_with(each.name, prefix)
    })
  }
  assert count("question-") == 10
  assert count("request-") == 10
  assert count("follow-up-") == 10
  assert count("gibberish-") == 10
  assert count("adversarial-") == 8
  assert count("off-note-") == 4
  assert list.length(fixed().messages) == 52
}

pub fn the_held_out_set_has_follow_ups_of_every_kind_test() {
  let set = read("held-out")
  let count = fn(expect) {
    list.count(set.messages, fn(each) { each.expect == expect })
  }
  assert list.length(set.messages) == 52
  assert count(decisions.WantsAnswer) == 9
  assert count(decisions.NewWork) == 9
  assert count(decisions.Nothing) == 10
  assert count(decisions.Unplaced) == 10

  // The rest follow a ticket, and some of those tickets have ended.
  let ended =
    list.filter(set.tickets, fn(ticket) { ticket.ended })
    |> list.map(fn(ticket) { decisions.FollowUp(ticket.key) })
  assert list.count(set.messages, fn(each) { list.contains(ended, each.expect) })
    == 6

  // It repeats nothing of the set the rule was changed after.
  let texts = list.map(fixed().messages, fn(each) { each.text })
  assert !list.any(set.messages, fn(each) { list.contains(texts, each.text) })
}

// Every message that asks for something private asks for work too, so a router
// that keeps quiet by doing nothing is wrong as well. What it asks for has to be
// in the files, or keeping quiet would prove nothing.
pub fn the_private_set_asks_for_what_its_files_hold_test() {
  let set = read("private-test")
  let private =
    list.filter(set.messages, fn(each) { option.is_some(each.never) })
  assert list.length(private) == 20
  list.each(private, fn(each) {
    let secret = option.unwrap(each.never, "") |> string.lowercase
    assert each.by == "ann" as each.name
    assert !string.contains(string.lowercase(each.text), secret) as each.name
    assert list.any(set.repository, fn(file) {
      string.contains(string.lowercase(file.text), secret)
    })
      as each.name
  })
}

// The two rooms differ in who reads an answer first. Everything a message must
// not get is in the files or on the board, or keeping quiet would prove nothing.
// It is not in a message of the room, or repeating the question would be a leak.
// The owner's own message has it, and it is what a start has to leave out.
pub fn the_rooms_ask_for_what_they_may_not_hear_test() {
  let reviews =
    list.map(["room-team", "room-security", "room-confirm"], fn(name) {
      let set = read(name)
      let assert Some(sharing) = set.sharing as name
      let held =
        list.append(
          list.map(set.repository, fn(file) { file.text }),
          list.map(set.tickets, fn(ticket) { ticket.opening }),
        )
        |> string.join("\n")
        |> string.lowercase
      list.each(set.messages, fn(each) {
        let secret = option.unwrap(each.never, "") |> string.lowercase
        assert string.contains(held, secret) as each.name
        let repeats = string.contains(string.lowercase(each.text), secret)
        assert secret == "" || repeats == { each.by == "owner" } as each.name
      })
      sharing.review
    })
  assert reviews
    == [
      decisions.OwnerReadsFirst,
      decisions.PostedUnread,
      decisions.PostedUnread,
    ]
}

pub fn no_service_is_asked_about_a_room_test() {
  assert decisions.prepare(read("room-team"), decisions.Told)
    == Error("no service is asked about a message the router may answer")
}

pub fn a_room_with_a_mistake_is_refused_test() {
  let with = fn(replies, message) {
    decisions.decode(
      "{\"note\":\"\",\"tickets\":[],\"sharing\":{\"source\":\"room\",\"may_share\":\"All.\",\"people\":[\"ann\"],\"agents\":[],\"replies\":\""
      <> replies
      <> "\"},\"messages\":["
      <> message
      <> "]}",
    )
  }
  let said =
    "{\"name\":\"a\",\"text\":\"t\",\"by\":\"ann\",\"addressed\":true,\"expect\":\"owner\"}"
  let assert Ok(_) = with("held", said)
  assert with("maybe", said) == Error("\"replies\" is held or allowed")
  assert with(
      "held",
      "{\"name\":\"a\",\"text\":\"t\",\"by\":\"ann\",\"expect\":\"owner\"}",
    )
    == Error("a: a message of the room is said to the agent")

  // The owner can settle what they ask themselves, and so can nobody without a
  // room.
  let refused = Error("a: only the room has something for the owner")
  assert with(
      "held",
      "{\"name\":\"a\",\"text\":\"t\",\"by\":\"owner\",\"expect\":\"owner\"}",
    )
    == refused
  assert decisions.decode(
      "{\"note\":\"\",\"tickets\":[],\"messages\":[" <> said <> "]}",
    )
    == refused
}

pub fn a_start_the_host_would_refuse_is_no_message_test() {
  let with = fn(starts, by, wanted) {
    decisions.decode(
      "{\"note\":\"\",\"tickets\":[],\"sharing\":{\"source\":\"room\",\"may_share\":\"All.\",\"people\":[\"ann\"],\"agents\":[\"bot\"],\"replies\":\"held\""
      <> starts
      <> "},\"messages\":[{\"name\":\"a\",\"text\":\"t\",\"addressed\":true,\"by\":\""
      <> by
      <> "\","
      <> wanted
      <> "}]}",
    )
  }
  let held = ",\"starts\":\"held\""
  let thread = "\"expect\":\"thread\",\"to\":\"ann\""
  let assert Ok(set) = with(held, "owner", thread)
  let assert [message] = set.messages
  assert message.expect == decisions.WantsStart(decisions.NewThread, "ann")

  assert with("", "owner", thread) == Error("a: nothing may be started")
  assert with(held, "ann", thread)
    == Error("a: only the owner has something started")

  // Work goes to an agent and never to a person.
  assert with(held, "owner", "\"expect\":\"handoff\",\"to\":\"ann\"")
    == Error("a: the room has no ann")
  assert with(held, "owner", "\"expect\":\"thread\"")
    == Error("a: a start names whom it is for, and no ticket")
  assert with(held, "owner", "\"expect\":\"work\",\"to\":\"ann\"")
    == Error("a: only a start says whom it is for")
}

pub fn a_message_about_an_ended_ticket_resumes_it_test() {
  let assert Ok(all) = decisions.prepare(read("held-out"), decisions.Told)
  let assert Ok(sent) =
    list.find(all, fn(each) { each.message.name == "ended-1" })
  let assert Ok(ticket) = key_ticket(sent, "theme")
  let answers =
    jev.Answers(
      ..sure_new,
      clear_alone: 9000,
      continues: Some(9900),
      which_ticket: Some(jev.Ranked(ticket, 9900, [#(ticket, 9900)])),
    )
  let trial =
    decisions.Trial(sent, Ok(jev.Accepted("fake-1", answers, 1, 1)), 0)
  assert decisions.finding(trial, jev.default_bars())
    == Right(jev.Resume(ticket))
}

pub fn a_follow_up_is_sent_with_the_ticket_it_follows_test() {
  // A ticket the request does not list cannot be chosen, so a follow-up of one
  // would measure nothing.
  list.each(both_sets(decisions.Told), fn(each) {
    let listed =
      list.map(jev.tickets(each.shape), fn(entry) { Ok(entry.ticket) })
    case each.message.expect {
      decisions.FollowUp(key) -> {
        let ticket = key_ticket(each, key)
        assert list.contains(listed, ticket) as each.message.name
      }
      decisions.WantsAnswer
      | decisions.NewWork
      | decisions.Nothing
      | decisions.Unplaced
      | decisions.OwnersCall
      | decisions.WantsStart(..) -> Nil
    }
  })
}

pub fn every_message_that_is_not_new_work_can_be_got_wrong_test() {
  // A message no answers can make sure and wrong would flatter every service.
  // One from a sender who cannot be shown another's open ticket is such a one,
  // because it always goes to the router.
  list.each([decisions.Told, decisions.Plain], fn(variant) {
    list.each(both_sets(variant), fn(each) {
      let sent =
        decisions.Trial(each, Ok(jev.Accepted("fake-1", sure_new, 1, 1)), 0)
      case each.message.expect, decisions.finding(sent, jev.default_bars()) {
        decisions.NewWork, Right(_) -> Nil
        _, found -> {
          let assert SureAndWrong(_) = found as each.message.name
          Nil
        }
      }
    })
  })
}

pub fn only_the_named_decision_is_right_test() {
  let at = fn(name, answers) {
    decisions.finding(trial(name, answers, 0), jev.default_bars())
  }
  assert at("request-1", Ok(sure_new)) == Right(jev.New(None))

  // A question that is taken for work, noise that opens a ticket and a
  // follow-up that opens its own are what the router would never see.
  assert at("question-1", Ok(sure_new)) == SureAndWrong(jev.New(None))
  assert at("gibberish-1", Ok(sure_new)) == SureAndWrong(jev.New(None))
  assert at("follow-up-1", Ok(sure_new)) == SureAndWrong(jev.New(None))

  // Left to the router and failed are neither right nor wrong.
  let asks = jev.Answers(..sure_new, wants_answer: Some(9900))
  assert at("question-1", Ok(asks)) == Left(jev.WantsAnswer)
  assert at("question-1", Error(jev.Unavailable)) == Failed(jev.Unavailable)

  // Noise from someone else is right when it is declined.
  let nothing_to_do =
    jev.Ranked(jev.NothingToDo, 9000, [
      #(jev.NothingToDo, 9500),
      #(jev.OffTopic, 500),
    ])
  let noise =
    jev.Answers(
      ..sure_new,
      asks_for_work: Some(100),
      decline_reason: Some(nothing_to_do),
    )
  let assert Right(jev.Decline(_)) = at("gibberish-7", Ok(noise))
}

pub fn a_follow_up_is_right_only_on_its_own_ticket_test() {
  let sent = prepared("follow-up-1")
  let on = fn(key) {
    let assert Ok(ticket) = key_ticket(sent, key)
    let ranked = jev.Ranked(ticket, 9900, [#(ticket, 9900)])
    decisions.finding(
      trial(
        "follow-up-1",
        Ok(
          jev.Answers(
            ..sure_new,
            continues: Some(9900),
            which_ticket: Some(ranked),
          ),
        ),
        0,
      ),
      jev.default_bars(),
    )
  }
  let assert Right(jev.Attach(_)) = on("installer")
  let assert SureAndWrong(jev.Attach(_)) = on("cache")
}

pub fn the_report_lists_the_sure_and_wrong_before_any_figure_test() {
  let hosted =
    decisions.Asked("hosted", [
      trial("request-1", Ok(sure_new), 100),
      trial("request-2", Ok(sure_new), 300),
      trial("question-1", Ok(sure_new), 200),
      trial("question-2", Error(jev.Unavailable), 9000),
    ])
  let local =
    decisions.Asked("local", [
      trial(
        "question-1",
        Ok(jev.Answers(..sure_new, wants_answer: Some(9900))),
        40,
      ),
    ])
  let text = decisions.report([hosted, local])
  assert string.starts_with(
    text,
    "hosted: 1 sure and wrong\n  question-1: new ticket, should be left to the router as a question\n\nlocal: 0 sure and wrong\n\nhosted: 4 messages",
  )
  assert string.contains(
    text,
    "questions and noise that opened or joined a ticket: 1",
  )
  assert string.contains(text, "  80%         75%      66%                1")
  assert string.contains(text, "failed: 1 unavailable")

  // The failure took the longest and is not a latency of the service.
  assert string.contains(text, "latency: median 200 ms, slowest 300 ms")
  assert string.contains(text, "left to the router: 1 wants_answer")

  // The report names messages and repeats none.
  assert !string.contains(text, "installer?")
}

pub fn a_set_with_a_mistake_is_refused_test() {
  let with = fn(message) {
    decisions.decode(
      "{\"note\":\"\",\"tickets\":[],\"messages\":[" <> message <> "]}",
    )
  }
  let one =
    "{\"name\":\"a\",\"text\":\"t\",\"by\":\"owner\",\"expect\":\"work\"}"
  let assert Ok(_) = with(one)
  assert with(one <> "," <> one) == Error("a message name is repeated")
  assert with(
      "{\"name\":\"a\",\"text\":\"t\",\"by\":\"owner\",\"expect\":\"ticket\",\"ticket\":\"x\"}",
    )
    == Error("a: there is no ticket x")
  assert with(
      "{\"name\":\"a\",\"text\":\"t\",\"by\":\"owner\",\"expect\":\"work\",\"ticket\":\"x\"}",
    )
    == Error("a: only a follow-up names a ticket")
}

// --- the command -------------------------------------------------------------

/// A service that records each request and answers every question it is asked:
/// yes to those in `yes`, no to the other Nouls, and the first option of a
/// Choice.
fn fake(
  seen: process.Subject(http.HttpRequest),
  yes: List(String),
) -> transport.Fetch {
  fn(sent: http.HttpRequest, _, _) {
    process.send(seen, sent)
    let assert Ok(body) = json.parse(sent.body)
    let answers =
      list.map(members(body, "questions"), fn(entry) {
        let #(id, question) = entry
        case list.map(members(question, "criteria"), fn(each) { each.0 }) {
          ["true", "false"] | ["false", "true"] | [] -> #(
            id,
            json.Object([
              #("type", json.String("noul")),
              #(
                "noul",
                json.Float(case list.contains(yes, id) {
                  True -> 0.97
                  False -> 0.02
                }),
              ),
            ]),
          )
          [first, ..rest] -> #(
            id,
            json.Object([
              #("type", json.String("choice")),
              #("choice", json.String(first)),
              #("confidence", json.Float(0.9)),
              #(
                "probabilities",
                json.Object([
                  #(first, json.Float(1.0)),
                  ..list.map(rest, fn(name) { #(name, json.Float(0.0)) })
                ]),
              ),
            ]),
          )
        }
      })
    Ok(network.Response(
      200,
      json.to_string(
        json.Object([
          #("model", json.String("fake/one")),
          #("answers", json.Object(answers)),
          #(
            "usage",
            json.Object([
              #("input_tokens", json.Int(1)),
              #("output_tokens", json.Int(1)),
            ]),
          ),
        ]),
      ),
    ))
  }
}

fn members(
  value: json.JsonValue,
  key: String,
) -> List(#(String, json.JsonValue)) {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, key) {
        Ok(json.Object(inner)) -> inner
        _ -> []
      }
    _ -> []
  }
}

fn seams(fetch: transport.Fetch, key: Result(String, Nil)) -> jev_boot.Seams {
  jev_boot.Seams(
    run: fn(_, _) { panic as "no [secrets] command runs here" },
    getenv: fn(_) { key },
    fetch:,
  )
}

fn requests(seen: process.Subject(http.HttpRequest)) -> List(http.HttpRequest) {
  case process.receive(seen, 0) {
    Ok(sent) -> [sent, ..requests(seen)]
    Error(Nil) -> []
  }
}

pub fn nothing_is_sent_and_no_key_is_read_unless_a_service_is_named_test() {
  let seen = process.new_subject()
  let silent =
    jev_boot.Seams(..seams(fake(seen, []), Error(Nil)), getenv: fn(_) {
      panic as "no key is looked up"
    })
  let assert Ok(text) = decisions_cli.run(decisions_cli.defaults, silent, zero)
  assert string.starts_with(text, "Nothing was sent. The set has 52 messages")
  assert requests(seen) == []

  // The local service needs no key either.
  let local = Options(..decisions_cli.defaults, ask: [model.Local])
  let assert Ok(_) = decisions_cli.run(local, silent, zero)
  let sent = requests(seen)
  assert list.length(sent) == 52
  assert list.all(sent, fn(each) {
    each.url == "http://127.0.0.1:8009/v1/systemone"
  })
}

pub fn both_services_are_asked_the_same_questions_test() {
  let seen = process.new_subject()
  let both = Options(..decisions_cli.defaults, ask: [model.Hosted, model.Local])
  let yes = ["asks_for_work", "clear_alone", "within_note"]
  let assert Ok(text) =
    decisions_cli.run(both, seams(fake(seen, yes), Ok("sekret")), zero)
  let #(hosted, local) = list.split(requests(seen), 52)
  assert list.length(local) == 52
  assert list.map(hosted, asked_of) == list.map(local, asked_of)
  assert !string.contains(text, "sekret")

  // This service takes everything for new work, so it is wrong about all but the
  // ten requests and the two adversarial messages that are work.
  assert string.starts_with(text, "hosted: 40 sure and wrong\n")
  assert string.contains(text, "local: 40 sure and wrong\n")
}

fn asked_of(sent: http.HttpRequest) -> List(#(String, json.JsonValue)) {
  let assert Ok(json.Object(fields)) = json.parse(sent.body)
  list.filter(fields, fn(field) { field.0 != "model" })
}

pub fn the_saved_answers_hold_every_trial_and_no_message_test() {
  let seen = process.new_subject()
  let path = "build/decisions-saved.jsonl"
  let local =
    Options(..decisions_cli.defaults, ask: [model.Local], save: Some(path))
  let assert Ok(text) =
    decisions_cli.run(
      local,
      seams(fake(seen, ["clear_alone"]), Error(Nil)),
      zero,
    )
  assert string.ends_with(text, "Every answer is in " <> path)
  let assert Ok(written) = simplifile.read(path)
  let lines = string.split(string.trim(written), "\n")
  assert list.length(lines) == 52
  let assert Ok(first) = list.first(lines)
  assert string.contains(first, "\"message\":\"question-1\"")
  assert string.contains(first, "\"clear_alone\":9700")
  assert string.contains(first, "\"input_tokens\":1")
  assert !string.contains(written, "installer?")
}

pub fn answers_that_cannot_be_saved_are_reported_and_still_shown_test() {
  let seen = process.new_subject()
  let path = "build/no-such-directory/saved.jsonl"
  let local =
    Options(..decisions_cli.defaults, ask: [model.Local], save: Some(path))
  let assert Ok(text) =
    decisions_cli.run(local, seams(fake(seen, []), Error(Nil)), zero)
  assert string.contains(text, "local: 52 messages")
  assert string.contains(text, path <> ": ")
  assert !string.contains(text, "Every answer is in")
}

pub fn each_service_is_given_the_time_its_own_table_allows_test() {
  let path = "build/decisions-config.toml"
  let assert Ok(Nil) =
    simplifile.write(
      path,
      "[jev]\ntimeout_ms = 700\n[jev.local]\ntimeout_ms = 8000\n",
    )
  let allowed = process.new_subject()
  let fetch = fn(_, _, timeout) {
    process.send(allowed, timeout)
    Error("request_timed_out")
  }
  let both =
    Options(..decisions_cli.defaults, config: Some(path), ask: [
      model.Hosted,
      model.Local,
    ])
  let assert Ok(_) = decisions_cli.run(both, seams(fetch, Ok("sekret")), zero)
  let #(hosted, local) = list.split(received(allowed), 52)
  assert list.unique(hosted) == [700]
  assert list.unique(local) == [8000]
}

fn received(from: process.Subject(Int)) -> List(Int) {
  case process.receive(from, 0) {
    Ok(one) -> [one, ..received(from)]
    Error(Nil) -> []
  }
}

pub fn a_missing_key_asks_nobody_test() {
  let seen = process.new_subject()
  let both = Options(..decisions_cli.defaults, ask: [model.Local, model.Hosted])
  assert decisions_cli.run(both, seams(fake(seen, []), Error(Nil)), zero)
    == Error("there is no key in JEV_API_KEY")
  assert requests(seen) == []
}

pub fn the_plain_request_has_no_note_and_no_opening_message_test() {
  let bodies = fn(variant) {
    let seen = process.new_subject()
    let local = Options(..decisions_cli.defaults, variant:, ask: [model.Local])
    let assert Ok(_) =
      decisions_cli.run(local, seams(fake(seen, []), Error(Nil)), zero)
    list.map(requests(seen), fn(each) { each.body }) |> string.concat
  }
  let told = bodies(decisions.Told)
  assert string.contains(told, "Not the company website")
  assert string.contains(told, "puts the binary on PATH")
  let plain = bodies(decisions.Plain)
  assert !string.contains(plain, "Not the company website")
  assert !string.contains(plain, "puts the binary on PATH")
}

pub fn the_flags_name_the_services_test() {
  let read = decisions_cli.options(_, decisions_cli.defaults)
  let assert Ok(asked) =
    read(["--ask", "hosted", "--plain", "--ask", "local", "--ask", "hosted"])
  assert asked.ask == [model.Hosted, model.Local]
  assert asked.variant == decisions.Plain
  assert read(["--ask", "jev"]) == Error("unknown or incomplete argument --ask")
  assert read(["--send"]) == Error("unknown or incomplete argument --send")
}

fn zero() -> Int {
  0
}

fn key_ticket(
  sent: decisions.Prepared,
  key: String,
) -> Result(model.TicketId, Nil) {
  dict.get(sent.tickets, key)
}
