//// Rule presets: the rules a person turns on from the project page instead of
//// writing `[[project.rule]]` tables with match strings (protocol-change/106,
//// the addendum on the source controls).
////
//// A preset is a named rule with its literals and its classes of sender fixed
//// in code. Turning one on holds its word in the project's own settings
//// (`presets`), and `rules` turns the held words into the rules the project
//// reads its triggers with. Nothing is written to `loom.toml`.
////
//// ## Why a preset names its senders
////
//// The first rule whose literals occur in a text is the trigger's rule,
//// whoever sent it, and an unlisted sender whose text a rule matches is
//// admitted as inferred work. A preset whose literals are the words GitHub's
//// own headings begin with (`New issue #`, `CI failure: check `) would
//// therefore admit a stranger who typed them. Each preset names the sender
//// classes it applies to (`Rule.senders`), so a stranger is never admitted by
//// one: the allow-listed person's issue and comment presets apply to `Person`
//// only, and the failed-check preset to `CiFailure`, which only the poller
//// produces.
////
//// ## Modes
////
//// A preset's rule starts in `observe`, like every rule that is not `off`:
//// the host gives it that first mode when it first sees the rule
//// (`project_host.configure_rules`), and a person's later mode survives.
////
//// ## Flow
////
//// `from_word` → `rule_of` → `rules`

import client/project_sources.{type Rule, Rule}
import gleam/list
import gleam/string
import project/model

/// A rule a person can turn on.
pub type Preset {
  /// A check run that failed on the default branch, or on a pull request the
  /// project opened.
  FailedChecks

  /// A new issue from someone on the allow list.
  IssuesIOpen

  /// A comment on an issue or a pull request from someone on the allow list.
  AllowedComments
}

/// Every preset, in the order a page lists them.
pub const all = [FailedChecks, IssuesIOpen, AllowedComments]

/// The word for a preset: its name in the settings, and the name of the rule it
/// makes. It passes `project_sources.plain_login`, as every rule name does.
///
/// ## Examples
///
/// ```gleam
/// assert project_presets.word(project_presets.FailedChecks) == "failed-checks"
/// ```
pub fn word(preset: Preset) -> String {
  case preset {
    FailedChecks -> "failed-checks"
    IssuesIOpen -> "issues-i-open"
    AllowedComments -> "allowed-comments"
  }
}

/// The preset a word names, or a refusal that lists the words there are.
///
/// ## Examples
///
/// ```gleam
/// assert project_presets.from_word("issues-i-open") == Ok(project_presets.IssuesIOpen)
/// ```
pub fn from_word(text: String) -> Result(Preset, String) {
  case list.find(all, fn(each) { word(each) == text }) {
    Ok(found) -> Ok(found)
    Error(Nil) ->
      Error(
        "a preset is one of "
        <> string.join(list.map(all, word), ", ")
        <> ", not `"
        <> text
        <> "`",
      )
  }
}

/// The preset's name as a page shows it.
///
/// ## Examples
///
/// ```gleam
/// assert project_presets.title(project_presets.FailedChecks) == "Failed checks"
/// ```
pub fn title(preset: Preset) -> String {
  case preset {
    FailedChecks -> "Failed checks"
    IssuesIOpen -> "Issues opened by allowed logins"
    AllowedComments -> "Comments from allowed logins"
  }
}

/// What the preset admits, in a sentence a page shows beside its switch.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(project_presets.explanation(project_presets.IssuesIOpen), "allow list")
/// ```
pub fn explanation(preset: Preset) -> String {
  case preset {
    FailedChecks ->
      "A check run that fails on the default branch or on a pull request this "
      <> "project opened."
    IssuesIOpen ->
      "A new issue from someone on the allow list that does not address the "
      <> "agent."
    AllowedComments ->
      "A comment on an issue or a pull request from someone on the allow list "
      <> "that does not address the agent."
  }
}

/// The rule a preset makes. Its mode is `observe`, and it never grants
/// approvals.
///
/// ## Examples
///
/// ```gleam
/// assert project_presets.rule_of(project_presets.FailedChecks).mode == model.Observe
/// ```
pub fn rule_of(preset: Preset) -> Rule {
  // What a preset matches, and the senders it is for.
  let #(matches, senders) = case preset {
    FailedChecks -> #(["CI failure: check "], [model.CiFailure])
    IssuesIOpen -> #(["New issue #"], [model.Person])
    AllowedComments -> #(["Comment on #", "Review comment on pull request #"], [
      model.Person,
    ])
  }

  Rule(
    name: word(preset),
    source: "github",
    mode: model.Observe,
    matches:,
    approvals: model.ApprovalsNotGranted,
    senders:,
    from: [],
  )
}

/// The rules for the words a project holds, in the order of `all`, leaving out
/// a word that names no preset and a preset whose name a rule of the file
/// already has, since the file's own rule is the owner's.
///
/// ## Examples
///
/// ```gleam
/// assert project_presets.rules(["failed-checks"], []) |> list.map(fn(r) { r.name }) == ["failed-checks"]
/// ```
pub fn rules(held: List(String), file_rules: List(Rule)) -> List(Rule) {
  list.filter(all, fn(each) {
    list.contains(held, word(each))
    && !list.any(file_rules, fn(rule) { rule.name == word(each) })
  })
  |> list.map(rule_of)
}
