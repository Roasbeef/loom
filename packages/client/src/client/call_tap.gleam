//// Where a session's tool calls are written down (protocol-change/161).
////
//// Everything an agent does to the world is a tool call, and there are two places a
//// call is made: the strand driver runs the calls of the model through
//// `effects.ToolSurface`, and a program that `code_mode` runs asks its host for
//// capabilities. This module stands in both and changes neither: the same call runs
//// with the same arguments and gives the same answer.
////
//// ## Written first, then run
////
//// The record that a call begins is on disk before the call runs. If it can't be
//// written, the call is refused, and the model reads why. So there is no action
//// without a record, whatever fails: the disk, the journal's process or this daemon a
//// moment later. A beginning without an end means that nobody knows how the call
//// ended.
////
//// The end is written before the answer goes back. If that fails the answer still goes
//// back, because the call has run and refusing to say so would undo nothing. It is
//// logged.
////
//// ## Outermost
////
//// The session puts `surface` around its tools after every hook that can change or
//// refuse a call. So a refusal by a hook is recorded, and the arguments in a record
//// are those the tool was given.
////
//// ## Not seen
////
//// - A program that runs on another machine asks that machine for its capabilities.
////   Its source and its result are recorded here, as the arguments and result of the
////   `code_mode` call. The calls it makes there are not.
//// - A capability that no router serves, or one past its ceiling, is refused in the
////   program's host before there is anything to run, and isn't recorded.
////
//// ## Flow
////
//// `surface` → `cleared` → `ran` → `recovered`, and `watch` → `admitted` → `settled`
////
//// 1. `cleared` records a call that was refused before it ran.
//// 2. `ran` records a call, runs it, and records its end.
//// 3. `recovered` records what became of a call that a crash cut off.
//// 4. `admitted` and `settled` do the first two for a call a program makes.

import broker/framing
import client/call_record.{type Call, type Event}
import client/codemode
import codemode/satellite
import core/clock.{type Clock}
import gleam/option.{type Option, None, Some}
import gleam/result
import harness/tool_table
import runtime/effects
import telemetry/field
import telemetry/log.{type Logger}
import tools/codemode as codemode_tool
import tools/tool

/// What a session needs to write its calls down.
pub type Tap {
  Tap(
    /// The session the calls belong to.
    session: String,
    /// The values of the secrets this session's configuration names, read afresh
    /// for each record and kept nowhere.
    secrets: fn() -> List(String),
    /// Puts one record on disk, or says why it is not there.
    note: fn(String) -> Result(Nil, String),
    /// Hears of an ending that could not be written.
    logger: Logger,
  )
}

/// The daemon's part of a tap, which every session it runs is given.
pub type Source {
  Source(
    /// Puts one record on disk, or says why it is not there.
    note: fn(String) -> Result(Nil, String),
    /// The names of the secrets to look for: the ones the session's configuration
    /// uses and the daemon's own. An evaluation copy of a session keeps the
    /// original's, since it runs with the same credentials.
    secret_names: List(String),
  )
}

// --- the model's calls --------------------------------------------------------

/// The tools with every call written down.
///
/// ## Examples
///
/// ```gleam
/// // effects.Effects(..built, tools: call_tap.surface(built.tools, tap, clock))
/// ```
pub fn surface(
  tools: effects.ToolSurface,
  tap: Tap,
  clock: Clock,
) -> effects.ToolSurface {
  let effects.ToolSurface(clear:, run:, recover:, ..) = tools

  effects.ToolSurface(
    ..tools,
    clear: fn(query) { cleared(tap, query, clear(query)) },
    run: fn(wanted) { ran(tap, clock, wanted, run) },
    recover: option.map(recover, fn(ask) {
      fn(wanted) { recovered(tap, wanted, ask(wanted)) }
    }),
  )
}

/// Records a refusal. Nothing ran, so a refusal that can't be written down stays a
/// refusal.
fn cleared(
  tap: Tap,
  query: effects.ClearanceQuery,
  verdict: effects.Clearance,
) -> effects.Clearance {
  // A call that is let through is recorded when it runs.
  case verdict {
    effects.Cleared(..) -> verdict
    effects.ClearanceRefused(reason:) -> {
      let masking = call_record.masking(tap.secrets())
      let call =
        call_record.Call(
          session: tap.session,
          strand: None,
          operation: query.operation,
          step: query.step_id,
          source_index: query.source_index,
          name: query.call.name,
          maker: call_record.Model,
        )

      note_or_log(
        tap,
        call,
        call_record.Refused(
          arguments: call_record.arguments(masking, query.call.arguments),
          reason: call_record.sentence(masking, reason),
        ),
      )
      verdict
    }
  }
}

/// Records a call, runs it and records its end. The first record is the condition
/// for the second step.
fn ran(
  tap: Tap,
  clock: Clock,
  wanted: effects.ToolRun,
  run: fn(effects.ToolRun) -> effects.ToolOutcome,
) -> effects.ToolOutcome {
  let call = call_of(tap, wanted)

  // Arguments are masked in a function of their own, so the mask is not held while
  // the tool runs, which can be an hour.
  case started(tap, call, wanted) {
    Error(reason) ->
      tool_table.finished(tool.failure(unrecorded(reason)), wanted, clock)
    Ok(Nil) -> {
      let outcome = run(wanted)

      note_or_log(tap, call, ended(tap, outcome))
      outcome
    }
  }
}

/// Puts on disk that a call begins.
fn started(
  tap: Tap,
  call: Call,
  wanted: effects.ToolRun,
) -> Result(Nil, String) {
  let masking = call_record.masking(tap.secrets())

  call_record.Started(call_record.arguments(masking, wanted.arguments))
  |> call_record.encode(call, _)
  |> tap.note
}

/// What a tool's outcome is in a record.
fn ended(tap: Tap, outcome: effects.ToolOutcome) -> Event {
  let masking = call_record.masking(tap.secrets())

  // A tool that gave an answer is recorded with it, and one that broke with why.
  case outcome {
    effects.ToolCompleted(result:, ..) -> call_record.outcome(masking, result)
    effects.ToolFailed(reason:) ->
      call_record.Finished(
        ending: call_record.Broke,
        result: call_record.sentence(masking, reason),
        images: 0,
      )
  }
}

/// Records what became of a call whose end this daemon did not see.
fn recovered(
  tap: Tap,
  wanted: effects.ToolRun,
  found: effects.Recovery,
) -> effects.Recovery {
  let nothing = fn(ending) {
    call_record.Finished(
      ending:,
      result: call_record.sentence(call_record.masking([]), ""),
      images: 0,
    )
  }

  // Only a recovered call has an answer. The others have a word for what is known.
  let event = case found {
    effects.Recovered(outcome:) -> ended(tap, outcome)
    effects.OutcomeUnknown -> nothing(call_record.Lost)
    effects.NotStarted -> nothing(call_record.NeverRan)
  }

  note_or_log(tap, call_of(tap, wanted), event)
  found
}

/// The call a run is.
fn call_of(tap: Tap, wanted: effects.ToolRun) -> Call {
  call_record.Call(
    session: tap.session,
    strand: Some(wanted.strand),
    operation: wanted.operation,
    step: wanted.step_id,
    source_index: wanted.source_index,
    name: wanted.call.name,
    maker: call_record.Model,
  )
}

// --- a program's calls --------------------------------------------------------

/// The watcher of the calls that the programs of a session make.
///
/// ## Examples
///
/// ```gleam
/// // codemode.Config(..config, watch: Some(call_tap.watch(tap)))
/// ```
pub fn watch(tap: Tap) -> codemode.Watch {
  codemode.Watch(
    admit: fn(program, check) { admitted(tap, program, check, _) },
    settled: fn(program) {
      fn(request, outcome) { settled(tap, program, request, outcome) }
    },
  )
}

/// Records a program's call once the strand's own check let it through, and refuses
/// it if it can't be recorded. A call the check refused is recorded as refused.
fn admitted(
  tap: Tap,
  program: codemode_tool.Request,
  check: satellite.Precheck,
  request: satellite.CapRequest,
) -> Result(Nil, satellite.CapDenial) {
  let call = capability(tap, program, request)
  let masking = call_record.masking(tap.secrets())
  let arguments =
    call_record.arguments(masking, call_record.shown(request.args))

  // The strand's own answer comes first, so a refused call never reads as begun.
  case check(request) {
    Ok(Nil) ->
      tap.note(call_record.encode(call, call_record.Started(arguments)))
      |> result.map_error(fn(reason) {
        satellite.CapDenial(code: "unrecorded", message: unrecorded(reason))
      })
    Error(denial) -> {
      let reason = call_record.sentence(masking, denial.message)
      note_or_log(tap, call, call_record.Refused(arguments:, reason:))
      Error(denial)
    }
  }
}

/// Records how a program's call ended.
fn settled(
  tap: Tap,
  program: codemode_tool.Request,
  request: satellite.CapRequest,
  outcome: framing.CapOutcome,
) -> Nil {
  let masking = call_record.masking(tap.secrets())

  // The program reads the code and the words of a refusal, and so does the reader.
  let #(ending, result) = case outcome {
    framing.CapOk(value:) -> #(
      call_record.Succeeded,
      call_record.answer(masking, call_record.shown(value)),
    )
    framing.CapErr(code:, message:) -> #(
      call_record.Errored,
      call_record.sentence(masking, code <> ": " <> message),
    )
  }

  note_or_log(
    tap,
    capability(tap, program, request),
    call_record.Finished(ending:, result:, images: 0),
  )
}

/// The call a program's request is: at the place of the `code_mode` call that runs
/// the program, and one of several there.
fn capability(
  tap: Tap,
  program: codemode_tool.Request,
  request: satellite.CapRequest,
) -> Call {
  call_record.Call(
    session: tap.session,
    strand: Some(program.strand),
    operation: program.op_id,
    step: program.step_id,
    source_index: program.source_index,
    name: request.cap,
    maker: call_record.Program(ordinal: request.ordinal),
  )
}

// --- both ---------------------------------------------------------------------

/// What the model reads when a call was not run because it could not be recorded.
fn unrecorded(reason: String) -> String {
  "This call was not run. This daemon records every tool call before it runs, and "
  <> "the record could not be written: "
  <> reason
}

/// Writes a record that nothing waits for, and logs it if that fails. The log gets
/// the names that find the call and none of its text.
fn note_or_log(tap: Tap, call: Call, event: Event) -> Nil {
  case tap.note(call_record.encode(call, event)) {
    Ok(Nil) -> Nil
    Error(reason) ->
      log.error(tap.logger, "tool_feed.unrecorded", [
        field.ident(key: "session", value: call.session),
        field.ident(key: "step", value: call.step),
        field.count(key: "index", value: call.source_index),
        field.text(key: "reason", value: reason),
      ])
  }
}

/// The tap of a session of this daemon, or nothing on a daemon that records no
/// calls.
///
/// ## Examples
///
/// ```gleam
/// assert call_tap.watching(config, None) == config
/// ```
pub fn watching(config: codemode.Config, tap: Option(Tap)) -> codemode.Config {
  codemode.Config(..config, watch: option.map(tap, watch))
}
