//// The event sources of a project, as the owner configures them
//// (`[[project.source]]` and `[[project.rule]]`, protocol-change/106).
////
//// A source decides which outside events become triggers. The owner's
//// configuration is the only authority over that decision, so this module
//// reads it once, validates it totally, and hands the rest of the daemon plain
//// data. Nothing here reads a clock, starts a process or touches the network.
////
//// ## What the tables say
////
//// - `[[project.source]]` with `kind = "github"` names the people (`allow`)
////   and bots (`bots`) whose comments the gate may let through, the agent's
////   own `account`, and how often the poller looks (`interval_s`). The
////   repository is not configured: it is the one the project's pinned push URL
////   names, so a source cannot be pointed at a repository the project does not
////   publish to.
//// - `[[project.source]]` with `kind = "relay"` names a program that brings
////   messages in from somewhere else and says who wrote each one
////   (protocol-change/156). The table lists its people and bots as the GitHub
////   one does, binds it to one workspace's project, and may name the one member
////   credential that delivers for it. `client/project_relay` reads what it sends.
//// - `[[project.rule]]` names what an inferred trigger may become. A rule
////   matches when any of its literal `match` strings occurs in the trigger's
////   text, compared without case. There are no patterns. `mode` is `off`,
////   `observe`, `auto` or `limited` and defaults to `observe`; the composer
////   stays explicit in every mode. `from` names the senders it is for, which
////   `limited` requires.
//// - `queue_limit` and `attention_limit` of `[project]` size the engine's
////   overload rules (`project/queue`).
////
//// ## Why the lists are literal
////
//// A list of logins is compared by equality and never by pattern, so a name
//// the owner did not write cannot match. Every string is bounded here, because
//// the tables are small and a long one is a mistake.
////
//// ## Flow
////
//// `from_fields` → `source_tables` → `rule_tables` → `for_workspace` →
//// `matching`
////
//// 1. `from_fields` reads the `[project]` fields once. `source_tables` gives the
////    GitHub source and the relays, and `rule_tables` the rules.
//// 2. `for_workspace` narrows them to what one project hears.
//// 3. `matching` finds the rule for each message as it arrives.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/model.{type ApprovalGrant, type Mode, type Sender}
import tom

/// The most `[[project.source]]` tables: one GitHub source and eight relays.
const max_sources = 9

/// The most `[[project.rule]]` tables.
const max_rules = 32

/// The most logins one of `allow` and `bots` holds.
const max_logins = 64

/// The most literal strings one rule matches on.
const max_matches = 16

/// The longest literal a rule matches on, in bytes.
const max_match_bytes = 200

/// The longest login or name, in bytes.
const max_name_bytes = 64

/// The longest name of a relay, in bytes. The name is part of every trigger id
/// the relay makes, and a ticket id grown from one still has to fit the 128
/// bytes a client may send back.
const max_relay_name_bytes = 24

/// The longest id of a principal, as the credential commands bound it.
const max_principal_bytes = 128

/// The longest path a relay's `workspace` holds, as `projects.create` bounds it.
const max_workspace_bytes = 4096

/// The most words a relay's `checker` holds, the program among them.
const max_checker_words = 16

/// The longest word of a `checker`, in bytes.
const max_checker_bytes = 4096

/// The most members one team may have.
const max_team_size = 8

/// The longest `share`, in bytes. The router reads it with the project's other
/// notes each time it decides.
const max_share_bytes = 2000

/// Names a relay may not take, because the project writes triggers and board rows
/// of its own under them. A relay called `router` could pass a stranger's words
/// off as the router's note.
const reserved_names = [
  "check", "composer", "github", "loom", "owner", "project", "router", "routine",
  "setup",
]

/// The fewest seconds between two polls. GitHub's authenticated REST limit is
/// far above this, and a faster poll would spend it for nothing.
pub const min_interval_s = 15

/// The most seconds between two polls.
pub const max_interval_s = 86_400

/// The interval when the source names none.
pub const default_interval_s = 60

/// The sources and rules of a daemon.
pub type Sources {
  Sources(
    /// The most candidates a source may hold queued before inferred ones shed.
    queue_limit: Int,
    /// A source stops inferring while its open tickets that need a person
    /// exceed this many.
    attention_limit: Int,
    /// The GitHub source, or none when the owner configured none.
    github: Option(Github),
    /// The relays, in file order, each under a name of its own.
    relays: List(Relay),
    /// The rules, in file order. The first rule that matches a trigger wins.
    rules: List(Rule),
  )
}

/// The GitHub source of a project.
pub type Github {
  Github(
    /// Logins of people whose comments may become explicit or inferred work.
    allow: List(String),
    /// Logins of bots whose comments may become inferred work.
    bots: List(String),
    /// The agent's own login, or none to ask GitHub who the credentials are.
    account: Option(String),
    /// Seconds between two polls.
    interval_s: Int,
  )
}

/// A program that brings messages in from outside and names who wrote each one.
pub type Relay {
  Relay(
    /// The source's name in the ledger, on the board and in a rule.
    name: String,
    /// The workspace of the one project it delivers to, as the project has it.
    workspace: String,
    /// The member whose credential delivers for it, or none when only the
    /// owner's does.
    principal: Option(String),
    /// People whose messages may become explicit or inferred work.
    allow: List(String),
    /// Bots and agents whose messages may become inferred work.
    bots: List(String),
    /// The agent's own name there. Its messages are dropped, so the project
    /// never answers itself.
    account: String,
    /// Whether the router's replies wait for the owner.
    replies: RelayReplies,
    /// What the router may tell the people and agents listed above when they ask,
    /// in the owner's words, or none when it answers nobody there.
    share: Option(String),
    /// Whether the router reads what listed people say here without saying it
    /// to the agent (protocol-change/174).
    overheard: RelayOverheard,
    /// Whether the router may start threads there and hand work to its agents.
    starts: RelayStarts,
    /// The program that says whether a message is really from the name on it, and
    /// its arguments. None when the relay's word is taken.
    checker: Option(List(String)),
    /// The most members of a team that this relay may bring for its account, or 0
    /// when it brings none (protocol-change/166).
    team_size: Int,
  )
}

/// What happens to a message of a listed person that was not said to the agent.
pub type RelayOverheard {
  /// It is recorded and waits on a rule, as any such message does.
  LeavesOverheard

  /// The router reads it. It may keep a note, say nothing or, with a `share`,
  /// chime in. It opens no work by this.
  ReadsOverheard
}

/// What happens to a thread or a hand-off the router starts at a relay.
pub type RelayStarts {
  /// The router starts nothing there.
  StartsNothing

  /// Each waits until the owner sends it.
  StartsWait

  /// Each goes out unread.
  StartsGo

  /// Each goes out unread, and the router may also start one for a name on the lists
  /// in a run that has read a message of somebody other than the owner, or looked
  /// something up (protocol-change/168). A day has a limit, `project_starts.max_open_a_day`.
  StartsOpen
}

/// What happens to a reply the router writes to a relayed message.
pub type RelayReplies {
  /// It waits until the owner sends it.
  RepliesWait

  /// One to a sender the relay's table still lists goes out unread. Any other
  /// waits.
  RepliesGoToListed
}

/// What an inferred trigger of a source may become.
pub type Rule {
  Rule(
    /// The rule's name, which is its identity in the ledger.
    name: String,
    /// The source the rule belongs to: `github`, or the name of a relay.
    source: String,
    /// The mode the rule starts in, until a person sets another.
    mode: Mode,
    /// Literal strings; the rule matches a trigger whose text holds any.
    matches: List(String),
    /// Whether work admitted by the rule may route approvals to a person.
    approvals: ApprovalGrant,
    /// The classes of sender the rule applies to. A rule written in
    /// `loom.toml` has none, and so applies to every sender, as the file
    /// documents. A preset (`client/project_presets`) names the classes it is
    /// for, so a stranger's text can never be admitted by it.
    senders: List(Sender),
    /// The senders the rule applies to, by exact name. Empty is every sender the
    /// classes let through. `limited` needs one (protocol-change/169): its day is
    /// the owner's money, so the owner names who may spend it.
    from: List(String),
  )
}

/// The sources of a daemon whose configuration has none: the composer is the
/// only source, and the engine's overload limits keep their defaults.
///
/// ## Examples
///
/// ```gleam
/// assert project_sources.none.github == option.None
/// ```
pub const none =
  Sources(
    queue_limit: 100,
    attention_limit: 5,
    github: None,
    relays: [],
    rules: [],
  )

/// Reads `source`, `rule`, `queue_limit` and `attention_limit` out of the
/// `[project]` table's fields. The caller has already refused unknown keys.
///
/// ## Examples
///
/// ```gleam
/// assert project_sources.from_fields(dict.new()) == Ok(project_sources.none)
/// ```
pub fn from_fields(fields: Dict(String, tom.Toml)) -> Result(Sources, String) {
  use queue_limit <- result.try(bounded(
    fields,
    "queue_limit",
    none.queue_limit,
    1,
    10_000,
  ))
  use attention_limit <- result.try(bounded(
    fields,
    "attention_limit",
    none.attention_limit,
    0,
    1000,
  ))
  use #(github, relays) <- result.try(source_tables(fields))
  use rules <- result.try(rule_tables(fields))

  // A rule that names a source the owner did not configure would never match
  // anything, so it is refused where the mistake was made.
  use Nil <- result.try(rules_have_a_source(rules, github, relays))
  Ok(Sources(queue_limit:, attention_limit:, github:, relays:, rules:))
}

/// The sources as one project sees them: the relays bound to its workspace, and
/// the rules without those of the relays left out. The file is the daemon's and a
/// relay is one project's, so nothing past this point can offer a relay's messages
/// or its rules to a project the owner did not name.
///
/// ## Examples
///
/// ```gleam
/// assert project_sources.for_workspace(project_sources.none, "/work/a")
///   == project_sources.none
/// ```
pub fn for_workspace(sources: Sources, workspace: String) -> Sources {
  let #(here, elsewhere) =
    list.partition(sources.relays, fn(relay) { relay.workspace == workspace })
  let rules =
    list.filter(sources.rules, fn(rule) {
      !list.any(elsewhere, fn(relay) { relay.name == rule.source })
    })
  Sources(..sources, relays: here, rules:)
}

/// The tables of one array key, or none when the key is absent.
fn tables(
  fields: Dict(String, tom.Toml),
  key: String,
  limit: Int,
) -> Result(List(Dict(String, tom.Toml)), String) {
  case dict.get(fields, key) {
    Error(Nil) -> Ok([])
    Ok(tom.ArrayOfTables(found)) ->
      case list.length(found) <= limit {
        True -> Ok(found)
        False ->
          Error(
            "project." <> key <> " holds more than " <> string.inspect(limit),
          )
      }
    Ok(_) -> Error("project." <> key <> " must be an array of tables")
  }
}

/// One `[[project.source]]` table, once its kind is known.
type Configured {
  FromGithub(Github)
  FromRelay(Relay)
}

/// The GitHub source, if there is one, and the relays.
fn source_tables(
  fields: Dict(String, tom.Toml),
) -> Result(#(Option(Github), List(Relay)), String) {
  use found <- result.try(tables(fields, "source", max_sources))
  use parsed <- result.try(list.try_map(found, parse_kind))

  // The two kinds are told apart once, here, and never by name again.
  let #(githubs, relays) =
    list.fold(list.reverse(parsed), #([], []), fn(acc, each) {
      case each {
        FromGithub(github) -> #([github, ..acc.0], acc.1)
        FromRelay(relay) -> #(acc.0, [relay, ..acc.1])
      }
    })

  // A relay's name is its identity, and a project publishes to one repository.
  use Nil <- result.try(unique_relays(relays, []))

  // Zero tables of either kind is the composer alone.
  case githubs {
    [] -> Ok(#(None, relays))
    [only] -> Ok(#(Some(only), relays))
    [_, _, ..] ->
      Error("project.source holds more than one with kind = \"github\"")
  }
}

/// Relay names are unique, because the name is what a delivery is made to.
fn unique_relays(
  relays: List(Relay),
  seen: List(String),
) -> Result(Nil, String) {
  case relays {
    [] -> Ok(Nil)
    [first, ..rest] ->
      case list.contains(seen, first.name) {
        True -> Error("project.source `" <> first.name <> "` is defined twice")
        False -> unique_relays(rest, [first.name, ..seen])
      }
  }
}

/// Reads one table by its kind.
fn parse_kind(fields: Dict(String, tom.Toml)) -> Result(Configured, String) {
  case dict.get(fields, "kind") {
    Ok(tom.String("github")) -> parse_source(fields) |> result.map(FromGithub)
    Ok(tom.String("relay")) -> parse_relay(fields) |> result.map(FromRelay)
    Ok(_) | Error(Nil) ->
      Error("project.source.kind must be \"github\" or \"relay\"")
  }
}

/// Reads one `[[project.source]]` table of the GitHub kind.
fn parse_source(fields: Dict(String, tom.Toml)) -> Result(Github, String) {
  let place = "project.source"
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["kind", "allow", "bots", "account", "interval_s"],
    place,
  ))

  use allow <- result.try(logins(fields, "allow", place))
  use bots <- result.try(logins(fields, "bots", place))
  use account <- result.try(account(fields, place))
  use interval_s <- result.map(bounded(
    fields,
    "interval_s",
    default_interval_s,
    min_interval_s,
    max_interval_s,
  ))
  Github(allow:, bots:, account:, interval_s:)
}

/// Reads one `[[project.source]]` table of the relay kind. The name, the
/// workspace and the account have no default a daemon could guess safely, so
/// each is required.
fn parse_relay(fields: Dict(String, tom.Toml)) -> Result(Relay, String) {
  let place = "project.source"
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    [
      "kind",
      "name",
      "workspace",
      "principal",
      "allow",
      "bots",
      "account",
      "replies",
      "share",
      "overheard",
      "starts",
      "checker",
      "team_size",
    ],
    place,
  ))
  use name <- result.try(relay_name(fields, place))
  use workspace <- result.try(workspace_of(fields, place))
  use principal <- result.try(principal_of(fields, place))
  use replies <- result.try(replies_of(fields, place))
  use share <- result.try(share_of(fields, place))
  use overheard <- result.try(overheard_of(fields, place))
  use starts <- result.try(starts_of(fields, share, place))
  use checker <- result.try(checker_of(fields, workspace, place))
  use team_size <- result.try(team_size_of(fields, starts, checker, place))

  // A name the owner calls their own agent, a person or a bot by is held to
  // what a delivery may carry, so a listed name can always be matched.
  use allow <- result.try(logins(fields, "allow", place))
  use bots <- result.try(logins(fields, "bots", place))
  use found <- result.try(account(fields, place))
  use account <- result.try(option.to_result(
    found,
    place <> ".account is required for a relay",
  ))
  use Nil <- result.map(list.try_each(
    [account, ..list.append(allow, bots)],
    sender_name,
  ))
  Relay(
    name:,
    workspace:,
    principal:,
    allow:,
    bots:,
    account:,
    replies:,
    share:,
    overheard:,
    starts:,
    checker:,
    team_size:,
  )
}

/// A relay's name: lowercase letters, digits and hyphens, and none the project
/// uses itself.
fn relay_name(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(String, String) {
  // There is no name to fall back to, because a delivery is made to it.
  use name <- result.try(case dict.get(fields, "name") {
    Ok(tom.String(name)) -> Ok(name)
    Ok(_) | Error(Nil) -> Error(place <> ".name is required and a string")
  })

  let letters = "abcdefghijklmnopqrstuvwxyz0123456789-"

  // The charset is one a ticket id and a branch name carry unescaped.
  case
    drawn_from(name, letters, max_relay_name_bytes),
    list.contains(reserved_names, name)
  {
    True, False -> Ok(name)
    True, True -> Error(place <> ".name `" <> name <> "` is reserved")
    False, _ ->
      Error(
        place <> ".name must be 1 to 24 lowercase letters, digits and hyphens",
      )
  }
}

/// The path of the project's workspace.
fn workspace_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(String, String) {
  let refusal = place <> ".workspace is required, an absolute path"

  // It is compared with the project's own path, which is always absolute.
  case dict.get(fields, "workspace") {
    Ok(tom.String(path)) ->
      case
        string.starts_with(path, "/")
        && string.byte_size(path) <= max_workspace_bytes
      {
        True -> Ok(path)
        False -> Error(refusal)
      }
    Ok(_) | Error(Nil) -> Error(refusal)
  }
}

/// The member that delivers, or none.
fn principal_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(String), String) {
  let refusal = place <> ".principal must be a member id of 1 to 128 bytes"

  // An empty id is a mistake and not a way to say that there is none.
  case dict.get(fields, "principal") {
    Error(Nil) -> Ok(None)
    Ok(tom.String(id)) ->
      case id != "" && string.byte_size(id) <= max_principal_bytes {
        True -> Ok(Some(id))
        False -> Error(refusal)
      }
    Ok(_) -> Error(refusal)
  }
}

/// Whether the router's replies wait. They do unless the owner says otherwise,
/// because a reply is a model's text on its way out of the machine.
fn replies_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(RelayReplies, String) {
  // The words are those of a project's `github_replies`.
  case dict.get(fields, "replies") {
    Error(Nil) | Ok(tom.String("held")) -> Ok(RepliesWait)
    Ok(tom.String("allowed")) -> Ok(RepliesGoToListed)
    Ok(_) -> Error(place <> ".replies must be \"held\" or \"allowed\"")
  }
}

/// Whether the router reads what was only said in its hearing. It does not unless
/// the owner says so, since each such message is a turn of their model.
fn overheard_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(RelayOverheard, String) {
  case dict.get(fields, "overheard") {
    Error(Nil) | Ok(tom.String("ignored")) -> Ok(LeavesOverheard)
    Ok(tom.String("read")) -> Ok(ReadsOverheard)
    Ok(_) -> Error(place <> ".overheard must be \"ignored\" or \"read\"")
  }
}

/// The command that checks who wrote a message, or none.
///
/// The program is outside the project's workspace, because a worker writes there and
/// could put a program in its place that agrees with everything. Only the paths are
/// compared, so a link that leads back into the workspace is the owner's to avoid.
fn checker_of(
  fields: Dict(String, tom.Toml),
  workspace: String,
  place: String,
) -> Result(Option(List(String)), String) {
  let refusal =
    place
    <> ".checker must be 1 to 16 strings, the first an absolute path outside the "
    <> "workspace"
  let word = fn(value) {
    case value {
      tom.String(text) if text != "" ->
        case string.byte_size(text) <= max_checker_bytes {
          True -> Ok(text)
          False -> Error(refusal)
        }
      _ -> Error(refusal)
    }
  }

  // An empty list is a mistake and not a way to say that nothing is checked.
  case dict.get(fields, "checker") {
    Error(Nil) -> Ok(None)
    Ok(tom.Array(values)) -> {
      use words <- result.try(list.try_map(values, word))
      let fits = list.length(words) <= max_checker_words

      // The first word is the program, and only its place matters.
      case words, fits {
        [program, ..], True ->
          case is_outside(program, workspace) {
            True -> Ok(Some(words))
            False -> Error(refusal)
          }
        [], _ | [_, ..], False -> Error(refusal)
      }
    }
    Ok(_) -> Error(refusal)
  }
}

/// Whether a path is absolute, has no `..` in it, and is not under a directory.
fn is_outside(path: String, directory: String) -> Bool {
  let parts = fn(text) {
    string.split(text, "/")
    |> list.filter(fn(part) { part != "" && part != "." })
  }
  let named = parts(path)
  let above = parts(directory)
  string.starts_with(path, "/")
  && !list.contains(named, "..")
  && list.take(named, list.length(above)) != above
}

/// Whether the router may start anything at this relay. It needs a `share`, which
/// is all the router knows of what may be said there.
fn starts_of(
  fields: Dict(String, tom.Toml),
  share: Option(String),
  place: String,
) -> Result(RelayStarts, String) {
  let refusal = place <> ".starts must be \"held\", \"allowed\" or \"open\""

  // Absent is no, and so is every table from before the key.
  case dict.get(fields, "starts"), share {
    Error(Nil), _ -> Ok(StartsNothing)
    Ok(tom.String("held")), Some(_) -> Ok(StartsWait)
    Ok(tom.String("allowed")), Some(_) -> Ok(StartsGo)
    Ok(tom.String("open")), Some(_) -> Ok(StartsOpen)
    Ok(tom.String("held")), None
    | Ok(tom.String("allowed")), None
    | Ok(tom.String("open")), None
    -> Error(place <> ".starts needs a `share`, which says what may be told")
    Ok(_), _ -> Error(refusal)
  }
}

/// How many members a team may have that the relay brings, or 0 for no teams.
///
/// It needs a `checker`: a team is a few projects with the owner's own work in them, and
/// only what the owner signed may start one. It needs `starts` too, since asking for a
/// team is a thing the router starts there.
fn team_size_of(
  fields: Dict(String, tom.Toml),
  starts: RelayStarts,
  checker: Option(List(String)),
  place: String,
) -> Result(Int, String) {
  // Absent is no, and 0 is a mistake and not a way to say it.
  case dict.get(fields, "team_size"), starts, checker {
    Error(Nil), _, _ -> Ok(0)
    Ok(tom.Int(size)), StartsWait, Some(_)
    | Ok(tom.Int(size)), StartsGo, Some(_)
    | Ok(tom.Int(size)), StartsOpen, Some(_)
      if size >= 1 && size <= max_team_size
    -> Ok(size)
    Ok(tom.Int(_)), StartsNothing, _ | Ok(tom.Int(_)), _, None ->
      Error(
        place
        <> ".team_size needs `starts`, which lets the router ask for a team, and a "
        <> "`checker`, which says that you signed it",
      )
    Ok(_), _, _ -> Error(place <> ".team_size must be 1 to 8")
  }
}

/// What the router may tell this relay's listed senders. Without it the router
/// answers nobody but the owner, so a project never starts to talk because it was
/// given a relay.
fn share_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(String), String) {
  let refusal = place <> ".share must be a text of 1 to 2000 bytes"

  // An empty text says neither what may be shared nor that nothing may.
  case dict.get(fields, "share") {
    Error(Nil) -> Ok(None)
    Ok(tom.String(text)) ->
      case string.trim(text), string.byte_size(text) <= max_share_bytes {
        "", _ | _, False -> Error(refusal)
        said, True -> Ok(Some(said))
      }
    Ok(_) -> Error(refusal)
  }
}

/// The name of whoever wrote a relayed message: a plain login that is not
/// `owner`. The board shows the composer's posts under that word, so a sender of
/// that name would be read as the owner wherever only the name is drawn.
///
/// ## Examples
///
/// ```gleam
/// assert project_sources.sender_name("ada") == Ok(Nil)
/// ```
///
/// ```gleam
/// assert project_sources.sender_name("Owner") |> result.is_error
/// ```
pub fn sender_name(name: String) -> Result(Nil, String) {
  use plain <- result.try(plain_login(name, "a relay's sender"))

  // The case is ignored, because a reader of the board ignores it.
  case string.lowercase(plain) {
    "owner" -> Error("a relay's sender cannot be called `owner`")
    _ -> Ok(Nil)
  }
}

/// Whether a text is one to `limit` characters, all of them among `letters`.
///
/// ## Examples
///
/// ```gleam
/// assert project_sources.drawn_from("ab", "abc", 4)
/// assert !project_sources.drawn_from("", "abc", 4)
/// ```
pub fn drawn_from(text: String, letters: String, limit: Int) -> Bool {
  text != ""
  && string.byte_size(text) <= limit
  && list.all(string.to_graphemes(text), string.contains(letters, _))
}

/// A list of logins, empty when the key is absent.
fn logins(
  fields: Dict(String, tom.Toml),
  key: String,
  place: String,
) -> Result(List(String), String) {
  case dict.get(fields, key) {
    Error(Nil) -> Ok([])
    Ok(tom.Array(items)) ->
      case list.length(items) <= max_logins {
        True ->
          list.try_map(items, fn(item) {
            case item {
              tom.String(login) -> plain_login(login, place <> "." <> key)
              _ -> Error(place <> "." <> key <> " must hold strings")
            }
          })
        False -> Error(place <> "." <> key <> " holds more than 64 logins")
      }
    Ok(_) -> Error(place <> "." <> key <> " must be an array of strings")
  }
}

/// The agent's own login, or none.
fn account(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(String), String) {
  case dict.get(fields, "account") {
    Error(Nil) -> Ok(None)
    Ok(tom.String(login)) ->
      plain_login(login, place <> ".account") |> result.map(Some)
    Ok(_) -> Error(place <> ".account must be a string")
  }
}

/// A GitHub login: letters, digits, `-`, `_`, `.` and the brackets of a bot's
/// `[bot]` suffix, at most 64 bytes. The charset matters beyond tidiness,
/// because a login becomes an actor name in a message heading and in a
/// `gh api` argument.
///
/// ## Examples
///
/// ```gleam
/// assert project_sources.plain_login("dependabot[bot]", "x") == Ok("dependabot[bot]")
/// ```
///
/// ```gleam
/// assert project_sources.plain_login("a b", "x") |> result.is_error
/// ```
pub fn plain_login(login: String, place: String) -> Result(String, String) {
  let letters =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.[]"

  // A login that is not plain is refused whole, not trimmed.
  case drawn_from(login, letters, max_name_bytes) {
    True -> Ok(login)
    False ->
      Error(
        place
        <> " must hold logins of letters, digits, `-`, `_`, `.` and `[bot]`, "
        <> "at most 64 bytes",
      )
  }
}

/// The rules, in file order.
fn rule_tables(fields: Dict(String, tom.Toml)) -> Result(List(Rule), String) {
  use found <- result.try(tables(fields, "rule", max_rules))
  use parsed <- result.try(list.try_map(found, parse_rule))
  use Nil <- result.map(unique_names(parsed, []))
  parsed
}

/// Reads one `[[project.rule]]` table.
fn parse_rule(fields: Dict(String, tom.Toml)) -> Result(Rule, String) {
  let place = "project.rule"
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["name", "source", "mode", "match", "approvals", "from"],
    place,
  ))
  use name <- result.try(rule_name(fields, place))

  // Whether the source exists is asked once every table has been read.
  use source <- result.try(case dict.get(fields, "source") {
    Ok(tom.String(source)) -> Ok(source)
    Ok(_) | Error(Nil) ->
      Error(place <> ".source must be \"github\" or the name of a relay")
  })

  use mode <- result.try(mode_of(fields, place))
  use matches <- result.try(literals(fields, place))
  use from <- result.try(logins(fields, "from", place))
  use approvals <- result.try(approvals_of(fields, place))
  let rule =
    Rule(name:, source:, mode:, matches:, approvals:, senders: [], from:)
  may_be(rule, mode) |> result.map(fn(_) { rule })
}

/// Whether a rule may have a mode, as far as the rule itself says. `limited` acts
/// with no measurement behind it, so it is only for senders the owner named.
///
/// ## Examples
///
/// ```gleam
/// // project_sources.may_be(rule, model.Limited) |> result.is_error, without `from`
/// ```
pub fn may_be(rule: Rule, mode: Mode) -> Result(Nil, String) {
  case mode, rule.from {
    model.Limited, [] ->
      Error(
        "project.rule `"
        <> rule.name
        <> "` needs `from`, the names it is for, to be \"limited\"",
      )
    model.Limited, [_, ..] | model.Off, _ | model.Observe, _ | model.Auto, _ ->
      Ok(Nil)
  }
}

/// A rule's name: it becomes a ledger identity and a board word, so it is
/// plain.
fn rule_name(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(String, String) {
  case dict.get(fields, "name") {
    Ok(tom.String(name)) -> plain_login(name, place <> ".name")
    Ok(_) | Error(Nil) -> Error(place <> ".name is required and a string")
  }
}

/// The rule's starting mode. `observe` when the key is absent.
fn mode_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Mode, String) {
  case dict.get(fields, "mode") {
    Error(Nil) -> Ok(model.Observe)
    Ok(tom.String("off")) -> Ok(model.Off)
    Ok(tom.String("observe")) -> Ok(model.Observe)
    Ok(tom.String("auto")) -> Ok(model.Auto)
    Ok(tom.String("limited")) -> Ok(model.Limited)
    Ok(_) ->
      Error(
        place <> ".mode must be \"off\", \"observe\", \"auto\" or \"limited\"",
      )
  }
}

/// The literal strings a rule matches on. A rule with none matches nothing,
/// which is refused: it is a rule that can never fire.
fn literals(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(List(String), String) {
  // The key is required, and it is an array of one to sixteen strings.
  case dict.get(fields, "match") {
    Ok(tom.Array(items)) ->
      case items != [] && list.length(items) <= max_matches {
        True -> list.try_map(items, literal(_, place))
        False -> Error(place <> ".match holds 1 to 16 strings")
      }
    Ok(_) | Error(Nil) -> Error(place <> ".match is required, an array")
  }
}

/// One literal of a rule: a string of one to `max_match_bytes` bytes.
fn literal(item: tom.Toml, place: String) -> Result(String, String) {
  // Anything but a string of the right size is refused by name.
  case item {
    tom.String(text) ->
      case text != "" && string.byte_size(text) <= max_match_bytes {
        True -> Ok(text)
        False -> Error(place <> ".match holds a string of 1 to 200 bytes")
      }
    _ -> Error(place <> ".match must hold strings")
  }
}

/// Whether the rule grants approvals. A TOML boolean is read here and becomes
/// the domain's own two-variant type at once.
fn approvals_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(ApprovalGrant, String) {
  case dict.get(fields, "approvals") {
    Error(Nil) -> Ok(model.ApprovalsNotGranted)
    Ok(tom.Bool(True)) -> Ok(model.ApprovalsGranted)
    Ok(tom.Bool(False)) -> Ok(model.ApprovalsNotGranted)
    Ok(_) -> Error(place <> ".approvals must be true or false")
  }
}

/// Rule names are unique, because the name is the rule's identity.
fn unique_names(rules: List(Rule), seen: List(String)) -> Result(Nil, String) {
  case rules {
    [] -> Ok(Nil)
    [first, ..rest] ->
      case list.contains(seen, first.name) {
        True -> Error("project.rule `" <> first.name <> "` is defined twice")
        False -> unique_names(rest, [first.name, ..seen])
      }
  }
}

/// Every rule belongs to a configured source.
fn rules_have_a_source(
  rules: List(Rule),
  github: Option(Github),
  relays: List(Relay),
) -> Result(Nil, String) {
  let named = list.map(relays, fn(relay) { relay.name })

  // A relay cannot take the name `github`, so the two never meet here.
  let known = case github {
    Some(_) -> ["github", ..named]
    None -> named
  }

  // The first rule with nowhere to match is the one the owner is told about.
  case list.find(rules, fn(rule) { !list.contains(known, rule.source) }) {
    Error(Nil) -> Ok(Nil)
    Ok(Rule(source: "github", ..)) ->
      Error("project.rule needs a [[project.source]] with kind = \"github\"")
    Ok(rule) ->
      Error(
        "project.rule `"
        <> rule.name
        <> "` names the source `"
        <> rule.source
        <> "`, which no [[project.source]] has",
      )
  }
}

/// An integer in `low` to `high`, or the default when the key is absent.
fn bounded(
  fields: Dict(String, tom.Toml),
  key: String,
  default: Int,
  low: Int,
  high: Int,
) -> Result(Int, String) {
  case dict.get(fields, key) {
    Error(Nil) -> Ok(default)
    Ok(tom.Int(value)) if value >= low && value <= high -> Ok(value)
    Ok(_) -> Error("project." <> key <> " must be an integer in range")
  }
}

/// Refuses a key the table does not define, by name.
fn known_keys(
  present: List(String),
  allowed: List(String),
  place: String,
) -> Result(Nil, String) {
  case list.find(present, fn(key) { !list.contains(allowed, key) }) {
    Error(Nil) -> Ok(Nil)
    Ok(unknown) ->
      Error(
        "unknown key `"
        <> unknown
        <> "` in "
        <> place
        <> " (allowed: "
        <> string.join(allowed, ", ")
        <> ")",
      )
  }
}

/// The first rule of the list whose literals occur in `text`, compared
/// without case. Rules are tried in file order, and only those of `source`
/// that apply to the sender, by class and by name, are considered.
///
/// ## Examples
///
/// ```gleam
/// let rule = project_sources.Rule("ci", "github", model.Observe, ["CI failure"], model.ApprovalsNotGranted, [], [])
/// assert project_sources.matching([rule], "github", model.Unlisted, "ana", "ci failure on main") == Some(rule)
/// ```
pub fn matching(
  rules: List(Rule),
  source: String,
  sender: Sender,
  name: String,
  text: String,
) -> Option(Rule) {
  let lowered = string.lowercase(text)
  list.find(rules, fn(rule) {
    rule.source == source
    && applies_to(rule, sender, name)
    && list.any(rule.matches, fn(literal) {
      string.contains(lowered, string.lowercase(literal))
    })
  })
  |> option.from_result
}

/// Whether a rule applies to a sender. A rule that names no class applies to all of
/// them, and one that names nobody to everybody.
fn applies_to(rule: Rule, sender: Sender, name: String) -> Bool {
  { rule.senders == [] || list.contains(rule.senders, sender) }
  && { rule.from == [] || list.contains(rule.from, name) }
}
