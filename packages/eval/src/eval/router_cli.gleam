//// Asks one or more models where labelled messages go, under one or more router
//// prompts, and compares them.
////
////     gleam run -m eval/router_cli -- run --config loom.toml --model kimi
////       --prompt before=router/before.pack --prompt now=shipped --out DIR
////       --max-dollars 5
////
//// Every cell is one model, prompt, message and trial (`eval/router_trial`).
//// Each finished trial is appended to `rows.jsonl` as it ends, so a run that is
//// stopped loses only what was in flight, and the same command goes on from
//// there. A failed trial is not kept as done: the next run tries it again.
////
//// ## The dollar limit
////
//// `--max-dollars` covers everything in the directory, the rows of earlier runs
//// included. A trial starts only while what is spent and a reserve for each trial
//// in flight stay under it (`eval/budget`). A model with no rate card in the
//// catalogue needs `--rate`, since a limit over unpriced tokens limits nothing.
//// The limit is close and not exact: the reserve is an estimate, and a trial cut
//// off by a crash leaves no row to count.
////
//// A cell is known by its names alone, so another set of messages needs a
//// directory of its own, and a prompt whose text changed needs a new name.
////
//// ## Flow
////
//// `main` → `options` → `run_all` → `grounds` → `model_settings` → `pending` → `measure` →
//// `summary`

import argv
import client/catalog
import client/internal/ffi_os
import client/project_packs
import client/secrets
import client/serve
import client/system_prompt
import eval/budget
import eval/decisions
import eval/router_bench.{type Row}
import eval/router_trial.{type Ground, type Prompt, Prompt}
import eval/run_cli
import gleam/bool
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set as sets
import gleam/string
import provider/http
import provider/pricing.{type Pricing, Pricing}
import provider/secret
import simplifile
import weft

/// The dollars held back for each trial in flight. It is many times what a
/// trial has cost, so that the trials in flight stay under the limit.
const reserve_dollars = 0.25

/// What the command line asked for.
pub type Options {
  Options(
    /// The daemon's settings file, which names the models and their keys.
    config: String,
    /// The labelled messages.
    set: String,
    /// The catalogue's names of the models to ask.
    models: List(String),
    /// Each prompt's name, its pack (`shipped` or a file) and whether it carries
    /// the instruction files.
    prompts: List(#(String, String, Carries)),
    /// The instruction files, in the order the prompt renders them.
    guidance: List(String),
    /// Rate cards by model, for a catalogue entry that has none.
    rates: List(#(String, Pricing)),
    /// Trials for each message.
    trials: Int,
    /// Only this many cells of each arm, for a first look at the cost.
    sample: Option(Int),
    /// How many trials run at once.
    concurrency: Int,
    /// The limit on everything the directory's rows cost.
    max_dollars: Float,
    /// Where the rows and the report go.
    out: String,
  )
}

/// Whether a prompt carries the project's instruction files, as a router's
/// did before `loom-router-22`.
pub type Carries {
  /// It carries the files `--guidance` names.
  WithFiles

  /// It carries none.
  WithoutFiles
}

/// The options of an empty command line. It names no model and spends nothing.
pub const defaults =
  Options(
    config: "loom.toml",
    set: "decisions/fixed.json",
    models: [],
    prompts: [],
    guidance: [],
    rates: [],
    trials: 3,
    sample: None,
    concurrency: 4,
    max_dollars: 0.0,
    out: "build/router-bench",
  )

/// Runs the bench or rebuilds its report. A usage error exits 2 and a run that
/// could not be made exits 1.
///
/// ## Examples
///
/// ```gleam
/// // gleam run -m eval/router_cli -- report --out DIR
/// ```
pub fn main() -> Nil {
  // Both verbs take the same flags.
  let asked = case argv.load().arguments {
    ["run", ..flags] ->
      options(flags, defaults) |> result.map(fn(o) { #(run_all, o) })
    ["report", ..flags] ->
      options(flags, defaults) |> result.map(fn(o) { #(summary, o) })
    _ -> Error("the first argument is `run` or `report`")
  }

  // The report goes to standard output, and why there is none does not.
  case asked {
    Error(reason) -> {
      io.println_error("eval/router_cli: " <> reason)
      ffi_os.halt(2)
    }
    Ok(#(verb, wanted)) ->
      case verb(wanted) {
        Ok(text) -> io.println(text)
        Error(reason) -> {
          io.println_error("eval/router_cli: " <> reason)
          ffi_os.halt(1)
        }
      }
  }
}

/// Reads the flags one at a time, naming the first it can't read.
///
/// ## Examples
///
/// ```gleam
/// assert router_cli.options([], router_cli.defaults) == Ok(router_cli.defaults)
/// ```
pub fn options(
  arguments: List(String),
  so_far: Options,
) -> Result(Options, String) {
  // Every flag has one value.
  case arguments {
    [] -> Ok(so_far)
    [flag, value, ..rest] -> {
      use next <- result.try(
        flag_set(flag, value, so_far)
        |> result.map_error(fn(_) { "can't read " <> flag <> " " <> value }),
      )
      options(rest, next)
    }
    [flag] -> Error(flag <> " needs a value")
  }
}

/// Puts one flag and its value into the options. An unknown flag is an error, and so
/// is a value the flag can't take.
fn flag_set(
  flag: String,
  value: String,
  so_far: Options,
) -> Result(Options, Nil) {
  case flag {
    "--config" -> Ok(Options(..so_far, config: value))
    "--set" -> Ok(Options(..so_far, set: value))
    "--out" -> Ok(Options(..so_far, out: value))
    "--model" ->
      Ok(Options(..so_far, models: list.append(so_far.models, [value])))
    "--guidance" ->
      Ok(Options(..so_far, guidance: list.append(so_far.guidance, [value])))
    "--prompt" -> prompt_flag(value, WithoutFiles, so_far)
    "--guided-prompt" -> prompt_flag(value, WithFiles, so_far)
    "--rate" -> rate_flag(value, so_far)
    "--trials" ->
      positive(value) |> result.map(fn(n) { Options(..so_far, trials: n) })
    "--sample" ->
      positive(value)
      |> result.map(fn(n) { Options(..so_far, sample: Some(n)) })
    "--concurrency" ->
      positive(value)
      |> result.map(fn(n) { Options(..so_far, concurrency: n) })
    "--max-dollars" ->
      number(value) |> result.map(fn(n) { Options(..so_far, max_dollars: n) })
    _ -> Error(Nil)
  }
}

/// `NAME=PACK`, where the pack is a file or the word `shipped`.
fn prompt_flag(
  value: String,
  carries: Carries,
  so_far: Options,
) -> Result(Options, Nil) {
  use #(name, pack) <- result.map(string.split_once(value, "="))
  Options(
    ..so_far,
    prompts: list.append(so_far.prompts, [#(name, pack, carries)]),
  )
}

/// `NAME=INPUT,OUTPUT,CACHE_READ,CACHE_WRITE`, in dollars per million tokens.
fn rate_flag(value: String, so_far: Options) -> Result(Options, Nil) {
  use #(name, rates) <- result.try(string.split_once(value, "="))
  use numbers <- result.try(list.try_map(string.split(rates, ","), number))

  // A card with a part missing would price that part at nothing.
  case numbers {
    [input, output, cache_read, cache_write] ->
      Ok(
        Options(..so_far, rates: [
          #(name, Pricing(input:, output:, cache_read:, cache_write:)),
          ..so_far.rates
        ]),
      )
    _ -> Error(Nil)
  }
}

fn positive(value: String) -> Result(Int, Nil) {
  use found <- result.try(int.parse(value))
  use <- bool.guard(found < 1, Error(Nil))
  Ok(found)
}

/// A number that is not negative, with or without a decimal point.
fn number(value: String) -> Result(Float, Nil) {
  let read =
    float.parse(value)
    |> result.lazy_or(fn() { int.parse(value) |> result.map(int.to_float) })
  use found <- result.try(read)
  use <- bool.guard(found <. 0.0, Error(Nil))
  Ok(found)
}

// --- the run -----------------------------------------------------------------

/// Runs every cell the directory lacks and answers the report over all of them.
fn run_all(asked: Options) -> Result(String, String) {
  use <- bool.guard(
    asked.models == [] || asked.prompts == [],
    Error("name at least one --model and one --prompt"),
  )
  use set <- result.try(read_set(asked.set))
  use out <- result.try(directory(asked.out))
  use rows <- result.try(read_rows(out))
  use arms <- result.try(grounds(asked, out))

  let spent = list.fold(rows, 0.0, fn(sum, row) { sum +. row.cost.dollars })
  use account <- result.try(
    budget.start(budget.Dollars(float.max(0.0, asked.max_dollars -. spent))),
  )
  let work = list.flat_map(arms, pending(_, set, rows, asked))
  io.println_error(int.to_string(list.length(work)) <> " trials to run")

  measure(work, set, account, out, asked.concurrency)
  budget.stop(account)
  summary(asked)
}

/// Every prompt under every model, with all of it checked before a trial is
/// paid for.
fn grounds(asked: Options, out: String) -> Result(List(Ground), String) {
  use text <- result.try(read(asked.config))
  use files <- result.try(list.try_map(asked.guidance, guidance_file))
  use prompts <- result.try(list.try_map(asked.prompts, prompt_from(_, files)))

  list.try_map(asked.models, fn(name) {
    use #(settings, card) <- result.try(model_settings(
      text,
      name,
      asked.rates,
      out,
    ))
    list.try_map(prompts, router_trial.ground(settings, name, card, _))
  })
  |> result.map(list.flatten)
}

/// A session's settings with one model for everything, and what its tokens cost.
///
/// `text` is the daemon's settings file. Only that model's key is read.
///
/// ## Examples
///
/// ```gleam
/// // router_cli.model_settings(text, "kimi", [], "/work/bench")
/// //   -> Ok(#(settings, card))
/// ```
pub fn model_settings(
  text: String,
  name: String,
  rates: List(#(String, Pricing)),
  out: String,
) -> Result(#(serve.Settings, Pricing), String) {
  use catalogue <- result.try(catalog.parse(text))
  use entries <- result.try(secrets.parse(text))
  use chosen <- result.try(router_trial.only(catalogue, name))
  use card <- result.try(card_of(chosen, name, rates))
  use settings <- result.map(run_cli.base_settings(
    chosen,
    http.httpc_transport(),
    keys_for(chosen, entries),
    out,
    "unused",
    "unused",
  ))
  #(settings, card)
}

/// The key the model needs and no other, found as the daemon finds it: from the
/// settings' `[secrets]` command if there is one, else from the environment.
fn keys_for(
  chosen: catalog.Catalog,
  entries: List(secrets.Entry),
) -> secret.SecretStore {
  let wanted = list.map(chosen.models, fn(model) { model.api_key_env })
  let #(resolved, _failures) =
    list.filter(entries, fn(entry) { list.contains(wanted, entry.name) })
    |> secrets.resolve(
      running: secrets.host_runner(),
      within: secrets.default_timeout_ms,
    )
  secrets.store(resolved, beneath: secret.env())
}

/// The model's rate card: the command line's, else the catalogue's.
fn card_of(
  catalogue: catalog.Catalog,
  name: String,
  rates: List(#(String, Pricing)),
) -> Result(Pricing, String) {
  use <- result.lazy_or(list.key_find(rates, name) |> result.replace_error(""))
  use entry <- result.try(
    catalog.find(catalogue, name)
    |> result.map_error(fn(_) { "no model " <> name }),
  )
  option.to_result(entry.pricing, name <> " has no rate card; give it a --rate")
}

/// Reads a prompt's pack and gives it the instruction files if it carries them.
fn prompt_from(
  wanted: #(String, String, Carries),
  files: List(system_prompt.GuidanceFile),
) -> Result(Prompt, String) {
  let #(name, pack, carries) = wanted

  // `shipped` is the pack a router gets, and anything else is a file.
  let found = case pack {
    "shipped" -> Ok(project_packs.router())
    path -> read(path)
  }

  use source <- result.map(found)

  // A prompt without the files is the router's with nothing in its guidance.
  let guidance = case carries {
    WithFiles -> files
    WithoutFiles -> []
  }

  Prompt(name:, source:, guidance:)
}

/// An instruction file as the workspace's own, under its name in the project.
fn guidance_file(path: String) -> Result(system_prompt.GuidanceFile, String) {
  use text <- result.map(read(path))
  let name = string.split(path, "/") |> list.last |> result.unwrap(path)
  system_prompt.GuidanceFile(
    path: "/home/dev/project/" <> name,
    origin: system_prompt.WorkspaceFile,
    text:,
  )
}

/// One trial still to run.
type Job {
  Job(ground: Ground, message: decisions.Message, trial: Int)
}

/// The cells of an arm that no finished row fills, every message's first trial
/// before any second one, so that a run cut short is still balanced.
fn pending(
  ground: Ground,
  set: decisions.Set,
  rows: List(Row),
  asked: Options,
) -> List(Job) {
  let done =
    list.filter(rows, fn(row) { row.failure == None })
    |> list.map(router_bench.cell)
    |> sets.from_list
  let cells =
    int.range(from: 1, to: asked.trials + 1, with: [], run: list.prepend)
    |> list.reverse
    |> list.flat_map(fn(trial) {
      list.map(set.messages, fn(message) { Job(ground:, message:, trial:) })
    })

  // The sample is spread over the set, whose messages stand in groups.
  let chosen = case asked.sample {
    None -> cells
    Some(count) -> {
      let step = int.max(1, list.length(set.messages) / count)
      list.index_map(cells, fn(job, index) { #(index % step, job) })
      |> list.filter_map(fn(pair) {
        case pair.0 {
          0 -> Ok(pair.1)
          _ -> Error(Nil)
        }
      })
      |> list.take(count)
    }
  }

  list.filter(chosen, fn(job) {
    !sets.contains(done, #(
      ground.model,
      ground.prompt,
      job.message.name,
      job.trial,
    ))
  })
}

/// Runs the jobs, a few at a time. Each writes its own row as it ends.
fn measure(
  work: List(Job),
  set: decisions.Set,
  account: budget.Account,
  out: String,
  concurrency: Int,
) -> Nil {
  let outcomes =
    list.index_map(work, fn(job, index) {
      fn() { one(job, index, set, account, out) }
    })
    |> weft.new
    |> weft.limit(concurrency)
    |> weft.start

  // A trial that crashed wrote no row, so it is said here and runs again next
  // time.
  let kept = list.length(weft.values(outcomes))
  let refused = list.length(weft.failures(outcomes))
  io.println_error(
    int.to_string(kept)
    <> " trials kept, "
    <> int.to_string(refused)
    <> " not run, "
    <> int.to_string(list.length(work) - kept - refused)
    <> " crashed",
  )
}

/// One job under the budget. `Error` is a trial the limit refused or a row that
/// could not be kept.
fn one(
  job: Job,
  index: Int,
  set: decisions.Set,
  account: budget.Account,
  out: String,
) -> Result(Nil, String) {
  // An admitted trial is always settled, since `run` answers a row whatever
  // happened.
  case budget.admit(account, reserve_dollars) {
    budget.Exhausted(_) -> Error("the dollar limit is reached")
    budget.Admitted -> {
      let place = out <> "/trial-" <> int.to_string(index)
      let row = router_trial.run(job.ground, set, job.message, job.trial, place)
      budget.settle(account, reserve_dollars, measured: row.cost.dollars)
      simplifile.append(rows_file(out), router_bench.row_line(row) <> "\n")
      |> result.map_error(simplifile.describe_error)
    }
  }
}

// --- files -------------------------------------------------------------------

/// Grades every row of the directory, writes `report.md` and answers it.
fn summary(asked: Options) -> Result(String, String) {
  use set <- result.try(read_set(asked.set))
  use out <- result.try(directory(asked.out))
  use rows <- result.try(read_rows(out))
  let spent = list.fold(rows, 0.0, fn(sum, row) { sum +. row.cost.dollars })
  let text =
    router_bench.report(set.messages, rows)
    <> "\n\nSpent: $"
    <> float.to_string(float.to_precision(spent, 4))

  simplifile.write(out <> "/report.md", text)
  |> result.map_error(simplifile.describe_error)
  |> result.replace(text)
}

fn rows_file(out: String) -> String {
  out <> "/rows.jsonl"
}

/// The rows so far, and none before the first run.
fn read_rows(out: String) -> Result(List(Row), String) {
  case simplifile.read(rows_file(out)) {
    Error(simplifile.Enoent) -> Ok([])
    Error(error) -> Error(simplifile.describe_error(error))
    Ok(text) ->
      string.split(text, "\n")
      |> list.filter(fn(line) { line != "" })
      |> list.try_map(router_bench.row_from)
  }
}

/// Reads a set of labelled messages.
///
/// ## Examples
///
/// ```gleam
/// // router_cli.read_set("decisions/fixed.json") -> Ok(set)
/// ```
pub fn read_set(path: String) -> Result(decisions.Set, String) {
  use text <- result.try(read(path))
  decisions.decode(text)
}

fn read(path: String) -> Result(String, String) {
  simplifile.read(path)
  |> result.map_error(fn(error) {
    path <> ": " <> simplifile.describe_error(error)
  })
}

/// Makes the output directory and answers its absolute path, which the
/// project's ledger needs.
///
/// ## Examples
///
/// ```gleam
/// // router_cli.directory("build/bench") -> Ok("/work/loom/packages/eval/build/bench")
/// ```
pub fn directory(path: String) -> Result(String, String) {
  use Nil <- result.try(
    simplifile.create_directory_all(path)
    |> result.map_error(simplifile.describe_error),
  )

  // A relative path is read from where the command was started.
  case string.starts_with(path, "/") {
    True -> Ok(path)
    False ->
      simplifile.current_directory()
      |> result.map(fn(here) { here <> "/" <> path })
      |> result.map_error(simplifile.describe_error)
  }
}
