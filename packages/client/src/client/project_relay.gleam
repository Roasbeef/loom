//// What a relay delivers, read totally and translated into the project engine's
//// triggers (protocol-change/156).
////
//// A relay is a program outside the daemon that carries messages from somewhere
//// people and agents write, such as a chat channel or a forum, into one project.
//// The composer records everything it is given as the owner's, which is right for
//// the owner's own client and wrong for a shared room: each person in the room
//// would hold the owner's authority. A relay says who wrote each message, and
//// this module turns that name into a class of sender with the owner's own lists.
////
//// ## What a relay is trusted with
////
//// The daemon can't check who wrote a message in a room it does not see, so it
//// takes the relay's word for the name, the thread and whether the agent was
//// addressed. Two bounds keep that word small:
////
//// - `Owner` is never produced here, whoever delivers. The most a relay can claim
////   is a person on its own allow list.
//// - A relay reaches the one project its table names, under its own source name.
////   The ids it makes carry that name, so it cannot write into a thread, or take
////   the id of a message, that belongs to GitHub, the composer or another relay.
////
//// ## When the owner wants more than the relay's word
////
//// The table may name a program, its `checker`, that says whether a message is from
//// the name on it (protocol-change/163). A room whose people sign what they write has
//// such a proof, and the relay hands it over with the message without reading it. The
//// daemon does not know what a proof looks like. It asks the program and takes a yes or
//// a no.
////
//// A message that is not shown to be from its writer is kept under the name with a `?`
//// before it. No list can hold such a name, so it is a stranger's message here and in
//// every later look at the table. When the program gives no answer the message is not
//// taken, and the relay brings it again.
////
//// ## Who may deliver
////
//// The owner's credential may, and so may the one member the relay's table names.
//// That member needs no session, and its credential does nothing else in a
//// project, so the program that listens to a room does not have to hold a
//// credential that could post as the owner. A caller that may not deliver gets
//// one answer whether or not the project or the relay exists.
////
//// ## Repeats
////
//// A trigger's id is a function of the relay's name and the id the relay gave the
//// message. A relay that never saw its answer sends the same id again, and the
//// engine holds one trigger.
////
//// ## Flow
////
//// `authorized` → `to_check` → `arrival` → `class_of`
////
//// 1. `authorized` finds the relay a delivery is for and decides whether the
////    caller may use it.
//// 2. `to_check` is the command to ask about the writer first, if there is one.
//// 3. `arrival` checks the delivery's names, finds the first rule that matches and
////    builds the trigger with the text to store.
//// 4. `class_of` is where a name becomes a class of sender, from the owner's lists
////    and nothing else.

import client/project_github.{type Arrival, Arrival}
import client/project_sources.{type Relay, type Rule}
import client/project_starts
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/model.{type Addressing}

/// The longest id a relay gives a message or a thread, in bytes.
pub const max_id_bytes = 64

/// Who is delivering, as the daemon authenticated them.
pub type Caller {
  /// The owner's credential.
  AsOwner

  /// A member's credential.
  AsMember(
    /// The member's principal id.
    principal: String,
  )
}

/// One message as a relay hands it over.
pub type Delivery {
  Delivery(
    /// The relay's name in the configuration.
    source: String,
    /// The relay's own id for the message, which makes a repeat harmless.
    request: String,
    /// The relay's own id for the conversation the message belongs to.
    thread: String,
    /// Who wrote it, as the relay names them.
    sender: String,
    /// Whether it was said to the agent.
    addressing: Addressing,
    /// What it says.
    text: String,
    /// The thread or hand-off of the project's own that it came back about, if it
    /// is in one (protocol-change/160).
    post: Option(String),
    /// What the relay has to show that the sender wrote it. Only a `checker` reads it.
    proof: Option(String),
  )
}

/// What is known of whether a message is from the name on it. An answer carries the
/// command that gave it, so that one from before the table changed counts for nothing.
pub type Standing {
  /// Nobody was asked.
  Unchecked

  /// The program says that it is.
  Shown(
    /// The command that was run.
    by: List(String),
  )

  /// The program says that this is not shown.
  NotShown(
    /// The command that was run.
    by: List(String),
  )
}

/// What a relay says became of something the project started.
pub type Report {
  Report(
    /// The relay's name in the configuration.
    source: String,
    /// The id the project gave it.
    post: String,
    /// What became of it.
    outcome: project_starts.Outcome,
    /// Who did it, as the relay names them.
    by: Option(String),
  )
}

/// What a report did.
pub type Taken {
  /// It is in the ledger.
  Recorded

  /// The project knew it already, or something later.
  AlreadyKnown

  /// The project never gave this relay that id, or has forgotten it. Nothing is
  /// wrong with the relay, and it goes on.
  Forgotten
}

/// Why a delivery was not taken.
pub type Refusal {
  /// The caller may not deliver here. It says nothing about what exists.
  NotAllowed

  /// The delivery is not well formed, in words. Sending it again changes nothing.
  Refused(
    /// What is wrong.
    words: String,
  )

  /// The project did not take it, and may later. The relay sends it again.
  Unavailable
}

/// The relay a delivery is for, when the caller may use it. The owner is told
/// that a relay does not exist, and a member is not.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay.authorized([], project_relay.AsMember("m"), "chat")
///   == Error(project_relay.NotAllowed)
/// ```
pub fn authorized(
  relays: List(Relay),
  caller: Caller,
  source: String,
) -> Result(Relay, Refusal) {
  let found = list.find(relays, fn(relay) { relay.name == source })

  // A member is admitted only by the table that names it.
  case caller, found {
    AsOwner, Ok(relay) -> Ok(relay)
    AsOwner, Error(Nil) ->
      Error(Refused(
        "this project has no relay named `" <> clipped(source) <> "`",
      ))
    AsMember(principal), Ok(relay) ->
      case relay.principal == Some(principal) {
        True -> Ok(relay)
        False -> Error(NotAllowed)
      }
    AsMember(_), Error(Nil) -> Error(NotAllowed)
  }
}

/// A source name as a refusal repeats it: only a name that could be one.
fn clipped(source: String) -> String {
  project_sources.plain_login(source, "")
  |> result.unwrap("?")
}

/// The command to ask whether a delivery is from its sender, or none when the relay's
/// word is taken. The names are checked first, so a program is never started for a
/// delivery that can't be taken.
///
/// ## Examples
///
/// ```gleam
/// // project_relay.to_check(relay, delivery) == Ok(Some(["/opt/bin/check"]))
/// ```
pub fn to_check(
  relay: Relay,
  delivery: Delivery,
) -> Result(Option(List(String)), Refusal) {
  plain_names(delivery) |> result.replace(relay.checker)
}

/// The name a delivery is kept under. An answer to another command than the table's,
/// or none where the table has a command, is no answer, and the relay sends the message
/// again.
fn writer(
  relay: Relay,
  delivery: Delivery,
  standing: Standing,
) -> Result(String, Refusal) {
  case relay.checker, standing {
    None, _ -> Ok(delivery.sender)
    Some(command), Shown(by:) if by == command -> Ok(delivery.sender)
    Some(command), NotShown(by:) if by == command ->
      Ok(unproved <> delivery.sender)
    Some(_), Unchecked | Some(_), Shown(_) | Some(_), NotShown(_) ->
      Error(Unavailable)
  }
}

/// Goes before a name that is not shown to be the writer's. `sender_name` refuses it, so
/// neither a list nor a delivery can hold such a name.
const unproved = "?"

/// Whether a delivery's own ids and its sender's name are plain.
fn plain_names(delivery: Delivery) -> Result(Nil, Refusal) {
  use Nil <- result.try(plain_id(delivery.request, "request_id"))
  use Nil <- result.try(plain_id(delivery.thread, "thread"))
  project_sources.sender_name(delivery.sender) |> result.map_error(Refused)
}

/// The trigger a delivery makes. It is the only place a relay's names enter the
/// engine, and each is checked here or refused whole.
///
/// ## Examples
///
/// ```gleam
/// // project_relay.arrival(relay, rules, delivery, project_relay.Unchecked, now)
/// // -> Ok(Arrival(trigger, ActorId("loom-bot"), "ship it"))
/// ```
pub fn arrival(
  relay: Relay,
  rules: List(Rule),
  delivery: Delivery,
  standing: Standing,
  now_ms: Int,
) -> Result(Arrival, Refusal) {
  use Nil <- result.try(plain_names(delivery))
  use name <- result.map(writer(relay, delivery, standing))

  // The rule is matched against what will be stored, as it is for GitHub.
  let body = project_github.bounded(delivery.text)
  let sender = class_of(relay, name)
  let trigger =
    model.Trigger(
      id: trigger_id(relay.name, delivery.request),
      source: model.SourceId(relay.name),
      thread: thread_id(relay.name, delivery.thread),
      actor: model.ActorId(name),
      inputs: model.Inputs(
        sender:,
        addressing: delivery.addressing,
        rule: rule_for(rules, relay, sender, name, body),
        answers: answers_to(relay, sender, delivery.addressing),
      ),
      generation: 0,
      at_ms: now_ms,
    )
  Arrival(trigger:, bot: model.ActorId(relay.account), body:)
}

/// Whether the router may answer a message: the owner said what this relay's
/// listed senders may be told, and one of them said it to the agent. The mark is
/// kept with the message, so a later change of the table does not make an old one
/// answerable. `listed_and_shared` is asked again when the answer is written.
fn answers_to(
  relay: Relay,
  sender: model.Sender,
  addressing: Addressing,
) -> model.Answers {
  let reads = relay.overheard == project_sources.ReadsOverheard

  // The mark is the most the router may do for this sender with this message.
  case relay.share, addressing, sender {
    Some(_), model.Addressed, model.Person
    | Some(_), model.Addressed, model.ListedBot
    -> model.AnswersAllowed

    // What a person only said in the agent's hearing is read when the table asks,
    // and answered when the table also says what may be told. An agent's is not:
    // two agents reading each other would go on for ever.
    Some(_), model.Unaddressed, model.Person if reads -> model.OverheardMayAnswer
    None, model.Unaddressed, model.Person if reads -> model.Overheard
    Some(_), model.Addressed, model.Unlisted
    | Some(_), model.Addressed, model.Owner
    | Some(_), model.Addressed, model.CiFailure
    | Some(_), model.Unaddressed, _
    | None, _, _
    -> model.AnswersWithheld
  }
}

/// Whether the relay's table, as it is now, lets the router answer this sender.
///
/// ## Examples
///
/// ```gleam
/// // -> False for a relay without `share`, whoever asks
/// ```
pub fn listed_and_shared(relay: Relay, sender: String) -> Bool {
  option.is_some(relay.share) && class_of(relay, sender) != model.Unlisted
}

/// The first of the relay's rules that matches, as the gate reads it.
fn rule_for(
  rules: List(Rule),
  relay: Relay,
  sender: model.Sender,
  name: String,
  body: String,
) -> Option(model.RuleMatch) {
  project_sources.matching(rules, relay.name, sender, name, body)
  |> option.map(fn(rule) {
    model.RuleMatch(model.RuleId(rule.name), rule.approvals)
  })
}

/// The sender's class from the relay's literal lists. A name on both is a person,
/// as it is for GitHub. The comparison is exact, because only the relay knows
/// whether two spellings are one account.
///
/// ## Examples
///
/// ```gleam
/// // project_relay.class_of(relay, "nobody-listed") == model.Unlisted
/// ```
pub fn class_of(relay: Relay, sender: String) -> model.Sender {
  case list.contains(relay.allow, sender), list.contains(relay.bots, sender) {
    True, _ -> model.Person
    False, True -> model.ListedBot
    False, False -> model.Unlisted
  }
}

/// The trigger id of a relay's message. The `~` is outside the alphabet of a
/// composer request id, of a relay's name and of a relay's own ids, so neither
/// another source nor another relay can make this id.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay.trigger_id("chat", "42") == model.TriggerId("r~chat~42")
/// ```
pub fn trigger_id(source: String, request: String) -> model.TriggerId {
  model.TriggerId(scoped(source, request))
}

/// The thread of a relay's conversation, apart from every other source's. A
/// ticket follows a thread by its name, so a relay that could name `gh-12` would
/// reach the worker that follows that pull request.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay.thread_id("chat", "gh-12") == model.ThreadId("r~chat~gh-12")
/// ```
pub fn thread_id(source: String, thread: String) -> model.ThreadId {
  model.ThreadId(scoped(source, thread))
}

/// Whether a trigger's id is one a relay's message has.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay.is_relayed("r~chat~42")
/// assert !project_relay.is_relayed("r-chat-42")
/// ```
pub fn is_relayed(trigger: String) -> Bool {
  string.starts_with(trigger, prefix)
}

/// A relay's own id out of one that `trigger_id` or `thread_id` made for it, or
/// nothing for any other id.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay.unscoped("chat", "r~chat~42") == Ok("42")
/// assert project_relay.unscoped("chat", "gh-12") == Error(Nil)
/// ```
pub fn unscoped(source: String, id: String) -> Result(String, Nil) {
  let scope = scoped(source, "")

  // Another relay's name can begin with this one's, and the `~` tells them apart.
  case string.starts_with(id, scope) {
    True -> Ok(string.drop_start(id, string.length(scope)))
    False -> Error(Nil)
  }
}

/// What every id of a relay's begins with.
const prefix = "r~"

fn scoped(source: String, id: String) -> String {
  prefix <> source <> "~" <> id
}

/// An id a relay chose: letters, digits and hyphens. A ticket's id and its branch
/// are grown from it, and these are the characters both carry unescaped.
fn plain_id(id: String, field: String) -> Result(Nil, Refusal) {
  let letters =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"

  // An id that is not plain is refused whole, so no two ids become one.
  case project_sources.drawn_from(id, letters, max_id_bytes) {
    True -> Ok(Nil)
    False ->
      Error(Refused(field <> " must be 1 to 64 letters, digits and hyphens"))
  }
}
