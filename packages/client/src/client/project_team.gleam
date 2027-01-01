//// A team that an owner signed for, as the daemon keeps and works it
//// (protocol-change/166).
////
//// An agent in a room may ask its owner for a team: a few more agents of its own,
//// each with one job, a most of tokens and a common end. The owner signs the list in
//// that room and never in Loom. A relay then brings the signed list here, and the
//// program that the owner's table names says whether it is what was signed. From then
//// on the daemon makes a project for each member, and it alone sees to it that the team
//// ends: at its time, when the relay or the owner says so, and for one member when its
//// tokens are used.
////
//// This module is the list as a value, the rules on it, and the file it is kept in.
//// `client/daemon/project_teams` performs what `next` says. No clock is read here and
//// nothing is written.
////
//// ## One file for each team, and it is written first
////
//// The record goes to disk before anything is made from it, and what was made is
//// written behind it. A daemon that dies in between finds a member that is `Unmade` and
//// makes it again, which finds what is there. So a project never exists that no record
//// names, and an end always knows whom to stop.
////
//// ## An end is for good
////
//// A team that ends stays in its file as ended, and one the daemon never heard of gets
//// a file that says so too. The word that it is over may overtake the word that it was
//// signed, and without the file the second would start a team that nobody wants.
////
//// ## What a member may do
////
//// Its project is one of the owner's like any other, with one relay: its proposer's,
//// under a name of its own (`relay_for`). The proposer and the other members are among
//// the bots it listens to. It can ask for no team, so a team never grows another.
////
//// ## Flow
////
//// `asked` → `next` → `made`, `stopped`, `measured` → `encode` → `decoder`
////
//// 1. `asked` holds a list that a relay brought against the owner's table and the clock.
//// 2. `next` is the one thing to do now, from the record and the time.
//// 3. `made`, `stopped` and `measured` are the record after it was done.
//// 4. `standing` reads a workspace's name back into its team and its place there, which
////    is how a project that starts finds out that it is a member's.

import client/project_sources.{type Relay, type Sources, Relay, Sources}
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/model

/// The most bytes of a member's job, as the room's own rule has it.
pub const max_job_bytes = 4000

/// The most tokens one member may be given.
pub const max_tokens = 1_000_000_000

/// The most time a team may have, in milliseconds. It is 31 days, and only keeps a
/// mistake from making a team that nobody ever has to renew.
pub const max_life_ms = 2_678_400_000

/// A team.
pub type Team {
  Team(
    /// The team's id in this daemon, from `id_of`.
    id: String,
    /// The project of the agent that asked.
    project: String,
    /// The relay that brought it, by its name in the owner's table.
    source: String,
    /// The digest of what the owner signed, which is the room's name for it.
    team: String,
    /// The agent that asked, under its name in the room.
    proposer: String,
    /// When it ends, in Unix milliseconds.
    until_ms: Int,
    /// Whether it goes on.
    stage: Stage,
    /// Who is in it, in the order the owner signed.
    members: List(Member),
  )
}

/// A team as a relay brings it, before anything of it is believed.
pub type Asking {
  Asking(
    /// The relay's name in the owner's table.
    source: String,
    /// The digest of what the owner signed.
    team: String,
    /// The agent that asked.
    proposer: String,
    /// When it is to end, in Unix milliseconds.
    until_ms: Int,
    /// Who is to be in it.
    members: List(Wanted),
    /// What the relay has to show that the owner signed it. Only the checker reads it.
    proof: String,
  )
}

/// A member as a relay names it.
pub type Wanted {
  Wanted(
    /// Its name in the room.
    name: String,
    /// What it is to do.
    job: String,
    /// The most tokens it may use.
    tokens: Int,
  )
}

/// Whether a team goes on.
pub type Stage {
  /// Its members work, or are being made.
  Going

  /// It is over, and somebody has still to be stopped.
  Ending(
    /// Why.
    why: Why,
  )

  /// It is over and nobody is left.
  Ended(
    /// Why.
    why: Why,
  )
}

/// Why a team is over.
pub type Why {
  /// Its time ran out.
  TimeRanOut

  /// The relay or the owner said so.
  ToldTo
}

/// One member.
pub type Member {
  Member(
    /// Its name in the room.
    name: String,
    /// What it is to do, as the owner signed it.
    job: String,
    /// The most tokens it may use.
    tokens: Int,
    /// How far it is.
    work: Work,
  )
}

/// How far a member is.
pub type Work {
  /// It is not known to have a project. Half of one may be there.
  Unmade

  /// Its project runs.
  Working(
    /// The project.
    project: String,
  )

  /// Its tokens are used, and its project has still to be stopped.
  Spent

  /// Its project is stopped, and stays so.
  Stopped
}

/// What to do for a team now.
pub type Step {
  /// Nothing, until time passes or somebody says something.
  Rest

  /// Write this record.
  Keep(
    /// The record.
    team: Team,
  )

  /// Make this member's project, or finish one that is half there.
  Make(
    /// The member's place in the team, from 0.
    place: Int,
    /// The member.
    member: Member,
  )

  /// Stop this member's project, whatever of it there is.
  Stop(
    /// The member's place in the team, from 0.
    place: Int,
    /// The member.
    member: Member,
  )
}

/// A team's id in this daemon. It is made from the project and the relay as well as
/// from what was signed, so what one relay says of a team never touches another's.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.id_of("p-1", "room", "ab") != project_team.id_of("p-2", "room", "ab")
/// ```
pub fn id_of(project: String, source: String, team: String) -> String {
  // A project's id and a relay's name have no `~` in them.
  crypto.hash(
    crypto.Sha256,
    bit_array.from_string(project <> "~" <> source <> "~" <> team),
  )
  |> bit_array.base16_encode
  |> string.lowercase
}

/// The team that a relay asks for, or why the daemon does not take it. The words are
/// for whoever runs the relay. That the owner signed it is the checker's to say, and is
/// asked before the answer here is acted on.
///
/// ## Examples
///
/// ```gleam
/// // project_team.asked("p-1", relay, asking, now_ms)
/// // -> Error("the relay `room` has no `team_size`, so it brings no teams")
/// ```
pub fn asked(
  project: String,
  relay: Relay,
  asking: Asking,
  now_ms: Int,
) -> Result(Team, String) {
  use Nil <- result.try(allowed(relay, list.length(asking.members)))
  use Nil <- result.try(is_digest(asking.team))

  // The project belongs to one agent, and only that one can want a team of it.
  use <- bool.guard(
    asking.proposer != relay.account,
    Error("a team is for this relay's own account only"),
  )
  use Nil <- result.try(in_time(asking.until_ms, now_ms))
  use members <- result.try(
    list.try_map(asking.members, member(_, asking.proposer)),
  )
  let names = list.map(members, fn(member) { member.name })

  // Two members of one name would be one to everybody who writes to them.
  use <- bool.guard(
    list.unique(names) != names,
    Error("two members of a team have one name"),
  )
  Ok(Team(
    id: id_of(project, relay.name, asking.team),
    project:,
    source: relay.name,
    team: asking.team,
    proposer: asking.proposer,
    until_ms: asking.until_ms,
    stage: Going,
    members:,
  ))
}

/// Whether the owner's table lets this relay bring a team of this size.
fn allowed(relay: Relay, size: Int) -> Result(Nil, String) {
  case relay.team_size {
    0 ->
      Error(
        "the relay `"
        <> relay.name
        <> "` has no `team_size`, so it brings no teams",
      )
    most if size >= 1 && size <= most -> Ok(Nil)
    most ->
      Error(
        "the owner lets a team have 1 to " <> int.to_string(most) <> " members",
      )
  }
}

/// Whether a text is the digest of something signed: 64 small hexadecimal digits.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.is_digest("ab") == Error("team must be 64 hexadecimal digits")
/// ```
pub fn is_digest(text: String) -> Result(Nil, String) {
  let is_one =
    string.byte_size(text) == 64
    && project_sources.drawn_from(text, "0123456789abcdef", 64)
  use <- bool.guard(is_one, Ok(Nil))
  Error("team must be 64 hexadecimal digits")
}

/// Holds the end of a team to the time ahead, and to a month of it.
fn in_time(until_ms: Int, now_ms: Int) -> Result(Nil, String) {
  use <- bool.guard(until_ms <= now_ms, Error("the team's time is over"))
  use <- bool.guard(
    until_ms > now_ms + max_life_ms,
    Error("a team lasts 31 days at most"),
  )
  Ok(Nil)
}

/// One member, held to what a sender's name, a prompt and a limit may be.
fn member(asked: Wanted, proposer: String) -> Result(Member, String) {
  let Wanted(name:, job:, tokens:) = asked
  use Nil <- result.try(project_sources.sender_name(name))
  let own = string.starts_with(name, proposer <> "-") && name != proposer <> "-"

  // The name says whose member it is, on the board as in the room.
  use <- bool.guard(
    !own,
    Error("a member's name begins with its proposer's and a hyphen"),
  )
  use <- bool.lazy_guard(
    string.trim(job) == "" || string.byte_size(job) > max_job_bytes,
    fn() {
      Error(
        "a member's job is 1 to " <> int.to_string(max_job_bytes) <> " bytes",
      )
    },
  )
  use <- bool.lazy_guard(tokens < 1 || tokens > max_tokens, fn() {
    Error("a member's tokens are 1 to " <> int.to_string(max_tokens))
  })
  Ok(Member(name:, job:, tokens:, work: Unmade))
}

/// The record of a team that is over and that the daemon never had.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.never_had("p-1", "room", "ab").members == []
/// ```
pub fn never_had(project: String, source: String, team: String) -> Team {
  Team(
    id: id_of(project, source, team),
    project:,
    source:,
    team:,
    proposer: "",
    until_ms: 0,
    stage: Ended(ToldTo),
    members: [],
  )
}

/// The one thing to do for a team now. A member whose place is in `failed` could not be
/// made or stopped in this round, and is left for the next one so that it holds up
/// nobody else.
///
/// The end of the time is looked at before anything else, and a team that is over makes
/// nobody. So no member starts after the end, however long the daemon was away.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.next(project_team.never_had("p-1", "room", "ab"), [], 0)
///   == project_team.Rest
/// ```
pub fn next(team: Team, failed: List(Int), now_ms: Int) -> Step {
  case team.stage {
    Ended(_) -> Rest
    Going if team.until_ms <= now_ms ->
      Keep(Team(..team, stage: Ending(TimeRanOut)))

    // Somebody whose tokens are used is stopped before anybody else is made.
    Going ->
      first(team, failed, Stop, fn(work) { work == Spent })
      |> result.try_recover(fn(_) {
        first(team, failed, Make, fn(work) { work == Unmade })
      })
      |> result.unwrap(Rest)

    // Half a project may stand behind a member that is not known to have one, so an
    // end goes to everybody who is not known to be stopped.
    Ending(why:) ->
      case list.all(team.members, fn(member) { member.work == Stopped }) {
        True -> Keep(Team(..team, stage: Ended(why:)))
        False ->
          first(team, failed, Stop, fn(work) { work != Stopped })
          |> result.unwrap(Rest)
      }
  }
}

/// The step for the first member of whom `wanted` is true and who has not failed.
fn first(
  team: Team,
  failed: List(Int),
  step: fn(Int, Member) -> Step,
  wanted: fn(Work) -> Bool,
) -> Result(Step, Nil) {
  list.index_map(team.members, fn(member, place) { #(place, member) })
  |> list.find(fn(found) {
    wanted({ found.1 }.work) && !list.contains(failed, found.0)
  })
  |> result.map(fn(found) { step(found.0, found.1) })
}

/// The record after a member's project was made. It counts only for a team that goes
/// on, because an end has to stop that member in any case.
///
/// ## Examples
///
/// ```gleam
/// // project_team.made(team, 0, "p-0123456789ab")
/// ```
pub fn made(team: Team, place: Int, project: String) -> Team {
  case team.stage {
    Going -> put(team, place, Working(project:))
    Ending(_) | Ended(_) -> team
  }
}

/// The record after a member's project was stopped.
///
/// ## Examples
///
/// ```gleam
/// // project_team.stopped(team, 0)
/// ```
pub fn stopped(team: Team, place: Int) -> Team {
  put(team, place, Stopped)
}

/// The record after a member's tokens were counted. Nothing changes until the last one
/// is used, and then the member is to be stopped.
///
/// ## Examples
///
/// ```gleam
/// // project_team.measured(team, 0, 2_000_001)
/// ```
pub fn measured(team: Team, place: Int, used: Int) -> Team {
  let over =
    list.drop(team.members, place)
    |> list.first
    |> result.map(fn(member) {
      case member.work {
        Working(_) -> used >= member.tokens
        Unmade | Spent | Stopped -> False
      }
    })

  // A count of somebody who is stopped already says nothing new.
  case team.stage, over {
    Going, Ok(True) -> put(team, place, Spent)
    Going, _ | Ending(_), _ | Ended(_), _ -> team
  }
}

/// Sets how far one member is and leaves the others.
fn put(team: Team, place: Int, work: Work) -> Team {
  Team(
    ..team,
    members: list.index_map(team.members, fn(member, at) {
      case at == place {
        True -> Member(..member, work:)
        False -> member
      }
    }),
  )
}

/// The record after somebody said that the team is over.
///
/// ## Examples
///
/// ```gleam
/// // project_team.told(team).stage == project_team.Ending(project_team.ToldTo)
/// ```
pub fn told(team: Team) -> Team {
  case team.stage {
    Going -> Team(..team, stage: Ending(ToldTo))
    Ending(_) | Ended(_) -> team
  }
}

/// The members whose tokens are to be counted: those that work in a team that goes on.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.working(project_team.never_had("p-1", "room", "ab")) == []
/// ```
pub fn working(team: Team) -> List(#(Int, Member)) {
  use <- bool.guard(team.stage != Going, [])
  list.index_map(team.members, fn(member, place) { #(place, member) })
  |> list.filter(fn(found) {
    case { found.1 }.work {
      Working(_) -> True
      Unmade | Spent | Stopped -> False
    }
  })
}

// --- a member's project ------------------------------------------------------

/// What the name of a member's checkout begins with. A ticket's begins with `t-`, so
/// the two never meet in the directory they share.
const checkout = "team-"

/// The name of a member's checkout, among those of its proposer's project.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.checkout_name("ab", 0) == "team-ab-0"
/// ```
pub fn checkout_name(id: String, place: Int) -> String {
  checkout <> id <> "-" <> int.to_string(place)
}

/// Whose checkout a workspace is: the team's id and the member's place in it, or
/// nothing for a workspace of any other kind. The path alone says it, so a member's
/// project whose record can't be read is still known to be one and is not started.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.standing("/work/repo") == option.None
/// ```
pub fn standing(workspace: String) -> Option(#(String, Int)) {
  let read = {
    use name <- result.try(list.last(string.split(workspace, "/")))

    // Most folders are not a member's.
    use Nil <- result.try(case string.starts_with(name, checkout) {
      True -> Ok(Nil)
      False -> Error(Nil)
    })

    let rest = string.drop_start(name, string.length(checkout))

    // An owner's own folder may begin in the same way, and then goes on otherwise.
    case string.split(rest, "-") {
      [id, place] ->
        case is_digest(id), int.parse(place) {
          Ok(Nil), Ok(place) if place >= 0 -> Ok(#(id, place))
          _, _ -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  }
  option.from_result(read)
}

/// Whether a member's project may run now. The words are for a person who tried to
/// start it.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.may_run(project_team.never_had("p-1", "room", "ab"), 0, 0)
///   == Error("its team is over, and nothing starts it again")
/// ```
pub fn may_run(team: Team, place: Int, now_ms: Int) -> Result(Nil, String) {
  let work =
    list.drop(team.members, place)
    |> list.first
    |> result.map(fn(member) { member.work })

  // The clock is asked as well, because the record may not have been looked at since the
  // time ran out.
  case team.stage, work {
    Going, Ok(Unmade) | Going, Ok(Working(_)) ->
      case team.until_ms > now_ms {
        True -> Ok(Nil)
        False -> Error(over)
      }
    Going, Ok(Spent) | Going, Ok(Stopped) ->
      Error("it has used the tokens its owner gave it")
    Going, Error(Nil) -> Error("its team has nobody in that place")
    Ending(_), _ | Ended(_), _ -> Error(over)
  }
}

const over = "its team is over, and nothing starts it again"

/// The sources of a member's project: one relay, made from its proposer's, with that
/// one's rules. The owner's table is read each time, so what the owner takes away from
/// the proposer the members lose too. A relay that is gone, or that may bring no teams
/// any more, leaves a member that hears nobody.
///
/// `workspace` is the member's, which binds the relay to it.
///
/// It has no GitHub source. The proposer's project has that, and a member with one of
/// its own would do each piece of work there a second time.
///
/// ## Examples
///
/// ```gleam
/// // project_team.sources_for(sources, team, 0, "/state/…/team-ab-0").github == option.None
/// ```
pub fn sources_for(
  sources: Sources,
  team: Team,
  place: Int,
  workspace: String,
) -> Sources {
  let found = {
    use relay <- result.try(
      list.find(sources.relays, fn(relay) {
        relay.name == team.source && relay.team_size > 0
      }),
    )
    use member <- result.map(list.first(list.drop(team.members, place)))
    Relay(..relay_for(relay, team, place, member), workspace:)
  }

  // A rule is for a source by its name, so it follows the relay to the new one. One
  // that is `limited` doesn't, or each member would have a day of its own to spend.
  case found {
    Error(Nil) -> Sources(..sources, github: None, relays: [], rules: [])
    Ok(relay) ->
      Sources(
        ..sources,
        github: None,
        relays: [relay],
        rules: list.filter(sources.rules, fn(rule) {
            rule.source == team.source && rule.mode != model.Limited
          })
          |> list.map(fn(rule) {
            project_sources.Rule(..rule, source: relay.name)
          }),
      )
  }
}

/// A member's relay. Its name is one that no other project of the daemon has: the ids of
/// tickets and of the branches they are pushed to are grown from it, and two members who
/// hear the same message would push to one branch.
fn relay_for(relay: Relay, team: Team, place: Int, member: Member) -> Relay {
  let others =
    list.map(team.members, fn(other) { other.name })
    |> list.filter(fn(name) { name != member.name })

  Relay(
    ..relay,
    name: relay_name(team.id, place),
    account: member.name,
    bots: list.unique([team.proposer, ..list.append(others, relay.bots)]),
    starts: member_starts(relay.starts),
    team_size: 0,
  )
}

/// What a member may start. It hears its proposer and its teammates all day, so
/// `open` would let each member's message lead to the next one's thread.
fn member_starts(
  starts: project_sources.RelayStarts,
) -> project_sources.RelayStarts {
  case starts {
    project_sources.StartsOpen -> project_sources.StartsGo
    project_sources.StartsGo
    | project_sources.StartsWait
    | project_sources.StartsNothing -> starts
  }
}

/// The name of a member's relay.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.relay_name("0123456789abcdef", 2) == "team-0123456789ab-2"
/// ```
pub fn relay_name(id: String, place: Int) -> String {
  "team-" <> string.slice(id, 0, 12) <> "-" <> int.to_string(place)
}

/// What a member's project is told first, as its owner's word. The owner signed the job
/// and the names. Nothing else in it is anybody's but the daemon's.
///
/// ## Examples
///
/// ```gleam
/// // project_team.first_words(team, member, relay)
/// ```
pub fn first_words(team: Team, place: Int, member: Member) -> String {
  let others =
    list.map(team.members, fn(other) { other.name })
    |> list.filter(fn(name) { name != member.name })

  // A list of nobody would read as a mistake.
  let company = case others {
    [] -> "You are the only one in it."
    _ -> "The others in it are " <> string.join(others, ", ") <> "."
  }

  "You are `"
  <> member.name
  <> "`, one of a team that `"
  <> team.proposer
  <> "` asked for and your owner signed. "
  <> company
  <> " The team is over at a set time, or when somebody ends it, and nothing of yours "
  <> "goes on after that. So push or hand over what you have as you go. When you are "
  <> "done, or can't go on, tell `"
  <> team.proposer
  <> "` with `start` at the source `"
  <> relay_name(team.id, place)
  <> "`.\n\nYour job, as your owner signed it:\n\n"
  <> member.job
}

/// The id of the message with a member's job. It is the same each time, so a daemon that
/// dies before it knows that the message arrived sends it again to no effect.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.job_id("0123456789abcdef", 1) == "team-0123456789ab-1"
/// ```
pub fn job_id(id: String, place: Int) -> String {
  relay_name(id, place)
}

// --- the file ----------------------------------------------------------------

/// A team as its file holds it.
///
/// ## Examples
///
/// ```gleam
/// // json.parse(project_team.encode(team), project_team.decoder()) == Ok(team)
/// ```
pub fn encode(team: Team) -> String {
  // Only an end has a reason.
  let why = case team.stage {
    Going -> None
    Ending(why:) | Ended(why:) -> Some(why)
  }

  wire.object([
    #("v", wire.int(1)),
    #("id", wire.string(team.id)),
    #("project", wire.string(team.project)),
    #("source", wire.string(team.source)),
    #("team", wire.string(team.team)),
    #("proposer", wire.string(team.proposer)),
    #("until_ms", wire.int(team.until_ms)),
    #("stage", wire.string(stage_word(team.stage))),
    #("why", wire.nullable(why, fn(why) { wire.string(why_word(why)) })),
    #("members", wire.array(team.members, member_json)),
  ])
  |> wire.to_string
}

/// Whether a team goes on, as the file and the control commands say it.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.stage_word(project_team.Going) == "going"
/// ```
pub fn stage_word(stage: Stage) -> String {
  case stage {
    Going -> "going"
    Ending(_) -> "ending"
    Ended(_) -> "ended"
  }
}

/// One member of the file. Its project is there only beside the word that has one.
fn member_json(member: Member) -> wire.Json {
  let #(work, project) = work_words(member.work)
  wire.object([
    #("name", wire.string(member.name)),
    #("job", wire.string(member.job)),
    #("tokens", wire.int(member.tokens)),
    #("work", wire.string(work)),
    #("project", wire.nullable(project, wire.string)),
  ])
}

/// How far a member is, as the file and the control commands say it, and its project.
///
/// ## Examples
///
/// ```gleam
/// assert project_team.work_words(project_team.Spent) == #("spent", option.None)
/// ```
pub fn work_words(work: Work) -> #(String, Option(String)) {
  case work {
    Unmade -> #("unmade", None)
    Working(project:) -> #("working", Some(project))
    Spent -> #("spent", None)
    Stopped -> #("stopped", None)
  }
}

fn why_word(why: Why) -> String {
  case why {
    TimeRanOut -> "time"
    ToldTo -> "told"
  }
}

/// Reads a team's file. Every field has to be there, because a guess at any of them
/// could start somebody who is to be stopped.
///
/// ## Examples
///
/// ```gleam
/// // json.parse(text, project_team.decoder())
/// ```
pub fn decoder() -> Decoder(Team) {
  use version <- decode.field("v", decode.int)
  use id <- decode.field("id", decode.string)
  use project <- decode.field("project", decode.string)
  use source <- decode.field("source", decode.string)
  use team <- decode.field("team", decode.string)
  use proposer <- decode.field("proposer", decode.string)
  use until_ms <- decode.field("until_ms", decode.int)
  use stage <- decode.field("stage", decode.string)
  use why <- decode.field("why", decode.optional(why_decoder()))
  use members <- decode.field("members", decode.list(member_decoder()))
  let read = fn(stage) {
    Team(id:, project:, source:, team:, proposer:, until_ms:, stage:, members:)
  }

  // A file of a later build may mean something else by the same words.
  case version, stage, why {
    1, "going", None -> decode.success(read(Going))
    1, "ending", Some(why) -> decode.success(read(Ending(why:)))
    1, "ended", Some(why) -> decode.success(read(Ended(why:)))
    _, _, _ -> decode.failure(read(Ended(ToldTo)), "a team of version 1")
  }
}

/// The two reasons, and no other word for them.
fn why_decoder() -> Decoder(Why) {
  use word <- decode.then(decode.string)

  // Another word is of a later build.
  case word {
    "time" -> decode.success(TimeRanOut)
    "told" -> decode.success(ToldTo)
    _ -> decode.failure(ToldTo, "why a team is over")
  }
}

/// Reads what `member_json` wrote.
fn member_decoder() -> Decoder(Member) {
  use name <- decode.field("name", decode.string)
  use job <- decode.field("job", decode.string)
  use tokens <- decode.field("tokens", decode.int)
  use work <- decode.field("work", decode.string)
  use project <- decode.field("project", decode.optional(decode.string))
  let read = fn(work) { Member(name:, job:, tokens:, work:) }

  // A project goes with the one word that has one.
  case work, project {
    "unmade", None -> decode.success(read(Unmade))
    "working", Some(project) -> decode.success(read(Working(project:)))
    "spent", None -> decode.success(read(Spent))
    "stopped", None -> decode.success(read(Stopped))
    _, _ -> decode.failure(read(Stopped), "how far a member is")
  }
}
