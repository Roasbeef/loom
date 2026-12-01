//// The records insights read: one strand's lineage, reduced to what the
//// pipeline needs and nothing it must not see.
////
//// Insights decide who wrote a message from the stored `Origin` and from
//// nothing else. A message that says "the owner approved this" proves
//// nothing, so the text never selects a label. Reasoning blocks and image
//// bytes are left out here, once, so no later step can render them by
//// mistake. Tests build `Record` values directly, which keeps the pipeline's
//// properties runnable on both targets without minting entry ids.
////
//// ## Flow
////
//// `lineage` → `of_entry` → `source_of` / `frame_of`
////
//// 1. `lineage` walks parent links from a leaf over the entries a host holds,
////    so records on an abandoned branch are never read. It returns the ids it
////    walked and whether it reached the root.
//// 2. `of_entry` reduces one entry to a `Record`, or to nothing for a kind
////    insights ignore.
//// 3. `source_of` maps the stored origin to a `Source`, and `frame_of` marks
////    the harness's own frames among messages that have no origin.
////
//// ## Who is a person
////
//// A stored origin names a principal, and a principal is a person only to the
//// daemon that holds it. An origin that came from another daemon, or through a
//// relay that stores every remote author under the local owner, names someone
//// this daemon cannot vouch for. So the caller builds one `Known` value from
//// the principals it holds (`known`), and a human origin outside it is an
//// unknown author. A relayed session passes `no_one`. Nothing else makes a
//// `Human` source, and only a `Human` source can support a claim about a
//// person.
////
//// The same `Known` value goes to `lineage` when claims are made and to
//// `assemble.Stored` when cards are built. A claim or an answer stored while a
//// session lived on another daemon travels with the session, so the daemon that
//// shows it must ask again who it knows. The empty id is never known, whatever
//// the set held, and `Known` is a type of its own so that it cannot be swapped
//// for the set of lineage entry ids, which is also a `Set(String)`.

import core/entry.{type Entry}
import core/ids
import core/json
import core/message.{type AgentMessage, type Origin}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import session_view/composer
import session_view/insight
import session_view/timeline
import session_view/transcript_lines

/// The principals this daemon holds, which are the only ones it may call a
/// person. The empty id is never in it.
pub opaque type Known {
  Known(principals: Set(String))
}

/// The principals a daemon holds, from its set of them. The empty id is left
/// out, so no code that reads a stored principal can match an empty one, and so
/// is an id over `insight.principal_bytes`, which no stored cell could hold.
///
/// ## Examples
///
/// ```gleam
/// assert record.is_known(record.known(set.from_list(["p-1"])), "p-1")
/// ```
///
/// ```gleam
/// assert !record.is_known(record.known(set.from_list([""])), "")
/// ```
pub fn known(principals: Set(String)) -> Known {
  Known(
    set.filter(principals, fn(one) {
      one != "" && insight.bytes(one) <= insight.principal_bytes
    }),
  )
}

/// Nobody is known, as in a relayed session.
///
/// ## Examples
///
/// ```gleam
/// assert !record.is_known(record.no_one(), "p-1")
/// ```
pub fn no_one() -> Known {
  Known(set.new())
}

/// Whether the daemon holds this principal.
///
/// ## Examples
///
/// ```gleam
/// assert !record.is_known(record.no_one(), "")
/// ```
pub fn is_known(on: Known, principal: String) -> Bool {
  set.contains(on.principals, principal)
}

/// Who wrote a user-role message, from the stored `Origin`.
pub type Source {
  /// A human principal. Only this source can support a claim about a person.
  Human(principal: String, name: String)

  /// A peer agent in another session.
  Peer(session: String, strand: String)

  /// Another strand of the same session, such as a sub-agent.
  Strand(strand: String)

  /// Text that arrived through a stored project trigger. The actor is the
  /// source's own claim and carries no authority.
  Trigger(source: String, actor: String)

  /// No origin: hooks, schedules, notices and histories saved before origins
  /// existed. The frame says which harness frame the text is, when it is one.
  Unknown(frame: Frame)
}

/// What a message with no origin is, read from the harness's own framing.
pub type Frame {
  /// Nothing recognised. The message is kept, labelled "harness or unknown".
  PlainFrame

  /// An advisor's frame. It is kept, labelled as the advisor's.
  AdvisorFrame

  /// Injected context that repeats what other records say: the memory or notes
  /// index, a rule or a heartbeat. It is left out.
  InjectedFrame

  /// A `[loom] ` notice that is not a routine injection, such as a background
  /// job or an approval notice. It is kept short, as harness text.
  NoticeFrame
}

/// Whether a tool call or result failed.
pub type Outcome {
  Succeeded
  Failed
}

/// One tool call of an assistant response. The arguments are kept as JSON text
/// so the renderer can clip them without knowing each tool's schema.
pub type Call {
  Call(
    /// The tool's name.
    name: String,
    /// The `path` argument, for the file tools whose content is not rendered.
    path: String,
    /// The arguments as JSON text.
    arguments: String,
  )
}

/// What a record holds.
pub type Body {
  /// A user-role message: who wrote it, and its stored text blocks one by
  /// one. The blocks are kept apart because what a person sent is decided for
  /// each block, never for their join.
  Said(source: Source, blocks: List(String))

  /// An assistant response: its text blocks joined, its calls, and the
  /// provider's error text when the response stopped with an error.
  Responded(text: String, calls: List(Call), failure: Option(String))

  /// A tool result's text.
  Returned(tool: String, text: String, outcome: Outcome)

  /// A compaction. Its summary is not read.
  Compacted
}

/// One record of a strand's lineage.
pub type Record {
  Record(
    /// The entry id, as text.
    id: String,
    /// The parent's entry id, or `None` for a root.
    parent: Option(String),
    /// The storage sequence.
    seq: Int,
    /// Unix milliseconds.
    ts: Int,
    body: Body,
  )
}

/// Whether a walk reached the first entry of the session.
pub type Reach {
  /// The walk ended at an entry with no parent.
  ReachedRoot

  /// The walk ended at a parent the entries do not hold, or at an entry it had
  /// already walked. What it read is not a whole lineage.
  Cut
}

/// What a walk of the lineage found.
pub type Lineage {
  Lineage(
    /// The records of the lineage, oldest first.
    records: List(Record),
    /// The id of every entry the walk passed, oldest first, including the kinds
    /// that make no record. This is what tells whether a stored leaf is an
    /// ancestor of the present one.
    walked: List(String),
    /// Whether the walk reached the root. A lineage that did not is not used.
    reach: Reach,
  )
}

/// Walks `leaf`'s ancestry over `entries`. An entry kind insights ignore is
/// walked through and makes no record. A parent missing from `entries`, or a
/// loop, ends the walk and the result says `Cut`. `known` is the set of
/// principals this daemon holds: a human origin outside it is an unknown
/// author, and `no_one` makes every human origin unknown.
///
/// ## Examples
///
/// ```gleam
/// assert record.lineage([], "missing", record.no_one())
///   == record.Lineage([], [], record.Cut)
/// ```
pub fn lineage(entries: List(Entry), leaf: String, known: Known) -> Lineage {
  let by_id =
    list.fold(entries, dict.new(), fn(table, one) {
      dict.insert(table, ids.entry_id_to_string(one.id), one)
    })

  walk(by_id, Some(leaf), known, set.new(), Lineage([], [], Cut))
}

/// Follows parent links, prepending so the result is oldest first.
fn walk(
  by_id: Dict(String, Entry),
  at: Option(String),
  known: Known,
  seen: Set(String),
  found: Lineage,
) -> Lineage {
  case at {
    None -> Lineage(..found, reach: ReachedRoot)
    Some(id) ->
      case set.contains(seen, id), dict.get(by_id, id) {
        False, Ok(one) -> {
          let parent = option.map(one.parent, ids.entry_id_to_string)

          // A record kind insights ignore is walked through and not returned.
          let records = case of_entry(one, known) {
            Some(made) -> [made, ..found.records]
            None -> found.records
          }

          let next =
            Lineage(..found, records: records, walked: [id, ..found.walked])

          walk(by_id, parent, known, set.insert(seen, id), next)
        }

        // A missing parent or a loop leaves the walk cut short.
        _, _ -> Lineage(..found, reach: Cut)
      }
  }
}

/// Reduces one entry to a `Record`, or to nothing for a branch summary, a
/// custom entry or a custom message.
///
/// ## Examples
///
/// ```gleam
/// // record.of_entry(a_compaction_entry, record.no_one()) -> Some(Record(.., Compacted))
/// ```
pub fn of_entry(one: Entry, known: Known) -> Option(Record) {
  let parent = option.map(one.parent, ids.entry_id_to_string)
  let make = fn(body) {
    Some(Record(ids.entry_id_to_string(one.id), parent, one.seq, one.ts, body))
  }

  // Only conversation messages and compactions carry anything to read.
  case one {
    entry.MessageEntry(message: sent, ..) ->
      case body_of(sent, known) {
        Some(body) -> make(body)
        None -> None
      }
    entry.CompactionEntry(..) -> make(Compacted)
    entry.BranchSummaryEntry(..) | entry.CustomEntry(..) -> None
  }
}

/// The body of one message. Custom messages have none.
fn body_of(sent: AgentMessage, known: Known) -> Option(Body) {
  // A custom message has no body.
  case sent {
    message.UserMessage(content:, origin:, ..) -> {
      let blocks = user_blocks(content)

      Some(Said(
        source_of(origin, sent, string.join(blocks, "\n"), known),
        blocks,
      ))
    }

    message.AssistantMessage(content:, stop_reason:, error_message:, ..) ->
      Some(
        Responded(
          text: assistant_text(content),
          calls: calls_of(content),
          failure: case stop_reason, error_message {
            message.Errored, Some(why) -> Some(why)
            message.Errored, None -> Some("response failed")
            _, _ -> None
          },
        ),
      )

    message.ToolResultMessage(tool_name:, content:, is_error:, ..) ->
      Some(
        Returned(tool_name, result_text(content), case is_error {
          True -> Failed
          False -> Succeeded
        }),
      )

    message.CustomMessage(..) -> None
  }
}

/// The author of a user-role message. Only the stored origin decides this, and
/// a human origin counts only for a principal in `known`.
///
/// ## Examples
///
/// ```gleam
/// // A message with no origin is `Unknown(PlainFrame)` unless it is one of the
/// // harness's own frames. A human origin whose principal is not in `known` is
/// // `Unknown(PlainFrame)` too.
/// ```
pub fn source_of(
  origin: Option(Origin),
  sent: AgentMessage,
  text: String,
  known: Known,
) -> Source {
  case origin {
    Some(message.Origin(principal:, name:)) ->
      case is_known(known, principal) {
        True -> Human(principal, name)
        False -> Unknown(PlainFrame)
      }
    Some(message.PeerOrigin(session:, strand:)) -> Peer(session, strand)
    Some(message.StrandOrigin(strand:)) -> Strand(strand)
    Some(message.TriggerOrigin(source:, actor:, ..)) -> Trigger(source, actor)
    None -> Unknown(frame_of(sent, text))
  }
}

/// Which harness frame a message with no origin is. The test is the
/// transcript's own, so a frame the transcript draws as nothing a person said
/// is left out here too. A person who types such text has an origin and is
/// never asked.
///
/// ## Examples
///
/// ```gleam
/// assert record.frame_of_text("[loom] idle heartbeat: work") == record.InjectedFrame
/// ```
pub fn frame_of(sent: AgentMessage, text: String) -> Frame {
  case transcript_lines.advisor_payload(sent) {
    Some(_) -> AdvisorFrame
    None ->
      case timeline.harness_written(sent) {
        True -> InjectedFrame
        False -> frame_of_text(text)
      }
  }
}

/// The frame of a bare text with no origin, by its `[loom] ` prefix.
pub fn frame_of_text(text: String) -> Frame {
  case string.starts_with(text, composer.harness_injection_prefix) {
    False -> PlainFrame
    True ->
      // Only the routine injections that repeat standing configuration are
      // dropped. Any other `[loom] ` text, an approval notice for example, is
      // kept as harness text, which can never support a claim.
      case list.any(routine_notices, string.starts_with(text, _)) {
        True -> InjectedFrame
        False -> NoticeFrame
      }
  }
}

/// How the routine notices that repeat standing configuration begin, as their
/// producers write them: a scheduled heartbeat (`client/schedule.injection`), the
/// idle heartbeat (`client/notice.heartbeat_text`) and a triggered project rule
/// (`client/rules.injection`). A test in `client` holds each to its producer.
pub const routine_notices = [
  "[loom] scheduled heartbeat", "[loom] idle heartbeat:",
  "[loom] triggered project rule",
]

/// A user message's text blocks, each alone. Images are not read.
fn user_blocks(content: List(message.UserBlock)) -> List(String) {
  list.filter_map(content, fn(block) {
    case block {
      message.UserText(text:, ..) -> Ok(text)
      message.UserImage(..) -> Error(Nil)
    }
  })
}

/// An assistant response's text blocks, joined. Reasoning is never read.
fn assistant_text(content: List(message.AssistantBlock)) -> String {
  list.filter_map(content, fn(block) {
    case block {
      message.AssistantText(text:, ..) -> Ok(text)
      message.AssistantThinking(..) | message.AssistantToolCall(..) ->
        Error(Nil)
    }
  })
  |> string.join("\n")
}

/// An assistant response's calls.
fn calls_of(content: List(message.AssistantBlock)) -> List(Call) {
  list.filter_map(content, fn(block) {
    case block {
      message.AssistantToolCall(call) -> Ok(call_of(call))
      message.AssistantText(..) | message.AssistantThinking(..) -> Error(Nil)
    }
  })
}

/// One call as the renderer reads it: name, path argument and JSON text.
fn call_of(call: message.ToolCall) -> Call {
  // Only a string `path` argument is read, since the file tools name their target there.
  let path = case call.arguments {
    json.Object(fields) ->
      case list.key_find(fields, "path") {
        Ok(json.String(value)) -> value
        _ -> ""
      }
    _ -> ""
  }

  Call(call.name, path, json.to_string(call.arguments))
}

/// A tool result's text blocks, joined. Images are not read.
fn result_text(content: List(message.ToolResultBlock)) -> String {
  list.filter_map(content, fn(block) {
    case block {
      message.ToolResultText(text:, ..) -> Ok(text)
      message.ToolResultImage(..) -> Error(Nil)
    }
  })
  |> string.join("\n")
}
