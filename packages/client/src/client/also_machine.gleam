//// A second machine a session works on beside its own (protocol-change/150).
////
//// A session has one workspace, chosen when it starts. Its owner may attach
//// one more, on a configured executor: the daemon in the cloud keeps the
//// conversation and its own checkout, and the file and command tools gain an
//// `on` argument that sends one call to the owner's laptop instead.
////
//// ## Flow
////
//// The attachment is one reserved cell in the session's store, written by the
//// session's owner (`write`, `clear`, or a yes to a machine request, which
//// `client/attention` commits) and read on every routed call (`read`),
//// so attaching and detaching take effect on the next call with no restart.
////
//// The tools themselves are fixed when the session is assembled. `offer` adds
//// the machine argument to the schemas of the tools that can travel, and `route` wraps the
//// session's own run: a call with no the machine argument is untouched, and a call with one is
//// sent to the named machine or refused with a reason the model can read.
////
//// The connection is made on the first call and not when the session opens, so
//// a laptop that is asleep never keeps a session from starting. `start` holds
//// the attached workspace in one process for the session, and `close` closes
//// the scope it opened.
////
//// ## What the second machine is not given
////
//// Nothing approved on the session's own machine carries over: the calls run
//// under the executor's own policy, narrowed by the session's confinement
//// (protocol-change/148 and 155), and a refusal that would raise an approval
//// is settled as refused (`client/remote/workspace`, `Alongside`). Only the
//// tools that start and finish inside one call travel. A background job, the
//// job tools, `code_mode` and `working_directory` stay with the session's own
//// workspace.

import broker/internal/call
import client/also_cell
import client/remote/workspace as remote_workspace
import client/wiring
import core/json.{type JsonValue}
import core/register
import core/tx
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import runtime/effects.{type ToolOutcome, type ToolRun}
import session/session.{type Session}
import storage/storage

import tools/tool
import weft/actor

/// The reserved key of the attachment cell (`client/also_cell`).
pub const key = also_cell.key

/// The tools that may run on a second machine: each starts and finishes inside
/// one call, so nothing it leaves behind needs a tool that stayed home.
pub const travelling = ["bash", "grep", "fs_read", "fs_write", "fs_edit"]

// The argument that names the machine.
const argument = "on"

// How long one attach may take beyond the executor's own patience, which
// covers the plane build and the messages either side of it.
const attach_margin_ms = 30_000

// How long a close of the second machine's scope is waited for.
const close_within_ms = 90_000

// The attached machine gets a second to answer a detach; the daemon is
// stopping and its whole drain is a few seconds.
const leave_within_ms = 1500

/// Where the session's owner attached it: an `[executors.<name>]` of this
/// daemon and a workspace that executor serves.
pub type Attachment {
  Attachment(
    /// The `[executors.<name>]` row, which is also what `on` names.
    executor: String,
    /// The `[workspaces.<name>]` on that machine.
    workspace: String,
  )
}

/// The daemon's part: how to reach a configured executor, and how to build the
/// registration of a workspace on it for this session.
pub type Machines {
  Machines(
    /// The names of the configured executors, for the tool schema.
    names: List(String),
    /// The candidate for a configured executor by name.
    named: fn(String) -> Result(remote_workspace.Candidate, String),
  )
}

/// How long one attach to a second machine may take, past which a call is
/// answered without it.
pub const attach_within_ms = 120_000

type Message {
  Reach(Attachment, Subject(Result(remote_workspace.Hands, String)))
  Leave(Subject(Nil))
  Close(Subject(Nil))
}

// The open workspace and the attachment it was opened for, if any.
type Book {
  Book(held: Option(#(Attachment, remote_workspace.Hands)))
}

/// The one-executor placement of an attachment: its named machine and no other.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.placement(machines, attachment).first()
/// ```
pub fn placement(
  machines: Machines,
  attachment: Attachment,
) -> remote_workspace.Placement {
  let named = machines.named

  remote_workspace.Placement(
    first: fn() {
      named(attachment.executor) |> result.map(fn(found) { [found] })
    },
    named:,
    chosen: fn(_executor) { Nil },
  )
}

/// The session's door for attaching and detaching, which the hub holds for
/// the owner's `set_config`.
pub type Admin {
  Admin(
    /// Attaches (`{"executor", "workspace"}`) or detaches (`null`) and answers
    /// what `read` would now.
    set: fn(JsonValue) -> Result(JsonValue, String),
    /// The attachment as it stands, `null` for none.
    read: fn() -> Result(JsonValue, String),
  )
}

/// The door over a session's store, refusing an executor this daemon does not
/// have.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.admin(opened, ["mac"]).set(json.Null)
/// ```
pub fn admin(opened: Session, names: List(String)) -> Admin {
  let shown = fn() {
    read(opened)
    |> result.map(fn(found) {
      // No cell reads as `null`, which is also what detaching takes.
      case found {
        Some(attachment) -> encode(attachment)
        None -> json.Null
      }
    })
  }

  Admin(read: shown, set: fn(value) {
    // Null detaches, and anything else has to be a whole attachment.
    use Nil <- result.try(case value {
      json.Null -> clear(opened)
      json.Object(_)
      | json.Bool(_)
      | json.Int(_)
      | json.Float(_)
      | json.String(_)
      | json.Array(_) -> {
        use attachment <- result.try(
          decode(value)
          |> result.replace_error(
            "machine takes {\"executor\", \"workspace\"} or null",
          ),
        )

        // Only a configured executor can be named, so a typo fails here and not
        // on the first call.

        // Null detaches, and anything else has to be a whole attachment.
        use Nil <- result.try(case list.contains(names, attachment.executor) {
          True -> Ok(Nil)
          False ->
            Error(
              "no executor named "
              <> attachment.executor
              <> " is configured here (configured: "
              <> string.join(names, ", ")
              <> ")",
            )
        })

        write(opened, attachment)
      }
    })

    shown()
  })
}

/// The process that holds the second machine's attached workspace.
pub opaque type Holder {
  Holder(pid: Pid, requests: Subject(Message))
}

/// Reads the attachment. A cell that is present and malformed is an error and
/// not absence, so a call never silently runs somewhere its owner did not ask.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.read(opened) == Ok(None) for a session with one machine
/// ```
pub fn read(opened: Session) -> Result(Option(Attachment), String) {
  case storage.get_register(opened.store, register.FactCustom, key) {
    Error(error) ->
      Error("the attached machine is unreadable: " <> string.inspect(error))
    Ok(None) -> Ok(None)
    Ok(Some(cell)) -> decode(cell.value.payload) |> result.map(Some)
  }
}

/// Attaches the session to a machine, replacing any earlier one.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.write(opened, also_machine.Attachment("mac", "project"))
/// ```
pub fn write(opened: Session, attachment: Attachment) -> Result(Nil, String) {
  let value = register.value(encode(attachment))

  commit(opened, tx.SetRegister(register.FactCustom, key, value))
}

/// Detaches the session. The next call that names a machine is refused.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.clear(opened)
/// ```
pub fn clear(opened: Session) -> Result(Nil, String) {
  commit(opened, tx.DeleteRegister(register.FactCustom, key))
}

/// Writes the attachment cell or removes it, in one commit.
fn commit(opened: Session, write: tx.Write) -> Result(Nil, String) {
  storage.commit(opened.store, tx.Tx(writes: [write], expected: []))
  |> result.replace(Nil)
  |> result.map_error(fn(error) {
    "the attached machine was not recorded: " <> string.inspect(error)
  })
}

fn encode(attachment: Attachment) -> JsonValue {
  also_cell.value(attachment.executor, attachment.workspace)
}

/// Reads the cell or an operator's value, refusing anything but both names.
fn decode(value: JsonValue) -> Result(Attachment, String) {
  let malformed = Error("the attached machine record is malformed")

  // Both names or nothing.
  case value {
    json.Object(fields) ->
      case
        list.key_find(fields, "executor"),
        list.key_find(fields, "workspace")
      {
        Ok(json.String(executor)), Ok(json.String(workspace)) ->
          Ok(Attachment(executor:, workspace:))
        _, _ -> malformed
      }

    json.Null
    | json.Bool(_)
    | json.Int(_)
    | json.Float(_)
    | json.String(_)
    | json.Array(_) -> malformed
  }
}

/// Adds `on` to the schema of every tool that can travel. A session whose
/// daemon has no executor configured keeps its tools exactly as they were.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.offer(decls, ["mac"])
/// ```
pub fn offer(
  decls: List(tool.Described),
  names: List(String),
) -> List(tool.Described) {
  case names {
    [] -> decls
    _ ->
      list.map(decls, fn(described) {
        case list.contains(travelling, described.name) {
          True ->
            tool.Described(
              ..described,
              schema: with_argument(described.schema, names),
            )
          False -> described
        }
      })
  }
}

// The property is optional and closed over the configured names, so a model
// cannot name a machine that does not exist.
/// Appends the machine argument to an object schema's properties.
fn with_argument(schema: JsonValue, names: List(String)) -> JsonValue {
  let property =
    tool.enum_property(
      names,
      "Run this call on another of the user's machines instead of this "
        <> "session's own workspace. Omit it unless the user attached that "
        <> "machine and the work belongs there. Paths and state on it are its "
        <> "own.",
    )

  // Only an object schema has properties to extend.
  case schema {
    json.Object(fields) ->
      json.Object(
        list.map(fields, fn(field) {
          case field {
            #("properties", json.Object(properties)) -> #(
              "properties",
              json.Object(list.append(properties, [#(argument, property)])),
            )
            other -> other
          }
        }),
      )

    json.Null
    | json.Bool(_)
    | json.Int(_)
    | json.Float(_)
    | json.String(_)
    | json.Array(_) -> schema
  }
}

/// Starts the holder. `open` attaches the second machine's workspace for one
/// attachment, and is called at most once for as long as the attachment stands.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.start(fn(attachment) { remote_workspace.attach(..) })
/// ```
pub fn start(
  open: fn(Attachment) -> Result(remote_workspace.Hands, String),
) -> Result(Holder, String) {
  actor.new(Book(held: None))
  |> actor.on_message(fn(book, message) { handle(open, book, message) })
  |> actor.start
  |> result.map(fn(started) { Holder(pid: started.pid, requests: started.data) })
  |> result.map_error(string.inspect)
}

// An attach runs inside the actor, so two first calls share one scope.
/// Serves the holder: reuse the open workspace, replace it, or close it.
fn handle(
  open: fn(Attachment) -> Result(remote_workspace.Hands, String),
  book: Book,
  message: Message,
) -> actor.Next(Book, Message) {
  // A call asks for the workspace, or custody asks the holder to close.
  case message {
    Reach(wanted, reply) ->
      case book.held {
        Some(#(held, hands)) if held == wanted -> {
          process.send(reply, Ok(hands))
          actor.continue(book)
        }

        // Another machine or workspace than the one held: the old scope is
        // closed before the new one is opened. A failed open holds nothing,
        // so the next call tries again.
        Some(#(_, hands)) -> {
          hands.plane.close()
          opened(open, wanted, reply)
        }
        None -> opened(open, wanted, reply)
      }

    Leave(reply) -> {
      // Only an open workspace has calls to keep.
      case book.held {
        Some(#(_, hands)) -> hands.plane.leave()
        None -> Nil
      }

      process.send(reply, Nil)
      actor.continue(book)
    }

    Close(reply) -> {
      // Whatever was opened is closed before the holder goes.
      case book.held {
        Some(#(_, hands)) -> hands.plane.close()
        None -> Nil
      }

      process.send(reply, Nil)
      actor.stop()
    }
  }
}

/// Opens the workspace for `wanted`, answers, and keeps it only if it opened.
fn opened(
  open: fn(Attachment) -> Result(remote_workspace.Hands, String),
  wanted: Attachment,
  reply: Subject(Result(remote_workspace.Hands, String)),
) -> actor.Next(Book, Message) {
  let found = open(wanted)
  process.send(reply, found)

  // Only an open that succeeded is kept.
  case found {
    Ok(hands) -> {
      // The owner port was started by this process and stays linked to it,
      // which is what ends it if the holder dies.
      actor.continue(Book(held: Some(#(wanted, hands))))
    }
    Error(_) -> actor.continue(Book(held: None))
  }
}

/// Releases the holder from the process that started it, once custody holds
/// its cleanup.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.unlink(holder)
/// ```
pub fn unlink(holder: Holder) -> Nil {
  process.unlink(holder.pid)
}

/// Asks the attached machine, if one is open, to keep its running calls while
/// the daemon restarts. A holder that does not answer is left alone, and its
/// scope closes in the ordinary way.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.leave(holder)
/// ```
pub fn leave(holder: Holder) -> Nil {
  let _asked =
    call.try_call(holder.requests, waiting: leave_within_ms, sending: Leave)
  Nil
}

/// Closes the scope the holder opened, if any, and stops it.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.close(holder)
/// ```
pub fn close(holder: Holder) -> Result(Nil, String) {
  call.try_call(holder.requests, waiting: close_within_ms, sending: Close)
  |> result.map_error(fn(fault) {
    case fault {
      call.CalleeGone -> "the attached machine's holder had already stopped"
      call.NoReply -> "the attached machine did not close in time"
    }
  })
}

/// Wraps the session's own run. A call with no `on` is passed on unchanged; a
/// call with one runs on the attached machine or settles as a failure.
///
/// ## Examples
///
/// ```gleam
/// // also_machine.route(plane.run, holder, opened, 60_000, refuse)
/// ```
pub fn route(
  own: fn(ToolRun, wiring.Authority) -> ToolOutcome,
  holder: Holder,
  opened: Session,
  attach_within_ms within: Int,
  refuse refuse: fn(ToolRun, String) -> ToolOutcome,
) -> fn(ToolRun, wiring.Authority) -> ToolOutcome {
  fn(run: ToolRun, authority: wiring.Authority) {
    case target(run.arguments) {
      None -> own(run, authority)
      Some(#(name, rest)) ->
        case
          hands_for(
            holder,
            opened,
            name,
            run.call.name,
            within + attach_margin_ms,
          )
        {
          Ok(hands) ->
            hands.plane.run(
              effects.ToolRun(..run, arguments: foreground(run.call.name, rest)),
              authority,
            )
          Error(reason) -> refuse(run, reason)
        }
    }
  }
}

// The machine a call names, and its arguments without the name. An empty or
// null value is read as no name, which is how some models write an omitted
// optional argument.
/// The machine a call names, and its arguments without the name.
fn target(
  arguments: JsonValue,
) -> Option(#(String, List(#(String, JsonValue)))) {
  case arguments {
    json.Object(fields) ->
      case list.key_pop(fields, argument) {
        Ok(#(json.String(name), rest)) if name != "" -> Some(#(name, rest))
        Ok(_) | Error(Nil) -> None
      }

    json.Null
    | json.Bool(_)
    | json.Int(_)
    | json.Float(_)
    | json.String(_)
    | json.Array(_) -> None
  }
}

// A command on the second machine finishes inside its call, because the tools
// that would follow a background job read the session's own workspace.
/// Holds a command on the second machine to its own call.
fn foreground(
  name: String,
  arguments: List(#(String, JsonValue)),
) -> JsonValue {
  case name {
    "bash" ->
      json.Object(
        arguments
        |> list.filter(fn(field) {
          field.0 != "mode" && field.0 != "lifetime" && field.0 != "heartbeat"
        })
        |> list.append([#("mode", json.String("foreground"))]),
      )
    _ -> json.Object(arguments)
  }
}

/// The workspace a call may run on, or the sentence the model is told.
fn hands_for(
  holder: Holder,
  opened: Session,
  name: String,
  tool_name: String,
  within_ms: Int,
) -> Result(remote_workspace.Hands, String) {
  // A tool that leaves work behind stays with the session's own workspace.
  use Nil <- result.try(case list.contains(travelling, tool_name) {
    True -> Ok(Nil)
    False -> Error(tool_name <> " cannot run on another machine")
  })

  use found <- result.try(read(opened))

  // The cell decides: the name in the call has to be the machine the owner
  // attached.
  use attachment <- result.try(case found {
    Some(attachment) if attachment.executor == name -> Ok(attachment)
    Some(attachment) ->
      Error(
        "this session is attached to "
        <> attachment.executor
        <> " and not to "
        <> name,
      )
    None ->
      Error(
        "no machine is attached to this session. The user attaches one with "
        <> "/machine "
        <> name
        <> " <workspace>",
      )
  })

  call.try_call(holder.requests, waiting: within_ms, sending: Reach(
    attachment,
    _,
  ))
  |> result.map_error(fn(_fault) { name <> " did not answer in time" })
  |> result.flatten
}
