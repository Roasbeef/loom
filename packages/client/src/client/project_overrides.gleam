//// A project's own settings: the values that take precedence over the
//// `[project]` table for one project (protocol-change/106, "Settings held per
//// project").
////
//// The table in `loom.toml` is the daemon's default for every project. A
//// project that needs another `check` or `setup` holds its own, in its ledger,
//// and the effective value of a key is the project's own, else the table's,
//// else the built-in default. Ten keys can be held this way: `check`,
//// `setup`, `publish`, `max_workers` and `protected_paths`, and three that
//// switch the project's GitHub source on or off (`github`), name whose
//// comments may start work (`github_allow`) and turn rule presets on
//// (`presets`, see `client/project_presets`), and one that says whether a reply
//// to somebody on that list waits for the owner (`github_replies`), and one that says
//// where workers run (`workers_on`, see `client/project_place`). `token_ceiling`, the overload
//// limits, a source's `bots`, `account` and `interval_s`, and rules written in
//// `loom.toml` stay daemon-wide, because nothing about one project changes
//// what they bound.
////
//// This module is pure. It owns the shape of an override, the precedence rule
//// and the question "where did this value come from", and it checks a value
//// with the same functions that check the file (`project_settings`), so a
//// value is refused for the same reason and in the same words in both places.
//// The actor that holds the overrides, and the ledger record that makes them
//// durable, are in `client/daemon/project_host`.
////
//// ## Flow
////
//// `parse` → `with` → `effective` → `source_of`

import client/project_place.{type Place}
import client/project_presets
import client/project_settings.{type PublishMode, type Settings}
import client/project_sources.{type Sources, Github}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Whether the project reads a GitHub source.
pub type SourceSwitch {
  /// The project polls the repository its pinned URL names.
  SourceOn

  /// The project reads no source. The composer is the only way work starts.
  SourceOff
}

/// What happens to a reply the router writes to a GitHub thread.
pub type ReplyMode {
  /// Every one waits for the owner to read and send it.
  HoldEvery

  /// One that answers somebody on the allow list goes out by itself, while the
  /// project publishes. Any other waits.
  SendToAllowed
}

/// One of the ten keys a project can hold for itself.
pub type Key {
  /// The command run against a worker's head.
  CheckKey

  /// The command that makes the project's template.
  SetupKey

  /// Whether the host may push and open pull requests.
  PublishKey

  /// General worker slots.
  MaxWorkersKey

  /// The paths whose change keeps the check from running.
  ProtectedPathsKey

  /// Whether the GitHub source is on.
  GithubKey

  /// The logins whose comments may start or steer work.
  AllowKey

  /// The rule presets that are on.
  PresetsKey

  /// Whether a reply to somebody on the allow list waits for the owner.
  RepliesKey

  /// Which machine the project's workers run on.
  PlaceKey
}

/// Every key, in the order a client lists them.
pub const keys = [
  CheckKey,
  SetupKey,
  PublishKey,
  MaxWorkersKey,
  ProtectedPathsKey,
  GithubKey,
  AllowKey,
  PresetsKey,
  RepliesKey,
  PlaceKey,
]

/// A checked value for one key. It can only be built by `parse`, which applies
/// the same rules as the file.
pub type Override {
  /// The project's own check command.
  CheckIs(command: String)

  /// The project's own setup command.
  SetupIs(command: String)

  /// The project's own publish mode.
  PublishIs(mode: PublishMode)

  /// The project's own number of general worker slots.
  MaxWorkersIs(count: Int)

  /// The project's own protected path patterns.
  ProtectedPathsAre(patterns: List(String))

  /// The project's own switch for its GitHub source.
  GithubIs(switch: SourceSwitch)

  /// The project's own allow list.
  AllowIs(logins: List(String))

  /// The presets the project has turned on, each once, in the order of
  /// `project_presets.all`.
  PresetsAre(words: List(String))

  /// What happens to a reply to somebody on the allow list.
  RepliesAre(mode: ReplyMode)

  /// Where the project's workers run.
  PlaceIs(place: Place)
}

/// The values a project holds for itself. A key that is `None` is inherited.
pub type Overrides {
  Overrides(
    /// The project's own check command.
    check: Option(String),
    /// The project's own setup command.
    setup: Option(String),
    /// The project's own publish mode.
    publish: Option(PublishMode),
    /// The project's own number of general worker slots.
    max_workers: Option(Int),
    /// The project's own protected path patterns.
    protected_paths: Option(List(String)),
    /// The project's own switch for its GitHub source.
    github: Option(SourceSwitch),
    /// The project's own allow list.
    allow: Option(List(String)),
    /// The presets the project has turned on.
    presets: Option(List(String)),
    /// What happens to a reply to somebody on the allow list.
    replies: Option(ReplyMode),
    /// Where the project's workers run.
    place: Option(Place),
  )
}

/// A project that holds nothing and so inherits every key.
pub const none =
  Overrides(
    check: None,
    setup: None,
    publish: None,
    max_workers: None,
    protected_paths: None,
    github: None,
    allow: None,
    presets: None,
    replies: None,
    place: None,
  )

/// The ten keys with a value each: what the file gives, or what is in force.
pub type Values {
  Values(
    /// The check command, or none.
    check: Option(String),
    /// The setup command, or none.
    setup: Option(String),
    /// Whether the host may publish.
    publish: PublishMode,
    /// General worker slots.
    max_workers: Int,
    /// The protected path patterns.
    protected_paths: List(String),
    /// Whether the GitHub source is on.
    github: SourceSwitch,
    /// The logins whose comments may start or steer work. Empty means the
    /// login the owner's `gh` is signed in as, which the poller resolves.
    allow: List(String),
    /// The rule presets that are on.
    presets: List(String),
    /// What happens to a reply to somebody on the allow list. The file has no
    /// key for it: who may be answered unread is a choice about one project.
    replies: ReplyMode,
    /// Where the project's workers run. The file has no key for it, because a
    /// workspace on an executor belongs to one repository.
    place: Place,
    /// What the file says of the sources and rules. It is the base that
    /// `sources_in_force` overlays, and no key changes it.
    sources: Sources,
  )
}

/// The ten keys of the `[project]` table, with their defaults filled in.
///
/// ## Examples
///
/// ```gleam
/// assert project_overrides.file_values(project_settings.defaults).max_workers == 4
/// ```
pub fn file_values(file: Settings) -> Values {
  Values(
    check: file.check,
    setup: file.setup,
    publish: file.publish,
    max_workers: file.max_workers,
    protected_paths: file.protected_paths,
    github: case file.sources.github {
      option.Some(_) -> SourceOn
      None -> SourceOff
    },
    allow: case file.sources.github {
      option.Some(found) -> found.allow
      None -> []
    },
    presets: [],
    replies: HoldEvery,
    place: project_place.Here,
    sources: file.sources,
  )
}

/// The sources and rules a project reads with: the file's, with the GitHub
/// source switched and its allow list replaced as the project says, and the
/// rules of the presets that are on after the file's own. A source the file
/// does not have is made with no bots, no account and the default interval.
///
/// ## Examples
///
/// ```gleam
/// let file = project_overrides.file_values(project_settings.defaults)
/// assert project_overrides.sources_in_force(file).github == option.None
/// ```
pub fn sources_in_force(values: Values) -> Sources {
  let base = values.sources

  // The source is read only when it is on, and one the file does not have is
  // made with nothing but the allow list.
  let github = case values.github {
    SourceOff -> None
    SourceOn ->
      option.Some(case base.github {
        option.Some(found) -> Github(..found, allow: values.allow)
        None ->
          Github(
            allow: values.allow,
            bots: [],
            account: None,
            interval_s: project_sources.default_interval_s,
          )
      })
  }

  project_sources.Sources(
    ..base,
    github:,
    rules: list.append(
      base.rules,
      project_presets.rules(values.presets, base.rules),
    ),
  )
}

/// Where an effective value came from.
pub type Source {
  /// The project holds the value itself.
  FromProject

  /// The `[project]` table sets it, to something other than the default.
  FromFile

  /// Nobody set it, so the built-in default applies.
  FromDefault
}

/// The word for a key, as the wire and `loom project set` spell it.
///
/// ## Examples
///
/// ```gleam
/// assert project_overrides.key_word(project_overrides.CheckKey) == "check"
/// ```
pub fn key_word(key: Key) -> String {
  case key {
    CheckKey -> "check"
    SetupKey -> "setup"
    PublishKey -> "publish"
    MaxWorkersKey -> "max_workers"
    ProtectedPathsKey -> "protected_paths"
    GithubKey -> "github"
    AllowKey -> "github_allow"
    PresetsKey -> "presets"
    RepliesKey -> "github_replies"
    PlaceKey -> "workers_on"
  }
}

/// The key a word names, or a refusal that lists the ten.
///
/// ## Examples
///
/// ```gleam
/// assert project_overrides.key_from_word("setup") == Ok(project_overrides.SetupKey)
/// ```
pub fn key_from_word(word: String) -> Result(Key, String) {
  case list.find(keys, fn(key) { key_word(key) == word }) {
    Ok(key) -> Ok(key)
    Error(Nil) ->
      Error(
        "a project holds check, setup, publish, max_workers, "
        <> "protected_paths, github, github_allow, presets, github_replies and "
        <> "workers_on, "
        <> "not `"
        <> word
        <> "`",
      )
  }
}

/// The word for a source.
///
/// ## Examples
///
/// ```gleam
/// assert project_overrides.source_word(project_overrides.FromFile) == "file"
/// ```
pub fn source_word(source: Source) -> String {
  case source {
    FromProject -> "project"
    FromFile -> "file"
    FromDefault -> "default"
  }
}

/// Checks the words a client sent for one key. A single-valued key takes one
/// word, and `protected_paths` takes any number, including none.
///
/// ## Examples
///
/// ```gleam
/// assert project_overrides.parse(project_overrides.MaxWorkersKey, ["6"])
///   == Ok(project_overrides.MaxWorkersIs(6))
/// assert result.is_error(project_overrides.parse(project_overrides.MaxWorkersKey, ["0"]))
/// ```
pub fn parse(key: Key, values: List(String)) -> Result(Override, String) {
  case key, values {
    CheckKey, [text] ->
      project_settings.command_text("check", text) |> result.map(CheckIs)
    SetupKey, [text] ->
      project_settings.command_text("setup", text) |> result.map(SetupIs)
    PublishKey, [word] ->
      project_settings.publish_word(word) |> result.map(PublishIs)
    MaxWorkersKey, [word] ->
      int.parse(word)
      |> result.replace_error("project.max_workers must be an integer in range")
      |> result.try(project_settings.worker_count)
      |> result.map(MaxWorkersIs)
    ProtectedPathsKey, patterns ->
      project_settings.path_patterns(patterns) |> result.map(ProtectedPathsAre)
    GithubKey, ["on"] -> Ok(GithubIs(SourceOn))
    GithubKey, ["off"] -> Ok(GithubIs(SourceOff))
    GithubKey, _ -> Error("project.github is on or off")
    AllowKey, logins -> allow_logins(logins) |> result.map(AllowIs)
    PresetsKey, words -> preset_words(words) |> result.map(PresetsAre)
    RepliesKey, ["held"] -> Ok(RepliesAre(HoldEvery))
    RepliesKey, ["allowed"] -> Ok(RepliesAre(SendToAllowed))
    RepliesKey, _ -> Error("project.github_replies is held or allowed")
    PlaceKey, [word] -> project_place.parse(word) |> result.map(PlaceIs)
    _, _ -> Error("project." <> key_word(key) <> " takes exactly one value")
  }
}

/// A list of logins, each judged as the file judges one, at most as many as the
/// file allows and with none twice.
fn allow_logins(logins: List(String)) -> Result(List(String), String) {
  use checked <- result.try(
    list.try_map(logins, project_sources.plain_login(_, "project.github_allow")),
  )

  // The file's bound on the list, applied to what was typed.
  case list.length(checked) <= 64 {
    True -> Ok(list.unique(checked))
    False -> Error("project.github_allow holds more than 64 logins")
  }
}

/// The preset words, each one a preset, kept once and in the order of
/// `project_presets.all`.
fn preset_words(words: List(String)) -> Result(List(String), String) {
  use presets <- result.map(list.try_map(words, project_presets.from_word))
  list.filter(project_presets.all, fn(each) { list.contains(presets, each) })
  |> list.map(project_presets.word)
}

/// The key and the words an override was parsed from, which is what the ledger
/// keeps and the wire shows.
///
/// ## Examples
///
/// ```gleam
/// assert project_overrides.words(project_overrides.CheckIs("make"))
///   == #(project_overrides.CheckKey, ["make"])
/// ```
pub fn words(override: Override) -> #(Key, List(String)) {
  case override {
    CheckIs(command) -> #(CheckKey, [command])
    SetupIs(command) -> #(SetupKey, [command])
    PublishIs(mode) -> #(PublishKey, [project_settings.publish_mode_word(mode)])
    MaxWorkersIs(count) -> #(MaxWorkersKey, [int.to_string(count)])
    ProtectedPathsAre(patterns) -> #(ProtectedPathsKey, patterns)
    GithubIs(SourceOn) -> #(GithubKey, ["on"])
    GithubIs(SourceOff) -> #(GithubKey, ["off"])
    AllowIs(logins) -> #(AllowKey, logins)
    PresetsAre(words) -> #(PresetsKey, words)
    RepliesAre(mode) -> #(RepliesKey, [reply_word(mode)])
    PlaceIs(place) -> #(PlaceKey, [project_place.word(place)])
  }
}

/// The word a reply mode is written as.
fn reply_word(mode: ReplyMode) -> String {
  case mode {
    HoldEvery -> "held"
    SendToAllowed -> "allowed"
  }
}

/// The overrides with one more value held.
///
/// ## Examples
///
/// ```gleam
/// let held = project_overrides.with(project_overrides.none, project_overrides.CheckIs("make"))
/// assert held.check == option.Some("make")
/// ```
pub fn with(held: Overrides, override: Override) -> Overrides {
  case override {
    CheckIs(command) -> Overrides(..held, check: Some(command))
    SetupIs(command) -> Overrides(..held, setup: Some(command))
    PublishIs(mode) -> Overrides(..held, publish: Some(mode))
    MaxWorkersIs(count) -> Overrides(..held, max_workers: Some(count))
    ProtectedPathsAre(patterns) ->
      Overrides(..held, protected_paths: Some(patterns))
    GithubIs(switch) -> Overrides(..held, github: Some(switch))
    AllowIs(logins) -> Overrides(..held, allow: Some(logins))
    PresetsAre(words) -> Overrides(..held, presets: Some(words))
    RepliesAre(mode) -> Overrides(..held, replies: Some(mode))
    PlaceIs(place) -> Overrides(..held, place: Some(place))
  }
}

/// The overrides with one key given back to the file's value.
///
/// ## Examples
///
/// ```gleam
/// let held = project_overrides.with(project_overrides.none, project_overrides.CheckIs("make"))
/// assert project_overrides.without(held, project_overrides.CheckKey) == project_overrides.none
/// ```
pub fn without(held: Overrides, key: Key) -> Overrides {
  case key {
    CheckKey -> Overrides(..held, check: None)
    SetupKey -> Overrides(..held, setup: None)
    PublishKey -> Overrides(..held, publish: None)
    MaxWorkersKey -> Overrides(..held, max_workers: None)
    ProtectedPathsKey -> Overrides(..held, protected_paths: None)
    GithubKey -> Overrides(..held, github: None)
    AllowKey -> Overrides(..held, allow: None)
    PresetsKey -> Overrides(..held, presets: None)
    RepliesKey -> Overrides(..held, replies: None)
    PlaceKey -> Overrides(..held, place: None)
  }
}

/// The settings in force: the project's own value for each key it holds, else
/// the file's, which is the default when the file says nothing.
///
/// ## Examples
///
/// ```gleam
/// let file = project_overrides.file_values(project_settings.defaults)
/// assert project_overrides.effective(file, project_overrides.none) == file
/// ```
pub fn effective(file: Values, held: Overrides) -> Values {
  Values(
    check: option.or(held.check, file.check),
    setup: option.or(held.setup, file.setup),
    publish: option.unwrap(held.publish, file.publish),
    max_workers: option.unwrap(held.max_workers, file.max_workers),
    protected_paths: option.unwrap(held.protected_paths, file.protected_paths),
    github: option.unwrap(held.github, file.github),
    allow: option.unwrap(held.allow, file.allow),
    presets: option.unwrap(held.presets, file.presets),
    replies: option.unwrap(held.replies, file.replies),
    place: option.unwrap(held.place, file.place),
    sources: file.sources,
  )
}

/// Where the effective value of a key came from. The file counts as the
/// source only when it differs from the built-in default, since a value equal
/// to the default is the default whoever wrote it.
///
/// ## Examples
///
/// ```gleam
/// let file = project_overrides.file_values(project_settings.defaults)
/// assert project_overrides.source_of(file, project_overrides.none, project_overrides.CheckKey)
///   == project_overrides.FromDefault
/// ```
pub fn source_of(file: Values, held: Overrides, key: Key) -> Source {
  let defaults = file_values(project_settings.defaults)

  // For the key asked about: whether the project holds it, and whether the
  // file sets it to something other than the default.
  let #(own, file_differs) = case key {
    CheckKey -> #(option.is_some(held.check), file.check != defaults.check)
    SetupKey -> #(option.is_some(held.setup), file.setup != defaults.setup)
    PublishKey -> #(
      option.is_some(held.publish),
      file.publish != defaults.publish,
    )
    MaxWorkersKey -> #(
      option.is_some(held.max_workers),
      file.max_workers != defaults.max_workers,
    )
    ProtectedPathsKey -> #(
      option.is_some(held.protected_paths),
      file.protected_paths != defaults.protected_paths,
    )
    GithubKey -> #(option.is_some(held.github), file.github != defaults.github)
    AllowKey -> #(option.is_some(held.allow), file.allow != defaults.allow)
    PresetsKey -> #(
      option.is_some(held.presets),
      file.presets != defaults.presets,
    )
    RepliesKey -> #(
      option.is_some(held.replies),
      file.replies != defaults.replies,
    )
    PlaceKey -> #(option.is_some(held.place), file.place != defaults.place)
  }

  // The project's own value outranks the file's, and the file's outranks the
  // default.
  case own, file_differs {
    True, _ -> FromProject
    False, True -> FromFile
    False, False -> FromDefault
  }
}

/// One requested change to a project's own settings.
pub type Change {
  /// Hold a value for the project.
  Hold(override: Override)

  /// Give a key back to the `[project]` table.
  Release(key: Key)
}

/// One key as a client reads it: the value in force, where it came from, and
/// when the project last changed it.
pub type Entry {
  Entry(
    /// The key.
    key: Key,
    /// The words of the value in force. A check or setup that nobody set has
    /// none, and so does a `protected_paths` of nothing.
    values: List(String),
    /// Where the value came from.
    source: Source,
    /// Who last changed the project's own value, and when, in milliseconds
    /// since the epoch. Both are absent for a key never changed.
    changed: Option(#(String, Int)),
  )
}

/// A project's settings as `projects.settings` replies.
pub type View {
  View(
    /// How many changes the project has had. A write names the revision it
    /// read, and a write that read an older one is refused as stale.
    revision: Int,
    /// The ten keys, in the order of `keys`.
    entries: List(Entry),
    /// The URL a verified branch would be published to, when the project has
    /// a remote. Turning `publish` on names it.
    publish_url: Option(String),
  )
}

/// The words of the value of one key.
///
/// ## Examples
///
/// ```gleam
/// let file = project_overrides.file_values(project_settings.defaults)
/// assert project_overrides.value_words(file, project_overrides.MaxWorkersKey) == ["4"]
/// ```
pub fn value_words(values: Values, key: Key) -> List(String) {
  case key {
    CheckKey -> option.map(values.check, list.wrap) |> option.unwrap([])
    SetupKey -> option.map(values.setup, list.wrap) |> option.unwrap([])
    PublishKey -> [project_settings.publish_mode_word(values.publish)]
    MaxWorkersKey -> [int.to_string(values.max_workers)]
    ProtectedPathsKey -> values.protected_paths
    GithubKey ->
      case values.github {
        SourceOn -> ["on"]
        SourceOff -> ["off"]
      }
    AllowKey -> values.allow
    PresetsKey -> values.presets
    RepliesKey -> [reply_word(values.replies)]
    PlaceKey -> [project_place.word(values.place)]
  }
}
