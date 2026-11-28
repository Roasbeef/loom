//// Slice 0 of insight triage: the offline test of whether a cheap model's
//// order beats newest first at putting the rows the owner would open first
//// among the top three (`docs/design-notes/insight-triage.md`, sections 8.3
//// and 9). It is a developer script. It adds no protocol change and no daemon
//// code, and it reads only copies of the owner's stores.
////
//// ```text
//// gleam run -m insight_slice0 -- select  <dir>
//// gleam run -m insight_slice0 -- sheet   <dir>
//// gleam run -m insight_slice0 -- run     <dir> <loom.toml> <role>
//// JEV_API_KEY=... gleam run -m insight_slice0 -- run-jev <dir> [model]
//// gleam run -m insight_slice0 -- verdict <dir>
//// ```
////
//// `<dir>` holds `store/catalogue.db` and `store/sessions/<id>.db`, which are
//// copies made with `sqlite3 <source> ".backup '<copy>'"`. Nothing here opens
//// a live store: the session layer takes a writer lease on open, and a copy
//// is the only file it may take one on. A copy of a live session may carry
//// an unexpired lease, so the stores are opened under a clock far in the
//// future, which makes any such lease expired.
////
//// ## Flow
////
//// `select` → `sheet` → the owner marks the sheet → `run` → `verdict`
////
//// 1. `select` rebuilds each finished session's lane with the projection the
////    web view uses (`client/insight/lane`), lifts its rows with the
////    classifier, keeps the sessions with at least `minimum_rows` insight
////    rows, and writes the most recent `wanted` of them to `selection.json`.
//// 2. `sheet` writes `label-sheet.md` for the owner and `rows.json` beside it.
//// 3. `run` builds each session's request, sends it through the provider
////    code under the owner's routing for a role, and records the request and
////    the answer under `runs/`. A session whose record already holds the same
////    request is replayed from it and costs nothing.
//// 4. `run-jev` is the second candidate: it sends each session's rows to Jev
////    (`client/insight/jev_request`), one question per row, and records the
////    probabilities under `jev/`. It needs `JEV_API_KEY` in the environment,
////    and without it sends nothing. A record that holds the same request is
////    replayed, so a second run costs nothing.
//// 5. `verdict` reads the marked sheet and the records and prints the
////    comparison, the minimum detectable effect first. Jev's column is its
////    top-three hit rate beside the model's and newest first, with its tokens
////    and latency per session, and reads unavailable for a session with no
////    Jev record.
////
//// ## What is never printed
////
//// The catalogue names the environment variable a key is read from, and the
//// secret store reads it at dispatch. This module prints the role, the entry
//// and the model identifier a record names, and never a key. The Jev key is
//// read from `JEV_API_KEY` into the transport's client and no further: a
//// Jev record holds the request body and the probabilities, and the report
//// names the model Jev reported.

import argv
import client/auxiliary
import client/catalog
import client/insight/answer
import client/insight/guard
import client/insight/jev_ask
import client/insight/jev_record
import client/insight/jev_request
import client/insight/lane
import client/insight/record
import client/insight/request
import client/insight/score
import client/insight/sheet
import client/internal/ffi_os
import client/jev as transport
import core/clock
import core/register
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import jevelin
import machine/strand
import project/jev
import provider/gateway as provider_gateway
import provider/http
import provider/model
import provider/secret
import session/session
import session_view/turns.{type Piece}
import simplifile
import sqlight
import storage/storage
import web_view/view/lifted

/// How many insight rows a session needs to be a candidate for the test.
const minimum_rows = 8

/// How many sessions the sheet asks the owner to mark.
const wanted = 30

/// The time the stores are opened at, in Unix milliseconds: far enough ahead
/// that a writer lease copied from a live session has expired.
const far_future = 4_000_000_000_000

/// The most a session's request may wait for the model, in milliseconds.
const answer_timeout_ms = 120_000

/// The ceiling on the model's answer. The design note's cost table guessed
/// 400, which an eight-line answer fits, but a model served with reasoning on
/// spends its output budget thinking even when the request asks for no
/// thinking: GLM 5.3 Flash on Baseten returned an empty answer for 11 of 30
/// sessions at 400 and a whole one for all 30 at 2000.
const answer_tokens = 2000

/// Runs the command named on the command line.
pub fn main() {
  case argv.load().arguments {
    ["select", dir] -> finish(select(dir))
    ["sheet", dir] -> finish(write_sheet(dir))
    ["run", dir, config, role] -> finish(run(dir, config, role))
    ["run-jev", dir] -> finish(run_jev(dir, jevelin.latest))
    ["run-jev", dir, model] -> finish(run_jev(dir, model))
    ["verdict", dir] -> finish(verdict(dir))
    _ -> io.println(usage)
  }
}

/// What a bad command line prints.
const usage =
  "usage: gleam run -m insight_slice0 -- select <dir>
       gleam run -m insight_slice0 -- sheet <dir>
       gleam run -m insight_slice0 -- run <dir> <loom.toml> <role>
       JEV_API_KEY=... gleam run -m insight_slice0 -- run-jev <dir> [model]
       gleam run -m insight_slice0 -- verdict <dir>"

/// Prints a command's report, or its failure and a non-zero exit.
fn finish(outcome: Result(String, String)) -> Nil {
  case outcome {
    Ok(report) -> io.println(report)
    Error(reason) -> {
      io.println_error("error: " <> reason)
      ffi_os.halt(1)
    }
  }
}

// --- select ----------------------------------------------------------------

/// A finished session's lane and when it last moved.
type Opened {
  Opened(
    /// The lane's pieces, oldest first.
    pieces: List(Piece),
    /// When the newest entry was stored, in Unix milliseconds.
    at: Int,
  )
}

/// A finished session and the rows its lane lifts.
type Finished {
  Finished(
    /// The session's identity.
    id: String,
    /// When its newest entry was stored, in Unix milliseconds.
    at: Int,
    /// Every row a request may carry, newest first.
    rows: List(lane.Candidate),
  )
}

/// What the census learned about one store.
type Studied {
  /// The session finished.
  Done(Finished)

  /// The session had an operation in flight, or never ran.
  Unfinished

  /// The store could not be read, and why.
  Unreadable(id: String, reason: String)
}

/// Reads every copied store and writes the most recent qualifying sessions
/// to `selection.json`.
fn select(dir: String) -> Result(String, String) {
  use names <- result.try(session_names(dir <> "/store/catalogue.db"))
  use files <- result.try(
    simplifile.get_files(dir <> "/store/sessions")
    |> result.replace_error("the copied sessions directory cannot be read"),
  )
  let stores =
    list.filter(files, string.ends_with(_, ".db"))
    |> list.sort(string.compare)
  let studied = list.map(stores, study)
  let finished =
    list.filter_map(studied, fn(found) {
      case found {
        Done(session) -> Ok(session)
        Unfinished | Unreadable(..) -> Error(Nil)
      }
    })
  let qualifying =
    list.filter(finished, fn(found) { list.length(found.rows) >= minimum_rows })
    |> list.sort(fn(left, right) { int.compare(right.at, left.at) })
  let picked = list.take(qualifying, wanted)

  use _ <- result.try(
    list.map(picked, sheet_session(_, names))
    |> sheet.selection_json
    |> simplifile.write(dir <> "/selection.json", _)
    |> result.replace_error("selection.json cannot be written"),
  )

  Ok(census(studied, finished, qualifying, picked))
}

/// The count lines `select` prints, and the reason each unreadable store gave.
fn census(
  studied: List(Studied),
  finished: List(Finished),
  qualifying: List(Finished),
  picked: List(Finished),
) -> String {
  let count = fn(items: List(a)) { int.to_string(list.length(items)) }
  let unreadable =
    list.filter_map(studied, fn(found) {
      case found {
        Unreadable(id:, reason:) -> Ok(id <> ": " <> reason)
        Done(..) | Unfinished -> Error(Nil)
      }
    })

  string.join(
    list.append(
      [
        "stores copied: " <> count(studied),
        "finished: " <> count(finished),
        "unreadable: " <> count(unreadable),
      ],
      list.append(unreadable, [
        "qualified, with at least "
          <> int.to_string(minimum_rows)
          <> " insight rows: "
          <> count(qualifying),
        "selected, most recent first: " <> count(picked),
      ]),
    ),
    "\n",
  )
}

/// A session's rows as the sheet shows them: at most one request's worth,
/// newest first.
fn sheet_session(
  found: Finished,
  names: Dict(String, String),
) -> sheet.SheetSession {
  sheet.SheetSession(
    id: found.id,
    name: dict.get(names, found.id) |> result.unwrap(found.id),
    at: found.at,
    rows: list.take(found.rows, request.standard.max_rows)
      |> list.map(fn(candidate) {
        sheet.SheetRow(
          key: candidate.row.key,
          kind: lifted.kind_word(candidate.row),
          head: candidate.row.head,
        )
      }),
  )
}

/// Reads one copied store.
fn study(path: String) -> Studied {
  let id = session_id(path)

  case open_lane(path) {
    Error(reason) -> Unreadable(id, reason)
    Ok(None) -> Unfinished
    Ok(Some(opened)) ->
      Done(Finished(id:, at: opened.at, rows: lane.candidates(opened.pieces)))
  }
}

/// The session a store file holds, from its name.
fn session_id(path: String) -> String {
  string.split(path, "/")
  |> list.last
  |> result.unwrap(path)
  |> string.replace(".db", "")
}

/// The store file of a session under the copied directory.
fn store_path(dir: String, id: String) -> String {
  dir <> "/store/sessions/" <> id <> ".db"
}

/// Opens a copied store, reads the primary strand's branch and closes it. A
/// session whose primary strand has an operation in flight, or no leaf, is
/// `None`.
fn open_lane(path: String) -> Result(Option(Opened), String) {
  use opened <- result.try(
    session.open_sqlite(
      path:,
      owner: "insight-slice0",
      lease_ttl_ms: 600_000,
      clock: clock.fixed(at: far_future),
    )
    |> result.map_error(fn(error) { "open failed: " <> string.inspect(error) }),
  )
  let read = read_lane(opened)
  let _ = session.close(opened)

  read
}

/// The primary strand's lane, when the strand has finished.
fn read_lane(opened: session.Session) -> Result(Option(Opened), String) {
  use state <- result.try(
    session.strand_state(opened, lane.primary) |> failed("strand state"),
  )
  use leaf <- result.try(
    session.strand_leaf(opened, lane.primary) |> failed("strand leaf"),
  )

  case state, leaf {
    Some(session.Cell(
      value: strand.StrandState(current_operation: None, ..),
      ..,
    )),
      Some(session.Cell(value: Some(newest), ..))
    -> {
      use entries <- result.try(
        storage.scan_branch(opened.store, storage.branch_scan(from: newest))
        |> failed("branch scan"),
      )
      use leaves <- result.try(
        storage.list_registers(opened.store, register.StrandLeaf, None)
        |> failed("strand list"),
      )
      let at = case entries {
        [latest, ..] -> latest.ts
        [] -> 0
      }

      Ok(
        Some(Opened(
          pieces: lane.pieces(
            entries,
            strands: list.map(leaves, fn(pair) { pair.0 }),
          ),
          at:,
        )),
      )
    }
    _, _ -> Ok(None)
  }
}

/// Words a store error for the census.
fn failed(read: Result(a, e), what: String) -> Result(a, String) {
  result.map_error(read, fn(error) { what <> ": " <> string.inspect(error) })
}

/// Every session's name, from the copied catalogue: the owner's rename when
/// there is one, and the name the session was created with otherwise.
fn session_names(path: String) -> Result(Dict(String, String), String) {
  use db <- result.try(
    sqlight.open("file:" <> path <> "?mode=ro") |> failed("catalogue"),
  )
  let named =
    sqlight.query(
      "select s.session_id, coalesce(n.name, s.name) from catalogue_sessions s
       left join catalogue_session_names n on n.session_id = s.session_id",
      on: db,
      with: [],
      expecting: {
        use id <- decode.field(0, decode.string)
        use name <- decode.field(1, decode.string)
        decode.success(#(id, name))
      },
    )
  let _ = sqlight.close(db)

  named |> result.map(dict.from_list) |> failed("catalogue names")
}

// --- sheet -----------------------------------------------------------------

/// Writes the sheet the owner marks and its machine-readable twin, unless a
/// sheet is already there.
fn write_sheet(dir: String) -> Result(String, String) {
  use selection <- result.try(read_selection(dir))

  guard.write_sheet(dir, selection)
}

/// The sessions `select` chose.
fn read_selection(dir: String) -> Result(List(sheet.SheetSession), String) {
  use text <- result.try(
    simplifile.read(dir <> "/selection.json")
    |> failed("selection.json (run select first)"),
  )

  sheet.read_selection(text)
}

// --- run -------------------------------------------------------------------

/// Sends each selected session's request to the model the owner's catalogue
/// routes for `role_name`, and records the answers under `runs/`.
fn run(
  dir: String,
  config: String,
  role_name: String,
) -> Result(String, String) {
  use selection <- result.try(read_selection(dir))
  use role <- result.try(role_of(role_name))
  use text <- result.try(simplifile.read(config) |> failed("the config file"))
  use catalogue <- result.try(catalog.parse(text))
  let gateway =
    catalog.gateway(
      catalogue,
      transport: http.httpc_transport(),
      secrets: secret.env(),
      clock: clock.from_function(ffi_os.system_time_ms),
    )
  use routed <- result.try(
    provider_gateway.resolve(gateway, role)
    |> result.replace_error("the catalogue routes no model for " <> role_name),
  )
  let summarizer =
    auxiliary.capped_gateway_summarizer(
      gateway,
      model.ForRole(role:, thinking: Some(model.ThinkingOff)),
      timeout_ms: answer_timeout_ms,
      max_output_tokens: answer_tokens,
    )
  use _ <- result.try(
    simplifile.create_directory_all(dir <> "/runs") |> failed("runs directory"),
  )
  let identity = routed.provider <> " " <> routed.model_id

  list.try_map(selection, run_session(dir, role_name, identity, summarizer, _))
  |> result.map(string.join(_, "\n"))
}

/// The role a command line names.
fn role_of(name: String) -> Result(model.Role, String) {
  case name {
    "main" -> Ok(model.Main)
    "subagent" -> Ok(model.Subagent)
    "plan" -> Ok(model.Plan)
    "summarize" -> Ok(model.Summarize)
    "vision" -> Ok(model.Vision)
    "advisor" -> Ok(catalog.advisor_role)
    "router" -> Ok(catalog.router_role)
    other -> Error(other <> " is not a role the catalogue can route")
  }
}

/// One session's request, replayed from its record when the record holds the
/// same prompt, role and model, and sent to the model otherwise.
fn run_session(
  dir: String,
  role_name: String,
  identity: String,
  summarizer: auxiliary.Summarizer,
  chosen: sheet.SheetSession,
) -> Result(String, String) {
  use #(found, candidates) <- result.try(sheet_lane(dir, chosen))
  let built = request.build(found.pieces, candidates, request.standard)
  let asked = list.length(built.rows)
  let path = dir <> "/runs/" <> chosen.id <> ".json"

  case held_record(path, built.prompt, role_name, identity) {
    Some(held) ->
      case answer.parse(held.answer, asked) {
        Ok(labels) ->
          Ok(
            chosen.id
            <> ": replayed, no spend, "
            <> int.to_string(list.length(labels))
            <> " of "
            <> int.to_string(asked)
            <> " labelled",
          )
        Error(refusal) ->
          Ok(
            chosen.id
            <> ": replayed, no spend, REFUSED: "
            <> answer.describe(refusal)
            <> ". Delete the record to retry.",
          )
      }
    None ->
      summarizer.ask(built.prompt)
      |> result.map_error(fn(failure) { chosen.id <> ": " <> failure.reason })
      |> result.try(fn(reply) {
        record.Record(
          session: chosen.id,
          role: role_name,
          model: identity,
          prompt: built.prompt,
          answer: reply.text,
          rows: list.map(built.rows, fn(candidate) { candidate.row.key }),
        )
        |> record.encode
        |> simplifile.write(path, _)
        |> failed(path)
        |> result.replace(
          chosen.id <> ": answered, " <> readable(reply.text, asked),
        )
      })
  }
}

/// A selected session's lane and the rows it lifts, after checking that the
/// store still lifts the rows the sheet was marked against.
fn sheet_lane(
  dir: String,
  chosen: sheet.SheetSession,
) -> Result(#(Opened, List(lane.Candidate)), String) {
  use opened <- result.try(open_lane(store_path(dir, chosen.id)))
  use found <- result.try(option.to_result(
    opened,
    chosen.id <> " no longer reads as finished",
  ))
  let candidates = lane.candidates(found.pieces)
  let shown = list.take(candidates, request.standard.max_rows)

  // The sheet was marked against these rows, so a store that now lifts others
  // would score the owner's marks against the wrong rows.
  use _ <- result.try(
    case
      list.map(shown, fn(candidate) { candidate.row.key })
      == list.map(chosen.rows, fn(row) { row.key })
    {
      True -> Ok(Nil)
      False -> Error(chosen.id <> " lifts different rows than the sheet shows")
    },
  )

  Ok(#(found, candidates))
}

/// Whether an answer was usable, in words that show no weight, so the owner's
/// marks stay blind to what the model said.
fn readable(text: String, asked: Int) -> String {
  case answer.parse(text, asked) {
    Ok(labels) ->
      int.to_string(list.length(labels))
      <> " of "
      <> int.to_string(asked)
      <> " labelled"
    Error(refusal) -> "REFUSED: " <> answer.describe(refusal)
  }
}

/// The record on disk when it was made for exactly this prompt, role and
/// model. Any other record is stale and is asked for again.
fn held_record(
  path: String,
  prompt: String,
  role_name: String,
  identity: String,
) -> Option(record.Record) {
  case simplifile.read(path) {
    Error(_) -> None
    Ok(text) ->
      case record.decode(text) {
        Ok(held)
          if held.prompt == prompt
          && held.role == role_name
          && held.model == identity
        -> Some(held)
        Ok(_) | Error(_) -> None
      }
  }
}

// --- run-jev ---------------------------------------------------------------

/// The environment variable the Jev key is read from, the daemon's default.
const jev_key_env = "JEV_API_KEY"

/// The most one Jev request may take, in milliseconds. Jev answers in a
/// fraction of a second, so this only bounds a service that has stopped.
const jev_timeout_ms = 30_000

/// Sends each selected session's Jev request and records the answers under
/// `jev/`, the second candidate of the comparison.
///
/// With no key in the environment nothing is sent, a session whose record
/// already holds the same request is still replayed, and `verdict` reports
/// Jev unavailable for the sessions with no record.
fn run_jev(dir: String, model: String) -> Result(String, String) {
  use selection <- result.try(read_selection(dir))
  use _ <- result.try(case jev.valid_model(model) {
    True -> Ok(Nil)
    False -> Error(model <> " is not a Jev model name")
  })
  use _ <- result.try(
    simplifile.create_directory_all(dir <> "/jev") |> failed("jev directory"),
  )

  // The key stays inside the client, which sends it as a header and shows it
  // nowhere. Only whether there is one is kept here.
  let key = jev_key()
  let from = transport.client(key, jev_timeout_ms)
  let lines =
    list.try_map(selection, jev_session(dir, from, model, _))
    |> result.map(string.join(_, "\n"))

  case key {
    Some(_) -> lines
    None ->
      result.map(lines, fn(held) {
        jev_key_env <> " is not set, so nothing was sent.\n" <> held
      })
  }
}

/// The key named by `jev_key_env`, or none when it is unset or blank.
fn jev_key() -> Option(String) {
  case secret.lookup(secret.env(), jev_key_env) {
    Ok(value) ->
      case string.trim(value) {
        "" -> None
        key -> Some(key)
      }
    Error(Nil) -> None
  }
}

/// One session's Jev request, replayed from its record when the record holds
/// the same request, and sent otherwise. A request that gets no answer is
/// reported and leaves no record, so the next run asks again.
fn jev_session(
  dir: String,
  from: transport.Client,
  model: String,
  chosen: sheet.SheetSession,
) -> Result(String, String) {
  use #(found, candidates) <- result.try(sheet_lane(dir, chosen))
  let path = dir <> "/jev/" <> chosen.id <> ".json"

  case jev_request.build(found.pieces, candidates, request.standard, model) {
    Error(jev_request.Refused(_)) ->
      Error(chosen.id <> ": jevelin refused to build the request")
    Error(jev_request.TooLarge(tokens:)) ->
      Ok(
        chosen.id
        <> ": request too large, about "
        <> int.to_string(tokens)
        <> " tokens, not sent",
      )
    Ok(built) -> {
      let body = jevelin.http_request(built.request).body

      case held_jev(path, body) {
        Some(_) -> Ok(chosen.id <> ": replayed, no spend")
        None ->
          case
            jev_ask.ask(from, chosen.id, built, bootstrap.monotonic_time_ms)
          {
            Error(reason) -> Ok(chosen.id <> ": unavailable, " <> reason)
            Ok(held) ->
              jev_record.encode(held)
              |> simplifile.write(path, _)
              |> failed(path)
              |> result.replace(
                chosen.id
                <> ": answered in "
                <> int.to_string(held.latency_ms)
                <> " ms",
              )
          }
      }
    }
  }
}

/// The Jev record on disk when it was made for exactly this request body.
fn held_jev(path: String, body: String) -> Option(jev_record.Record) {
  case simplifile.read(path) {
    Error(_) -> None
    Ok(text) ->
      case jev_record.decode(text) {
        Ok(held) if held.body == body -> Some(held)
        Ok(_) | Error(_) -> None
      }
  }
}

// --- verdict ---------------------------------------------------------------

/// Scores the recorded answers against the owner's marks.
fn verdict(dir: String) -> Result(String, String) {
  use selection <- result.try(read_selection(dir))
  use numbers_text <- result.try(
    simplifile.read(dir <> "/rows.json") |> failed("rows.json"),
  )
  use numbers <- result.try(sheet.row_numbers(numbers_text))
  use marked <- result.try(
    simplifile.read(dir <> "/label-sheet.md") |> failed("label-sheet.md"),
  )
  let marks = sheet.marks(marked)
  use judged <- result.try(
    list.try_map(selection, judge(dir, numbers, marks, _)),
  )
  let refused = list.count(judged, fn(each) { each.1 == Refused })
  let models =
    list.map(judged, fn(each) { each.2 })
    |> list.unique
    |> list.sort(string.compare)

  Ok(
    score.render(score.compare(list.map(judged, fn(each) { each.0 })), [
      "Models: " <> string.join(models, ", "),
      "Answers refused whole (scored as all normal): " <> int.to_string(refused),
    ]),
  )
}

/// Whether a session's answer was usable.
type Reading {
  Read
  Refused
}

/// One session's rows, marked and weighed, after the selection, `rows.json`,
/// the record and the sheet are shown to agree on which rows these are.
fn judge(
  dir: String,
  numbers: Dict(String, Dict(String, Int)),
  marks: Dict(String, List(#(Int, sheet.Mark))),
  chosen: sheet.SheetSession,
) -> Result(#(score.Compared, Reading, String), String) {
  use held_numbers <- result.try(
    dict.get(numbers, chosen.id)
    |> result.replace_error(chosen.id <> ": rows.json does not list it"),
  )
  use marked <- result.try(
    dict.get(marks, chosen.id)
    |> result.replace_error(chosen.id <> ": the sheet has no marks for it"),
  )
  use text <- result.try(
    simplifile.read(dir <> "/runs/" <> chosen.id <> ".json")
    |> failed(chosen.id <> " has no record, so run it first"),
  )
  use held <- result.try(record.decode(text))
  use _ <- result.try(guard.session(chosen, held.rows, held_numbers, marked))
  let asked = list.length(held.rows)
  let opened =
    list.filter_map(marked, fn(mark) {
      case mark.1 {
        sheet.Open -> Ok(mark.0)
        sheet.Skip -> Error(Nil)
      }
    })
  let #(labels, reading) = case answer.parse(held.answer, asked) {
    Ok(parsed) -> #(parsed, Read)
    Error(_) -> #([], Refused)
  }

  Ok(#(
    score.Compared(
      judged: score.Judged(
        session: chosen.id,
        rows: score.rank(asked, labels, opened),
      ),
      jev: read_jev(dir, chosen),
    ),
    reading,
    held.model,
  ))
}

/// Jev's run of one session from its record, or in words why there is none.
/// A missing record is how a session Jev was never asked about, or could not
/// answer, reads. A record made for other rows than the sheet's first ones is
/// refused as a stale one, since scoring it would credit Jev for another
/// session's order.
fn read_jev(
  dir: String,
  chosen: sheet.SheetSession,
) -> Result(score.JevRun, String) {
  use text <- result.try(
    simplifile.read(dir <> "/jev/" <> chosen.id <> ".json")
    |> result.replace_error("no Jev record, so run-jev has not answered it"),
  )
  use held <- result.try(jev_record.decode(text))
  let keys = list.map(chosen.rows, fn(row) { row.key })

  // Jev may ask about fewer rows than the sheet shows when its limits cap the
  // request, and always about the newest ones, so its rows are a prefix.
  case held.rows != [] && held.rows == list.take(keys, list.length(held.rows)) {
    True -> Ok(jev_record.run(held))
    False -> Error("the Jev record was made for other rows than the sheet's")
  }
}
