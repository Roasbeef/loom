//// The programs a project's router runs for itself (protocol-change/173).
////
//// A router reads what strangers write, so nothing it writes may run beside what it
//// holds: its own tools, the daemon's keys, the files of other projects. Its
//// programs therefore never run in its own session. Each goes to a session apart
//// from it, the way a code routine's does, and only the text it ends with comes
//// back.
////
//// This module has the one place such programs run in. There is one session for
//// each project, because its directory is what a program leaves for the next, so two
//// programs never run at once. The project's actor holds a `Desk`, and every move
//// here is a value, so the order of a late end, a stop and the next request can be
//// tested without a session.
////
//// ## Flow
////
//// `asked` seats a program, or keeps it until the session of the one before has
//// closed. `opened` and `ended` follow its run. `rested` says when to stop the
//// session, and `closed` frees the desk or gives back the program that waited. `due`
//// names what is late.

import client/project_routines.{type Program, Program}
import codemode/search
import codemode/vet/policy as vet_policy
import codemode/workspace
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import tools/codemode
import tools/project.{type ProgramEnd, type ProgramWanted, type Refusal} as tools

/// The id that the session of these programs has where a routine's has its own. No
/// routine is called this, because theirs are `c-` and a number.
pub const id = "program"

/// How long a program may take when its router does not say, in milliseconds.
pub const default_within_ms = 120_000

/// The longest a program may take, in milliseconds. With `opening_ms` it stays under
/// the fifteen minutes of a router's turn.
pub const max_within_ms = 300_000

/// What opening the session and sending the project's commits may take on top, in
/// milliseconds.
pub const opening_ms = 330_000

/// How long a session may take to end its turn after its program is done, in
/// milliseconds. After that it is stopped in the middle of it.
pub const closing_ms = 30_000

/// A router's request and who waits for its answer.
pub type Asked {
  Asked(
    /// What it wants run.
    wanted: ProgramWanted,
    /// The tool call that waits.
    reply: Subject(Result(ProgramEnd, Refusal)),
  )
}

/// Where the one session is.
pub type Stage {
  /// The session is being opened. It can't be stopped yet, so neither is the run
  /// given up because its caller went away.
  Opening(
    /// The number of this run.
    run: Int,
    /// Who waits for it.
    asked: Asked,
    /// When it began.
    since_ms: Int,
  )

  /// The session is open and its program runs.
  Running(
    /// The number of this run. An end that names another is late and counts for
    /// nothing.
    run: Int,
    /// Who waits for it.
    asked: Asked,
    /// When it began.
    since_ms: Int,
  )

  /// Its program is done and the session has not closed yet. One opened now would
  /// be the one that is about to be stopped.
  Closing(
    /// When the program was done.
    since_ms: Int,
  )
}

/// What the project's actor knows of these programs. It is memory only: a restart
/// ends the tool call that waited as well.
pub type Desk {
  /// Nothing runs and no session is open.
  Free

  /// A session is open.
  Busy(
    /// What it is doing.
    stage: Stage,
    /// A program that starts once it has closed.
    next: Option(Asked),
  )
}

/// What to do with a request.
pub type Seating {
  /// Start it now.
  Start

  /// It is kept and starts later.
  Kept(desk: Desk)

  /// Another is in its way.
  Refused(reason: String)
}

/// Where a request goes.
///
/// ## Examples
///
/// ```gleam
/// // project_program.asked(project_program.Free, request) == project_program.Start
/// ```
pub fn asked(desk: Desk, request: Asked) -> Seating {
  // A router's tool calls come one at a time, so one that runs already belongs to a
  // call that was cut short.
  case desk {
    Free -> Start
    Busy(stage: Closing(..) as stage, next: None) ->
      Kept(Busy(stage:, next: Some(request)))
    Busy(stage: Opening(..), ..)
    | Busy(stage: Running(..), ..)
    | Busy(next: Some(_), ..) ->
      Refused(
        "a program you started before is still running; try again shortly",
      )
  }
}

/// The desk once a run's session is open. An answer about another run changes
/// nothing.
///
/// ## Examples
///
/// ```gleam
/// assert project_program.opened(project_program.Free, 7) == project_program.Free
/// ```
pub fn opened(desk: Desk, run: Int) -> Desk {
  case desk {
    Busy(stage: Opening(run: current, asked:, since_ms:), next:)
      if current == run
    -> Busy(stage: Running(run:, asked:, since_ms:), next:)
    Busy(..) | Free -> desk
  }
}

/// The desk once a run has its answer, with whom to tell, or `Error` for an end that
/// nobody waits for.
///
/// ## Examples
///
/// ```gleam
/// // project_program.ended(project_program.Free, 7, 100) == Error(Nil)
/// ```
pub fn ended(desk: Desk, run: Int, now_ms: Int) -> Result(#(Desk, Asked), Nil) {
  // A short program can end before the word that its session is open arrives.
  case desk {
    Busy(stage: Opening(run: current, asked:, ..), next:) if current == run ->
      Ok(#(Busy(stage: Closing(since_ms: now_ms), next:), asked))
    Busy(stage: Running(run: current, asked:, ..), next:) if current == run ->
      Ok(#(Busy(stage: Closing(since_ms: now_ms), next:), asked))
    Busy(..) | Free -> Error(Nil)
  }
}

/// The desk once the session's turn is over, which is when it is stopped. `Error`
/// says to leave it open: a program runs, and the turn was an older one's.
///
/// A session that nobody waits for any more is stopped too, and the desk waits for
/// that, or the stop could end the session of the next program.
///
/// ## Examples
///
/// ```gleam
/// assert project_program.rested(project_program.Free, 5)
///   == Ok(project_program.Busy(project_program.Closing(5), option.None))
/// ```
pub fn rested(desk: Desk, now_ms: Int) -> Result(Desk, Nil) {
  case desk {
    Free -> Ok(Busy(stage: Closing(since_ms: now_ms), next: None))
    Busy(stage: Closing(..), ..) -> Ok(desk)
    Busy(stage: Opening(..), ..) | Busy(stage: Running(..), ..) -> Error(Nil)
  }
}

/// The desk after its session was stopped, with the program that waited for that.
///
/// ## Examples
///
/// ```gleam
/// assert project_program.closed(project_program.Free)
///   == #(project_program.Free, None)
/// ```
pub fn closed(desk: Desk) -> #(Desk, Option(Asked)) {
  // A stop that comes back while a program runs was for another session's life.
  case desk {
    Free -> #(Free, None)
    Busy(stage: Opening(..), ..) | Busy(stage: Running(..), ..) -> #(desk, None)
    Busy(stage: Closing(..), next:) -> #(Free, next)
  }
}

/// What the desk needs because of the time.
pub type Due {
  /// Nothing.
  NotYet

  /// The run has to be given up: it is too late, or its caller is gone.
  GiveUp(run: Int)

  /// The session did not close by itself.
  StopSession
}

/// What the time asks for. `waits` says whether the caller of a tool call is still
/// there, which an interrupted turn's is not.
///
/// ## Examples
///
/// ```gleam
/// assert project_program.due(project_program.Free, 100, fn(_) { True })
///   == project_program.NotYet
/// ```
pub fn due(desk: Desk, now_ms: Int, waits: fn(Asked) -> Bool) -> Due {
  case desk {
    Free -> NotYet
    Busy(stage: Opening(run:, asked:, since_ms:), ..) ->
      case is_late(asked, since_ms, now_ms) {
        True -> GiveUp(run:)
        False -> NotYet
      }
    Busy(stage: Running(run:, asked:, since_ms:), ..) ->
      case is_late(asked, since_ms, now_ms) || !waits(asked) {
        True -> GiveUp(run:)
        False -> NotYet
      }
    Busy(stage: Closing(since_ms:), ..) ->
      case now_ms - since_ms > closing_ms {
        True -> StopSession
        False -> NotYet
      }
  }
}

fn is_late(asked: Asked, since_ms: Int, now_ms: Int) -> Bool {
  now_ms - since_ms > asked.wanted.within_ms + opening_ms
}

/// The program as its session runs it: no hosts, so no network, and no agents. No
/// owner has read it, so it gets what needs nobody's leave.
///
/// ## Examples
///
/// ```gleam
/// // project_program.program(tools.ProgramWanted("...", 60_000)).hosts == []
/// ```
pub fn program(wanted: ProgramWanted) -> Program {
  Program(
    name: "Programs of the router",
    source: wanted.source,
    every_ms: 0,
    within_ms: wanted.within_ms,
    hosts: [],
    agents: project_routines.StartsNone,
  )
}

/// What the router is told a program may use: the files, the commands, search, and
/// what a program reports with. The session refuses the rest as it does to a
/// routine, so a module that would only answer with a refusal is not offered.
///
/// ## Examples
///
/// ```gleam
/// // project_program.seams().default.seam == codemode.WorkspaceSeam
/// ```
pub fn seams() -> codemode.Seams {
  let modules = [
    "cap/fs",
    "cap/git",
    "cap/proc",
    "cap/report",
    "cap/search",
    "cap/task",
  ]

  codemode.one_seam(
    codemode.SeamOffer(
      seam: codemode.WorkspaceSeam,
      allowed_imports: list.append(modules, vet_policy.default_stdlib_modules()),
      serviced_caps: list.flatten([
        ["proc.run"],
        workspace.serviced_caps,
        search.serviced_caps,
      ]),
      extra_surfaces: [],
    ),
  )
}

/// The bounds the tool holds a call to.
///
/// ## Examples
///
/// ```gleam
/// assert project_program.bounds().max_within_ms == 300_000
/// ```
pub fn bounds() -> tools.ProgramBounds {
  tools.ProgramBounds(
    default_within_ms:,
    max_within_ms:,
    max_source_bytes: project_routines.max_source_bytes,
  )
}
