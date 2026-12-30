//// The `code_mode` tool shell: what it decodes, what it clamps, what it
//// hands the seam, and — the load-bearing part — what a refusal looks
//// like by the time the model reads it.
////
//// The seam here is a fake built out of closures. Two shapes are used: a
//// *scripted* one that answers with a fixed `Execution`, for pinning how
//// each stage's failure renders, and an *echoing* one that renders the
//// `Request` it was handed into the program's outcome, so an assertion on
//// the result is an assertion on what the tool passed. The thing worth
//// pinning is not that a program runs but that the identity reaching the
//// pipeline is the driver's `Ctx` — `{op_id, step_id}` above all, because
//// that pair is the execution the broker pools budget under.

import broker/broker.{type CallEvent, type CallSpec, type Refusal}
import broker/escalation
import broker/exec
import broker/framing
import broker/policy
import cap/lsp_sql
import core/clock
import core/ids.{type OpId}
import core/json
import core/message
import core/msgpack
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/regexp
import gleam/string
import simplifile
import tools/call_record
import tools/codemode.{Admitted, Launch, Run, Synchronous}
import tools/codemode_recipes
import tools/directory_access
import tools/fs
import tools/prelude
import tools/proc_failure
import tools/tool.{type Ctx}

// --- fixtures --------------------------------------------------------------

fn an_op(seed: Int) -> OpId {
  let #(op, _generator) = ids.mint_op(ids.generator(clock.fixed(at: 0), seed:))
  op
}

fn ctx_for(step: String) -> Ctx {
  let workspace = "/nonexistent/loom-codemode-test"
  tool.Ctx(
    directory_access: directory_access.none(),
    workspace:,
    strand: "main",
    op_id: an_op(7),
    step_id: step,
    source_index: 0,
    base_policy: policy.workspace_default(workspace),
    grants: [],
    demand: exec.FullEnforcement,
    env: [#("PATH", "/usr/bin")],
    clock: clock.fixed(at: 1000),
    filesystem: dead_filesystem(),
    blob_root: workspace <> "/.blobs",
    clear_call: dead_broker,
    raise_refusal: tool.no_raise(),
    observe_output: tool.ignore_output(),
  )
}

fn dead_broker(
  _spec: CallSpec,
  _events: Subject(CallEvent),
) -> Result(tool.RunningCall, Refusal) {
  Error(broker.BrokerUnavailable)
}

fn dead_filesystem() -> tool.FileSystem {
  tool.FileSystem(
    read: fn(path) { Error(tool.FsNotFound(path:)) },
    write: fn(path, _bytes) { Error(tool.FsNotFound(path:)) },
    create_directory_all: fn(path) { Error(tool.FsNotFound(path:)) },
    is_file: fn(_path) { Ok(False) },
    read_link: fn(_path) { Ok(tool.LinkMissing) },
    rename: fn(from, _to) { Error(tool.FsNotFound(path: from)) },
  )
}

const allowlist = ["cap/proc", "cap/report", "gleam/int"]

// The other seam's allowlist. Disjoint from the workspace one but for
// `cap/report` and the pure stdlib entry, the way the real pair is —
// which is what lets a test tell the two apart by what a refusal lists.
const orchestration_allowlist = ["cap/report", "cap/strand", "gleam/int"]

fn workspace_offer() -> codemode.SeamOffer {
  codemode.SeamOffer(
    seam: codemode.WorkspaceSeam,
    allowed_imports: allowlist,
    serviced_caps: ["proc.run"],
    extra_surfaces: [],
  )
}

fn orchestration_offer() -> codemode.SeamOffer {
  codemode.SeamOffer(
    seam: codemode.OrchestrationSeam,
    allowed_imports: orchestration_allowlist,
    serviced_caps: ["strand.spawn", "strand.wait"],
    extra_surfaces: [],
  )
}

// A host serving both, the workspace seam first — so an unnamed
// submission gets it, and a named one has somewhere else to go.
fn both_seams() -> codemode.Seams {
  codemode.Seams(default: workspace_offer(), alternates: [orchestration_offer()])
}

fn both_full_seams() -> codemode.Seams {
  let imports = [
    "cap/fs", "cap/proc", "cap/strand", "cap/workflow", "cap/report",
    "gleam/int",
  ]
  let serviced = ["fs.read", "proc.run", "strand.spawn", "workflow.step"]
  let workspace =
    codemode.SeamOffer(
      ..workspace_offer(),
      allowed_imports: imports,
      serviced_caps: serviced,
    )
  let orchestration =
    codemode.SeamOffer(
      ..orchestration_offer(),
      allowed_imports: imports,
      serviced_caps: serviced,
    )
  codemode.Seams(default: workspace, alternates: [orchestration])
}

// A seam that always answers with the same execution.
fn scripted(execution: codemode.Execution) -> codemode.CodeMode {
  scripted_over(codemode.one_seam(workspace_offer()), execution)
}

fn scripted_over(
  seams: codemode.Seams,
  execution: codemode.Execution,
) -> codemode.CodeMode {
  codemode.CodeMode(
    background: None,
    submit: fn(submission) {
      case submission {
        Run(_) -> Synchronous(execution)
        Launch(_) -> Admitted(Error("scripted seam has no launch"))
      }
    },
    seams:,
    default_within_ms: 300_000,
    max_within_ms: 900_000,
  )
}

// A seam whose "program" reports the request it was given, so the result
// is a transcript of what crossed the seam.
fn echoing() -> codemode.CodeMode {
  echoing_over(codemode.one_seam(workspace_offer()))
}

fn echoing_over(seams: codemode.Seams) -> codemode.CodeMode {
  codemode.CodeMode(
    background: None,
    submit: fn(submission) {
      case submission {
        Run(request) -> Synchronous(echoing_execution(request))
        Launch(_) -> Admitted(Error("echoing seam has no launch"))
      }
    },
    seams:,
    default_within_ms: 300_000,
    max_within_ms: 900_000,
  )
}

fn echoing_execution(request: codemode.Request) -> codemode.Execution {
  codemode.Execution(
    result: codemode.Ran(
      outcome: codemode.Completed(
        value: msgpack.MapValue([
          #(
            msgpack.StringValue("op"),
            msgpack.StringValue(ids.op_id_to_string(request.op_id)),
          ),
          #(msgpack.StringValue("step"), msgpack.StringValue(request.step_id)),
          #(msgpack.StringValue("strand"), msgpack.StringValue(request.strand)),
          #(
            msgpack.StringValue("workspace"),
            msgpack.StringValue(request.workspace),
          ),
          #(
            msgpack.StringValue("within_ms"),
            msgpack.IntValue(request.within_ms),
          ),
          #(msgpack.StringValue("source"), msgpack.StringValue(request.source)),
          #(
            msgpack.StringValue("seam"),
            msgpack.StringValue(codemode.seam_name(request.seam)),
          ),
        ]),
      ),
      manifest_hash: "sha256-echo",
    ),
    enforcement: jailed(),
    refusal: codemode.NothingRefused,
    calls: call_record.empty(),
    edits: [],
    last_failure: None,
  )
}

fn ran(outcome: codemode.Outcome) -> codemode.Execution {
  codemode.Execution(
    result: codemode.Ran(outcome:, manifest_hash: "sha256-abc"),
    enforcement: jailed(),
    refusal: codemode.NothingRefused,
    calls: call_record.empty(),
    edits: [],
    last_failure: None,
  )
}

// Both stages confined, as a healthy run on a capable kernel reports.
fn jailed() -> codemode.Enforcement {
  codemode.Enforcement(build: enforced(), node: enforced())
}

fn enforced() -> codemode.Report {
  codemode.Enforced(
    applied: ["bwrap", "seccomp-net"],
    skipped: [],
    degraded: False,
  )
}

// Neither stage ran, so neither reports — the shape vetting's refusal and
// a build that never started both produce.
fn nothing_ran() -> codemode.Enforcement {
  codemode.Enforcement(
    build: codemode.Unreported("nothing was dispatched"),
    node: codemode.Unreported("nothing was dispatched"),
  )
}

fn call(seam: codemode.CodeMode, args: List(#(String, json.JsonValue))) {
  codemode.tool_for(seam).run(ctx_for("turn-1:tools"), json.Object(args))
}

fn text_of(outcome: tool.ToolOutcome) -> String {
  outcome.content
  |> list.map(fn(block) {
    case block {
      message.ToolResultText(text:, ..) -> text
      _other -> ""
    }
  })
  |> string.join("\n")
}

// Real files exercise path resolution and UTF-8 reads; the execution seam
// records the immutable request without invoking a compiler in this suite.
fn source_ctx(name: String) -> Ctx {
  let assert Ok(here) = simplifile.current_directory()
  let workspace = here <> "/build/codemode-source/" <> name
  let _ = simplifile.delete(workspace)
  let assert Ok(Nil) = simplifile.create_directory_all(workspace)
  tool.Ctx(
    ..ctx_for(name),
    workspace:,
    base_policy: policy.workspace_default(workspace),
    filesystem: fs.real_filesystem(),
    blob_root: workspace <> "/.blobs",
  )
}

fn recording_source(requests: Subject(codemode.Request)) -> codemode.CodeMode {
  codemode.CodeMode(..echoing(), submit: fn(submission) {
    case submission {
      Run(request) -> {
        process.send(requests, request)
        Synchronous(ran(codemode.Completed(msgpack.StringValue("executed"))))
      }
      Launch(_) -> Admitted(Error("recording seam has no launch"))
    }
  })
}

fn file_arguments(path: String) -> json.JsonValue {
  json.Object([#("program_path", json.String(path))])
}

pub fn source_inputs_are_exclusive_nonblank_strings_before_io_test() {
  let reads = process.new_subject()
  let filesystem = dead_filesystem()
  let ctx =
    tool.Ctx(
      ..ctx_for("invalid-source"),
      filesystem: tool.FileSystem(..filesystem, read: fn(path) {
        process.send(reads, path)
        Error(tool.FsNotFound(path:))
      }),
    )
  let requests = process.new_subject()
  let mode = recording_source(requests)
  let cases = [
    [],
    [
      #("program", json.String("source")),
      #("program_path", json.String("file")),
    ],
    [#("program", json.Null)],
    [#("program_path", json.Int(1))],
    [#("program", json.String(" \n"))],
    [#("program_path", json.String("\t"))],
  ]
  list.each(cases, fn(fields) {
    assert codemode.tool_for(mode).run(ctx, json.Object(fields)).is_error
  })
  assert drained(requests, []) == []
  assert drained(reads, []) == []
}

pub fn file_source_is_read_whole_and_reloaded_on_a_fresh_run_test() {
  let ctx = source_ctx("fresh-runs")
  let path = ctx.workspace <> "/analysis.gleam"
  let first = "  import cap/report\npub fn main() { report.text(\"first\") }\n"
  let second = "pub fn main() { report.text(\"second\") }\n"
  let assert Ok(Nil) = simplifile.write(path, first)
  let requests = process.new_subject()
  let runner = codemode.tool_for(recording_source(requests))
  assert !runner.run(ctx, file_arguments("analysis.gleam")).is_error
  let assert Ok(Nil) = simplifile.write(path, second)
  assert !runner.run(ctx, file_arguments(path)).is_error
  let assert [one, two] = drained(requests, [])
  assert one.source == first
  assert two.source == second
  assert one.workspace == ctx.workspace
  assert one.grants == []
  assert two.grants == []
}

pub fn unreadable_or_empty_source_files_never_cross_the_seam_test() {
  let ctx = source_ctx("read-failures")
  let assert Ok(Nil) =
    ctx.filesystem.write(ctx.workspace <> "/binary.gleam", <<255>>)
  let assert Ok(Nil) =
    simplifile.write(ctx.workspace <> "/blank.gleam", " \n\t")
  let requests = process.new_subject()
  let runner = codemode.tool_for(recording_source(requests))
  let cases = [
    #("missing.gleam", "not found"),
    #("binary.gleam", "not valid UTF-8"),
    #("blank.gleam", "must not be empty"),
  ]
  list.each(cases, fn(test_case) {
    let outcome = runner.run(ctx, file_arguments(test_case.0))
    assert outcome.is_error
    assert string.contains(text_of(outcome), test_case.1)
  })
  assert drained(requests, []) == []
}

pub fn outside_and_symlinked_sources_need_canonical_read_authority_test() {
  let ctx = source_ctx("authority")
  let outside = ctx.workspace <> "-outside.gleam"
  let assert Ok(Nil) = simplifile.write(outside, "outside source")
  let assert Ok(Nil) =
    simplifile.create_symlink(
      to: outside,
      from: ctx.workspace <> "/alias.gleam",
    )
  let requests = process.new_subject()
  let runner = codemode.tool_for(recording_source(requests))
  list.each([outside, "alias.gleam"], fn(path) {
    let refused = runner.run(ctx, file_arguments(path))
    assert refused.is_error
  })
  assert drained(requests, []) == []
  let authorized =
    tool.Ctx(..ctx, directory_access: directory_access.Access([outside], []))
  assert !runner.run(authorized, file_arguments("alias.gleam")).is_error
  let assert [request] = drained(requests, [])
  assert request.source == "outside source"
  assert request.grants == []
}

pub fn source_read_approval_is_exact_precedes_io_and_is_not_retained_test() {
  let ctx = source_ctx("read-approval")
  let outside = ctx.workspace <> "-outside.gleam"
  let assert Ok(Nil) = simplifile.write(outside, "approved source")
  let reads = process.new_subject()
  let filesystem = ctx.filesystem
  let counted =
    tool.FileSystem(..filesystem, read: fn(path) {
      process.send(reads, path)
      filesystem.read(path)
    })
  let approvals = process.new_subject()
  let approved =
    tool.Ctx(
      ..ctx,
      filesystem: counted,
      raise_refusal: fn(refusal: tool.RaisedRefusal) {
        assert drained(reads, []) == []
        process.send(approvals, refusal.denial.wanted)
        tool.Resume(refusal.denial.wanted)
      },
    )
  let requests = process.new_subject()
  let runner = codemode.tool_for(recording_source(requests))
  assert !runner.run(approved, file_arguments(outside)).is_error
  assert drained(reads, []) == [outside]
  let assert [wanted] = drained(approvals, [])
  assert wanted == [policy.GrantReadableRoot(outside)]
  assert runner.run(ctx, file_arguments(outside)).is_error
  assert list.length(drained(requests, [])) == 1
}

pub fn requested_permissions_are_authorized_before_loading_source_test() {
  let ctx = source_ctx("permission-order")
  let assert Ok(Nil) =
    simplifile.write(ctx.workspace <> "/source.gleam", "source")
  let reads = process.new_subject()
  let filesystem = ctx.filesystem
  let ctx =
    tool.Ctx(
      ..ctx,
      filesystem: tool.FileSystem(..filesystem, read: fn(path) {
        process.send(reads, path)
        filesystem.read(path)
      }),
    )
  let requests = process.new_subject()
  let runner = codemode.tool_for(recording_source(requests))
  let args =
    json.Object([
      #("program_path", json.String("source.gleam")),
      #("permissions", json.Object([#("network", json.String("full"))])),
    ])
  assert runner.run(ctx, args).is_error
  assert drained(reads, []) == []
  assert drained(requests, []) == []
  let approved =
    tool.Ctx(..ctx, raise_refusal: fn(refusal: tool.RaisedRefusal) {
      assert drained(reads, []) == []
      tool.Resume(refusal.denial.wanted)
    })
  assert !runner.run(approved, args).is_error
  assert drained(reads, []) == [ctx.workspace <> "/source.gleam"]
  let assert [request] = drained(requests, [])
  assert list.contains(request.grants, policy.GrantNetwork(policy.NetworkFull))
}

pub fn approval_retry_uses_the_loaded_source_without_rereading_test() {
  let ctx = source_ctx("retry-source")
  let path = ctx.workspace <> "/source.gleam"
  let assert Ok(Nil) = simplifile.write(path, "first source")
  let reads = process.new_subject()
  let requests = process.new_subject()
  let filesystem = ctx.filesystem
  let ctx =
    tool.Ctx(
      ..ctx,
      filesystem: tool.FileSystem(..filesystem, read: fn(path) {
        process.send(reads, path)
        filesystem.read(path)
      }),
      raise_refusal: fn(_refusal) {
        let assert Ok(Nil) = simplifile.write(path, "changed source")
        tool.Resume([raised_grant])
      },
    )
  let mode =
    codemode.CodeMode(..echoing(), submit: fn(submission) {
      case submission {
        Run(request) -> {
          process.send(requests, request)
          case list.contains(request.grants, raised_grant) {
            True ->
              Synchronous(
                ran(codemode.Completed(msgpack.StringValue("approved"))),
              )
            False -> Synchronous(run_refused())
          }
        }
        Launch(_) -> Admitted(Error("widening seam has no launch"))
      }
    })
  assert !codemode.tool_for(mode).run(ctx, file_arguments("source.gleam")).is_error
  assert drained(reads, []) == [path]
  let assert [first, retried] = drained(requests, [])
  assert first.source == "first source"
  assert retried.source == first.source
  assert first.grants == []
  assert retried.grants == [raised_grant]
  assert simplifile.read(path) == Ok("changed source")
}

pub fn background_launch_loads_source_but_interactions_never_do_test() {
  let ctx = source_ctx("background-source")
  let assert Ok(Nil) =
    simplifile.write(ctx.workspace <> "/source.gleam", "launched source")
  let launches = process.new_subject()
  let interactions = process.new_subject()
  let mode =
    codemode.CodeMode(
      ..echoing(),
      submit: fn(submission) {
        case submission {
          Run(request) -> Synchronous(echoing_execution(request))
          Launch(request) -> {
            process.send(launches, request)
            Admitted(Ok(json.String("handle")))
          }
        }
      },
      background: Some(
        codemode.Background(interact: fn(_strand, _handle, action, _within) {
          process.send(interactions, action)
          Ok(json.String("interaction"))
        }),
      ),
    )
  let runner = codemode.tool_for(mode)
  assert !runner.run(
    ctx,
    json.Object([
      #("mode", json.String("launch")),
      #("program_path", json.String("source.gleam")),
    ]),
  ).is_error
  let assert [request] = drained(launches, [])
  assert request.source == "launched source"
  let invalid = [
    [],
    [
      #("program", json.String("source")),
      #("program_path", json.String("file")),
    ],
    [#("program_path", json.Null)],
    [#("program_path", json.String(" \n"))],
  ]
  list.each(invalid, fn(fields) {
    assert runner.run(
      ctx,
      json.Object([#("mode", json.String("launch")), ..fields]),
    ).is_error
  })
  assert drained(launches, []) == []

  // A supplied source is irrelevant to a handle interaction, even when it
  // is malformed or names an unreadable file outside the workspace.
  let filesystem = ctx.filesystem
  let no_reads =
    tool.Ctx(
      ..ctx,
      filesystem: tool.FileSystem(..filesystem, read: fn(_) {
        panic as "asynchronous interactions must never read a source file"
      }),
    )
  list.each(["check", "join", "cancel", "send"], fn(command) {
    assert !runner.run(
      no_reads,
      json.Object([
        #("mode", json.String(command)),
        #("handle", json.String("handle")),
        #("value", json.String("message")),
        #("program", json.Int(1)),
        #("program_path", json.String("/outside")),
      ]),
    ).is_error
  })
  assert drained(interactions, [])
    == [
      codemode.Check,
      codemode.Join,
      codemode.Cancel,
      codemode.Send(json.String("message")),
    ]
}

// --- a program that ran ----------------------------------------------------

pub fn a_completed_program_reaches_the_caller_test() {
  let outcome =
    call(scripted(ran(codemode.Completed(msgpack.StringValue("counted 3")))), [
      #("program", json.String("pub fn main() { report.text(\"counted 3\") }")),
    ])
  assert !outcome.is_error
  // A `report.text` value is handed over verbatim: quoting it as JSON
  // would only make the common case harder to read.
  assert string.contains(text_of(outcome), "counted 3")
  let assert Some(json.Object(fields)) = outcome.details
    as "a run must carry structured details"
  assert list.contains(fields, #("status", json.String("completed")))
  assert list.contains(fields, #("value", json.String("counted 3")))
  assert list.contains(fields, #("manifest_hash", json.String("sha256-abc")))
}

pub fn a_structured_value_reaches_the_caller_as_json_test() {
  let value =
    msgpack.MapValue([
      #(msgpack.StringValue("stale"), msgpack.IntValue(4)),
      #(
        msgpack.StringValue("packages"),
        msgpack.ArrayValue([
          msgpack.StringValue("core"),
        ]),
      ),
    ])
  let outcome =
    call(scripted(ran(codemode.Completed(value))), [
      #("program", json.String("...")),
    ])
  assert !outcome.is_error
  assert string.contains(text_of(outcome), "\"stale\":4")
  let assert Some(json.Object(fields)) = outcome.details
    as "a run must carry structured details"
  assert list.contains(fields, #(
    "value",
    json.Object([
      #("stale", json.Int(4)),
      #("packages", json.Array([json.String("core")])),
    ]),
  ))
}

pub fn a_program_that_reported_a_failure_is_an_error_result_test() {
  // `report.failure` is the program's own controlled failure: something
  // for the model to react to, so `is_error`, but not a harness fault.
  let outcome =
    call(
      scripted(
        ran(codemode.Errored(
          message: "the sweep did not settle",
          details: msgpack.StringValue("proc.run refused"),
        )),
      ),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  assert string.contains(text_of(outcome), "the sweep did not settle")
  assert string.contains(text_of(outcome), "proc.run refused")
  let assert Some(json.Object(fields)) = outcome.details
    as "a failed program must carry structured details"
  assert list.contains(fields, #("status", json.String("program_failed")))
}

// --- a program that was refused before it ran ------------------------------

pub fn a_vetting_rejection_names_the_rule_and_the_import_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.VetRejected([
          codemode.Rejection(
            rule: codemode.ImportNotAllowed,
            detail: "`gleam/io` is not an allowed import",
            location: codemode.SourceSpan(start: 0, end: 14),
          ),
        ]),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("import gleam/io"))],
    )
  assert outcome.is_error
  let text = text_of(outcome)
  // Everything a repair needs: the rule, the offending import, where it
  // sits, and the allowlist it was judged against.
  assert string.contains(text, "import not allowed")
  assert string.contains(text, "gleam/io")
  assert string.contains(text, "[bytes 0-14]")
  assert string.contains(text, "cap/report")
  assert string.contains(text, "submit it again")
  let assert Some(json.Object(fields)) = outcome.details
    as "a rejection must carry structured details"
  assert list.contains(fields, #("status", json.String("vetting_rejected")))
  assert list.contains(fields, #(
    "rejections",
    json.Array([
      json.Object([
        #("rule", json.String("import_not_allowed")),
        #("detail", json.String("`gleam/io` is not an allowed import")),
        #("start", json.Int(0)),
        #("end", json.Int(14)),
      ]),
    ]),
  ))
  assert list.contains(fields, #(
    "allowed_imports",
    json.Array(list.map(list.sort(allowlist, string.compare), json.String)),
  ))
}

pub fn every_violation_is_listed_in_one_pass_test() {
  // Vetting collects every violation rather than stopping at the first,
  // and the tool must not throw the rest away: one round trip per rule is
  // exactly what in-band repair exists to avoid.
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.VetRejected([
          codemode.Rejection(
            rule: codemode.ImportNotAllowed,
            detail: "`gleam/io` is not an allowed import",
            location: codemode.Unlocated,
          ),
          codemode.Rejection(
            rule: codemode.NoForeignInterface,
            detail: "an attribute on the function `escape`",
            location: codemode.SourceSpan(start: 40, end: 61),
          ),
        ]),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  let text = text_of(outcome)
  assert string.contains(text, "2 rules were broken")
  assert string.contains(text, "gleam/io")
  assert string.contains(text, "foreign interface")
  assert string.contains(text, "escape")
  // An unlocated rejection names no offsets rather than inventing them.
  assert !string.contains(text, "[bytes ]")
}

pub fn a_parse_error_points_at_a_byte_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.VetRejected([
          codemode.Rejection(
            rule: codemode.Unparseable,
            detail: "unexpected token",
            location: codemode.SourcePoint(byte_offset: 12),
          ),
        ]),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("pub fn main( {"))],
    )
  assert string.contains(text_of(outcome), "does not parse")
  assert string.contains(text_of(outcome), "[byte 12]")
  // Nothing about a malformed program is an allowlist problem, so the
  // allowlist is not pasted into the answer.
  assert !string.contains(text_of(outcome), "the imports a program may use")
}

// --- a program that did not compile ----------------------------------------

pub fn a_compile_error_comes_back_as_readable_text_test() {
  let diagnostics =
    "error: Type mismatch\n  ┌─ src/loom_program.gleam:5:20\n  │\n"
    <> "5 │   proc.run(proc.command(\"not-an-argv\"))\n"
    <> "Expected type:\n    List(String)\nFound type:\n    String\n"
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.CompileFailed(codemode.BuildRejected(diagnostics:)),
        enforcement: codemode.Enforcement(
          build: codemode.Enforced(
            applied: ["bwrap"],
            skipped: [],
            degraded: False,
          ),
          node: codemode.Unreported("the program did not compile"),
        ),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  // The compiler's own words, verbatim: the cheapest precise signal in
  // the pipeline, and the model can act on it directly.
  assert string.contains(text_of(outcome), "Type mismatch")
  assert string.contains(text_of(outcome), "List(String)")
  assert string.contains(text_of(outcome), diagnostics)
  assert string.contains(text_of(outcome), "did not run")
  // The tool description owns the warning rule; the result does not repeat it.
  assert !string.contains(text_of(outcome), "warnings also fail the build")
  let assert Some(json.Object(fields)) = outcome.details
    as "a compile failure must carry structured details"
  assert list.contains(fields, #("status", json.String("compile_failed")))
  assert list.contains(fields, #("kind", json.String("build_rejected")))
  assert list.contains(fields, #("detail", json.String(diagnostics)))
}

pub fn a_compile_error_about_a_capability_says_which_reference_to_read_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.CompileFailed(codemode.BuildRejected(
          diagnostics: "error: Unknown module value\n5 │   proc.runn(x)\n",
        )),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert string.contains(
    text_of(outcome),
    "\nsee fs_read cap://proc for its types, functions and error helpers\n",
  )
}

pub fn a_compile_error_about_an_unknown_value_suggests_the_right_module_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.CompileFailed(codemode.BuildRejected(
          diagnostics: "error: Unknown module value\n"
          <> "The module `cap/proc` does not have a `int_to_string` value.\n",
        )),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert string.contains(
    text_of(outcome),
    "\n`int_to_string`: maybe `int.to_string` from gleam/int (unchecked)\n",
  )
}

pub fn removed_imports_are_told_on_success_and_on_failure_test() {
  let note = "removed unused import gleam/int (line 3)"

  // A program that ran after the harness removed an import says so.
  let ran_outcome =
    call(
      scripted(
        codemode.Execution(
          ..ran(codemode.Completed(msgpack.StringValue("done"))),
          edits: [note],
        ),
      ),
      [#("program", json.String("..."))],
    )
  assert string.contains(text_of(ran_outcome), "done\n" <> note)
  let assert Some(json.Object(fields)) = ran_outcome.details
  assert list.contains(fields, #("edits", json.Array([json.String(note)])))

  // A program whose rebuild still failed says so too, and says whose line
  // numbers the diagnostics use.
  let failed_outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.CompileFailed(codemode.BuildRejected(
          diagnostics: "error: Type mismatch",
        )),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [note],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert string.contains(text_of(failed_outcome), "Type mismatch\n" <> note)
  assert string.contains(
    text_of(failed_outcome),
    "the line numbers in the diagnostics are for the program after",
  )

  // And a program the harness did not touch says nothing of the kind.
  let untouched =
    call(scripted(ran(codemode.Completed(msgpack.StringValue("done")))), [
      #("program", json.String("...")),
    ])
  assert !string.contains(text_of(untouched), "removed unused import")
  let assert Some(json.Object(untouched_fields)) = untouched.details
  assert !has_key(untouched_fields, "edits")
}

pub fn a_compile_error_about_no_capability_adds_no_reference_line_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.CompileFailed(codemode.BuildRejected(
          diagnostics: "warning: Unused variable `count`\n",
        )),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert !string.contains(text_of(outcome), "fs_read cap://")
}

pub fn a_failed_capability_call_says_which_reference_to_read_test() {
  let failed_proc =
    call_record.CallLog(..some_calls(), items: [
      call_record.CallRecord(
        cap: "proc.run",
        args: None,
        status: call_record.CallFailed,
        error: Some("policy"),
        start_ms: 3,
        duration_ms: 0,
      ),
    ])
  let outcome =
    call(
      scripted(
        codemode.Execution(
          ..ran(codemode.Errored("no", msgpack.NilValue)),
          calls: failed_proc,
        ),
      ),
      [#("program", json.String("..."))],
    )
  assert string.contains(
    text_of(outcome),
    "\nsee fs_read cap://proc for its types, functions and error helpers\n",
  )

  // A program that completed despite the failed call handled it itself, so
  // it gets no hint.
  let completed =
    call(
      scripted(
        codemode.Execution(
          ..ran(codemode.Completed(msgpack.NilValue)),
          calls: failed_proc,
        ),
      ),
      [#("program", json.String("..."))],
    )
  assert !string.contains(text_of(completed), "fs_read cap://")

  // The shared fixture's failed call is `fs.read`, and this offer does not
  // admit `cap/fs`, so a reference the host would refuse is never named.
  let unadmitted =
    call(scripted(with_calls(ran(codemode.Completed(msgpack.NilValue)))), [
      #("program", json.String("...")),
    ])
  assert !string.contains(text_of(unadmitted), "fs_read cap://")
}

pub fn a_build_that_could_not_run_is_not_blamed_on_the_program_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.CompileFailed(codemode.BuildUnavailable(
          reason: "the helper pool is empty",
        )),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  assert string.contains(text_of(outcome), "could not run")
  assert string.contains(text_of(outcome), "the helper pool is empty")
  assert !string.contains(text_of(outcome), "did not compile")
}

// --- a program that ran out of road ----------------------------------------

pub fn a_deadline_says_what_died_and_how_to_fix_it_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.RunFailed(codemode.DeadlineExceeded),
        enforcement: codemode.Enforcement(
          build: enforced(),
          node: codemode.Enforced(
            applied: ["bwrap"],
            skipped: [],
            degraded: False,
          ),
        ),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  assert string.contains(text_of(outcome), "wall budget")
  assert string.contains(text_of(outcome), "within_ms")
  let assert Some(json.Object(fields)) = outcome.details
    as "a run failure must carry structured details"
  assert list.contains(fields, #("status", json.String("run_failed")))
  assert list.contains(fields, #("kind", json.String("deadline_exceeded")))
}

// --- what actually ran -----------------------------------------------------

pub fn an_unreported_jail_is_never_implied_test() {
  // The result must not read as though the program was confined when no
  // helper said so.
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.Ran(
          outcome: codemode.Completed(msgpack.StringValue("done")),
          manifest_hash: "sha256-abc",
        ),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  let text = text_of(outcome)
  // Neither stage is passed over in silence, and neither reads as
  // confined: each says it made no report, and why.
  assert string.contains(text, "the hermetic build made NO enforcement report")
  assert string.contains(text, "the satellite node made NO enforcement report")
  assert string.contains(text, "not a claim that it was confined")
  assert !string.contains(text, "enforced [")
  let assert Some(json.Object(fields)) = outcome.details
    as "a run must carry structured details"
  assert list.contains(fields, #(
    "sandbox",
    json.Object([
      #(
        "build",
        json.Object([
          #("reported", json.Bool(False)),
          #("reason", json.String("nothing was dispatched")),
        ]),
      ),
      #(
        "node",
        json.Object([
          #("reported", json.Bool(False)),
          #("reason", json.String("nothing was dispatched")),
        ]),
      ),
    ]),
  ))
}

pub fn a_healthy_run_names_both_jailed_stages_test() {
  // Issue #5's acceptance, at the seam the model reads: a run that went
  // all the way through says what confined the build *and* what confined
  // the node. Neither is inferred from the other's silence.
  let outcome =
    call(scripted(ran(codemode.Completed(msgpack.StringValue("done")))), [
      #("program", json.String("...")),
    ])
  let text = text_of(outcome)
  // Identical stages are stated once, in the compact form.
  assert string.contains(
    text,
    "sandbox: build and node enforced [bwrap, seccomp-net] (full report in details).",
  )
  assert !string.contains(text, "NO enforcement report")
  assert !string.contains(text, "DEGRADED")
}

pub fn sandbox_layers_render_by_name_and_identical_stages_once_test() {
  // The applied layer carries parameters and the skipped ones carry reasons;
  // the model-facing line keeps only names. The build and node differ in a
  // parameter but not in a name, so they are one statement.
  let build =
    codemode.Enforced(
      applied: ["seatbelt", "seatbelt-fs:rw=4,mask=18,plan=7d60", "rlimit-cpu"],
      skipped: [
        "rlimit-address-space: invalid argument; mem_bytes was NOT applied",
        "darwin-process-lifecycle: macOS has no PID namespace",
      ],
      degraded: True,
    )
  let node =
    codemode.Enforced(
      applied: ["seatbelt", "seatbelt-fs:rw=5,mask=18,plan=beef", "rlimit-cpu"],
      skipped: [
        "rlimit-address-space: other reason",
        "darwin-process-lifecycle: other reason",
      ],
      degraded: True,
    )
  let text =
    codemode.sandbox_text(execution_with(codemode.Enforcement(build:, node:)))
  assert text
    == "sandbox: build and node enforced [seatbelt, seatbelt-fs, rlimit-cpu]; "
    <> "DEGRADED, skipped [rlimit-address-space, darwin-process-lifecycle] "
    <> "(full report in details)."
}

pub fn stages_that_differ_by_name_render_separately_test() {
  let build = enforced()
  let node =
    codemode.Enforced(
      applied: ["bwrap"],
      skipped: ["landlock: unavailable"],
      degraded: True,
    )
  assert codemode.sandbox_text(
      execution_with(codemode.Enforcement(build:, node:)),
    )
    == "sandbox: the hermetic build enforced [bwrap, seccomp-net]; "
    <> "the satellite node enforced [bwrap], DEGRADED, skipped [landlock] "
    <> "(full report in details)."
}

pub fn an_unreported_stage_is_never_presented_as_confined_test() {
  // The honesty rule: a stage that made no report says so verbatim, even when
  // the other stage reported, and is never merged with it.
  let text =
    codemode.sandbox_text(
      execution_with(codemode.Enforcement(
        build: enforced(),
        node: codemode.Unreported("the node died"),
      )),
    )
  assert string.contains(
    text,
    "the hermetic build enforced [bwrap, seccomp-net]",
  )
  assert string.contains(
    text,
    "the satellite node made NO enforcement report (the node died), "
      <> "which is not a claim that it was confined",
  )
  assert !string.contains(text, "build and node")
}

fn execution_with(enforcement: codemode.Enforcement) -> codemode.Execution {
  codemode.Execution(
    result: codemode.Ran(
      outcome: codemode.Completed(msgpack.StringValue("done")),
      manifest_hash: "sha256-abc",
    ),
    enforcement:,
    refusal: codemode.NothingRefused,
    calls: call_record.empty(),
    edits: [],
    last_failure: None,
  )
}

pub fn a_degraded_stage_says_so_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.Ran(
          outcome: codemode.Completed(msgpack.StringValue("done")),
          manifest_hash: "sha256-abc",
        ),
        enforcement: codemode.Enforcement(
          build: enforced(),
          node: codemode.Enforced(
            applied: ["bwrap"],
            skipped: ["landlock: unavailable"],
            degraded: True,
          ),
        ),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  let text = text_of(outcome)
  assert string.contains(text, "the satellite node enforced [bwrap]")
  assert string.contains(text, "DEGRADED")
  // A layer the kernel skipped is named as skipped. It must never appear
  // inside the list of layers that were enforced — the reader would take
  // it for one. The reason stays in the details, not the line.
  assert string.contains(text, "skipped [landlock]")
  assert !string.contains(text, "unavailable")
  assert !string.contains(text, "enforced [bwrap, landlock")
  let assert Some(json.Object(fields)) = outcome.details
    as "a run must carry structured details"
  assert list.contains(fields, #(
    "sandbox",
    json.Object([
      #(
        "build",
        json.Object([
          #("reported", json.Bool(True)),
          #(
            "enforced",
            json.Array([json.String("bwrap"), json.String("seccomp-net")]),
          ),
          #("skipped", json.Array([])),
          #("degraded", json.Bool(False)),
        ]),
      ),
      #(
        "node",
        json.Object([
          #("reported", json.Bool(True)),
          #("enforced", json.Array([json.String("bwrap")])),
          #("skipped", json.Array([json.String("landlock: unavailable")])),
          #("degraded", json.Bool(True)),
        ]),
      ),
    ]),
  ))
}

// --- identity and arguments ------------------------------------------------

pub fn the_execution_runs_under_the_callers_coordinates_test() {
  // The whole point: the pipeline is handed the driver's own `{op_id,
  // step_id}`, which is the identity the broker pools budget under. A
  // freshly minted one would mint a second budget and put the execution
  // beyond the reach of the operation's abort.
  let ctx = ctx_for("turn-9:tools")
  let outcome =
    codemode.tool_for(echoing()).run(
      ctx,
      json.Object([#("program", json.String("pub fn main() { todo }"))]),
    )
  let assert Some(json.Object(fields)) = outcome.details
    as "the echoing seam must answer with a value"
  let assert Ok(json.Object(echoed)) = list.key_find(fields, "value")
    as "the echo must be a map"
  assert list.contains(echoed, #(
    "op",
    json.String(ids.op_id_to_string(ctx.op_id)),
  ))
  assert list.contains(echoed, #("step", json.String("turn-9:tools")))
  assert list.contains(echoed, #("strand", json.String("main")))
  assert list.contains(echoed, #("workspace", json.String(ctx.workspace)))
  // And the program crossed unaltered.
  assert list.contains(echoed, #(
    "source",
    json.String("pub fn main() { todo }"),
  ))
}

pub fn the_budget_defaults_and_clamps_test() {
  let assert Ok(json.Object(defaulted)) =
    echoed_value([
      #("program", json.String("...")),
    ])
    as "the echo must be a map"
  assert list.contains(defaulted, #("within_ms", json.Int(300_000)))
  let assert Ok(json.Object(clamped)) =
    echoed_value([
      #("program", json.String("...")),
      #("within_ms", json.Int(99_000_000)),
    ])
    as "the echo must be a map"
  assert list.contains(clamped, #("within_ms", json.Int(900_000)))
  let assert Ok(json.Object(floored)) =
    echoed_value([
      #("program", json.String("...")),
      #("within_ms", json.Int(-1)),
    ])
    as "the echo must be a map"
  assert list.contains(floored, #("within_ms", json.Int(1)))
}

fn echoed_value(args: List(#(String, json.JsonValue))) {
  echoed_over(codemode.one_seam(workspace_offer()), args)
}

fn echoed_over(seams: codemode.Seams, args: List(#(String, json.JsonValue))) {
  let outcome = call(echoing_over(seams), args)
  let assert Some(json.Object(fields)) = outcome.details
    as "the echoing seam must answer with a value"
  list.key_find(fields, "value")
}

pub fn an_empty_program_never_reaches_the_seam_test() {
  // A seam that would crash if called proves the refusal happens here.
  let exploding =
    codemode.CodeMode(
      ..scripted(ran(codemode.Completed(msgpack.NilValue))),
      submit: fn(_submission) {
        panic as "an empty program must not reach the pipeline"
      },
    )
  let outcome = call(exploding, [#("program", json.String("   \n  "))])
  assert outcome.is_error
  assert string.contains(text_of(outcome), "must not be empty")
}

pub fn bad_arguments_are_an_in_band_refusal_test() {
  let outcome = call(echoing(), [#("within_ms", json.Int(5))])
  assert outcome.is_error
  assert string.contains(
    text_of(outcome),
    "exactly one of `program` or `program_path` is required",
  )
}

// --- which seam a submission is judged against -----------------------------

pub fn a_model_named_seam_reaches_the_pipeline_test() {
  // The point of the argument: the seam the model asked for is the seam
  // the pipeline is told to judge and route under. Nothing infers it from
  // the program's imports, which would make the description a lie.
  let assert Ok(json.Object(orchestrating)) =
    echoed_over(both_seams(), [
      #("program", json.String("...")),
      #("seam", json.String("orchestration")),
    ])
    as "the echo must be a map"
  assert list.contains(orchestrating, #("seam", json.String("orchestration")))
  // And a submission that names none gets the host's default.
  let assert Ok(json.Object(defaulted)) =
    echoed_over(both_seams(), [#("program", json.String("..."))])
    as "the echo must be a map"
  assert list.contains(defaulted, #("seam", json.String("workspace")))
}

pub fn a_rejection_names_the_seam_it_was_judged_against_test() {
  // A model that asked for one seam and read a refusal that could have
  // come from either cannot tell a program it must repair from a
  // submission it must re-aim. So the refusal names the seam, and the
  // allowlist it prints is that seam's — not the host's default's.
  let refusal =
    codemode.Execution(
      result: codemode.VetRejected([
        codemode.Rejection(
          rule: codemode.ImportNotAllowed,
          detail: "`cap/proc` is not an allowed import",
          location: codemode.SourceSpan(start: 0, end: 16),
        ),
      ]),
      enforcement: nothing_ran(),
      refusal: codemode.NothingRefused,
      calls: call_record.empty(),
      edits: [],
      last_failure: None,
    )
  let outcome =
    call(scripted_over(both_seams(), refusal), [
      #("program", json.String("import cap/proc")),
      #("seam", json.String("orchestration")),
    ])
  assert outcome.is_error
  let text = text_of(outcome)
  assert string.contains(text, "judged against the `orchestration` seam")
  assert string.contains(text, "on the `orchestration` seam are:")
  assert string.contains(text, "cap/strand")
  // The other seam's own module must not appear in an allowlist the
  // program was not judged against.
  assert !string.contains(text, "cap/proc,")
  let assert Some(json.Object(fields)) = outcome.details
    as "a rejection must carry structured details"
  assert list.contains(fields, #("seam", json.String("orchestration")))
  assert list.contains(fields, #(
    "allowed_imports",
    json.Array(list.map(
      list.sort(orchestration_allowlist, string.compare),
      json.String,
    )),
  ))
}

pub fn a_workspace_submission_is_judged_against_the_workspace_seam_test() {
  // The same refusal on the same host, aimed the other way.
  let refusal =
    codemode.Execution(
      result: codemode.VetRejected([
        codemode.Rejection(
          rule: codemode.ImportNotAllowed,
          detail: "`cap/strand` is not an allowed import",
          location: codemode.Unlocated,
        ),
      ]),
      enforcement: nothing_ran(),
      refusal: codemode.NothingRefused,
      calls: call_record.empty(),
      edits: [],
      last_failure: None,
    )
  let outcome =
    call(scripted_over(both_seams(), refusal), [
      #("program", json.String("import cap/strand")),
      #("seam", json.String("workspace")),
    ])
  let text = text_of(outcome)
  assert string.contains(text, "judged against the `workspace` seam")
  assert string.contains(text, "on the `workspace` seam are:")
  assert string.contains(text, "cap/proc")
  let assert Some(json.Object(fields)) = outcome.details
    as "a rejection must carry structured details"
  assert list.contains(fields, #("seam", json.String("workspace")))
  assert list.contains(fields, #(
    "allowed_imports",
    json.Array(list.map(list.sort(allowlist, string.compare), json.String)),
  ))
}

pub fn a_seam_this_host_does_not_serve_never_reaches_the_pipeline_test() {
  // Refused in the shell, naming what is on offer. Quietly judging the
  // program against the other seam would be either a refusal the model
  // cannot act on or a widening nobody chose, depending on which way the
  // mistake ran.
  let exploding =
    codemode.CodeMode(
      ..scripted(ran(codemode.Completed(msgpack.NilValue))),
      submit: fn(_submission) {
        panic as "an unserved seam must not reach the pipeline"
      },
    )
  let outcome =
    call(exploding, [
      #("program", json.String("import cap/strand")),
      #("seam", json.String("orchestration")),
    ])
  assert outcome.is_error
  assert string.contains(text_of(outcome), "`seam` must be one of: workspace")
}

pub fn the_choice_costs_nothing_where_there_is_no_choice_test() {
  // The description and the schema are the byte prefix of the provider's
  // cached region, paid on every request of every strand. A host serving
  // one seam therefore renders exactly what it rendered before seams were
  // selectable: one import list, and no argument for a decision its model
  // cannot make.
  let alone = codemode.tool_for(echoing())
  assert string.contains(alone.description, "Imports are restricted to:")
  assert !string.contains(alone.description, "named by `seam`")
  assert !string.contains(json.to_string(alone.schema), "\"seam\"")

  let both = codemode.tool_for(echoing_over(both_seams()))
  assert string.contains(both.description, "named by `seam`")
  assert string.contains(both.description, "defaulting to `workspace`")
  assert string.contains(both.description, "`orchestration` adds imports:")
  assert string.contains(both.description, "strand.spawn")
  // The shared subset is stated once rather than in both lists — the two
  // seams differ in their `cap/*` modules and nothing else, and a model
  // handed two long lists to diff is being charged for the duplicate.
  assert occurrences(both.description, "gleam/int") == 1
  assert string.contains(
    both.description,
    "Every seam also allows: cap/report, gleam/int",
  )
  assert string.contains(json.to_string(both.schema), "\"orchestration\"")
}

fn occurrences(haystack: String, needle: String) -> Int {
  list.length(string.split(haystack, needle)) - 1
}

pub fn a_parse_rejection_does_not_claim_an_obsolete_dialect_gap_test() {
  // The vetter now accepts Gleam's labelled-argument shorthand. Keeping the
  // old workaround in the rejection would teach models to avoid valid house
  // style even though the parser boundary no longer requires that sacrifice.
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.VetRejected([
          codemode.Rejection(
            rule: codemode.Unparseable,
            detail: "unexpected token",
            location: codemode.SourcePoint(byte_offset: 61),
          ),
        ]),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert string.contains(text_of(outcome), "unexpected token")
  assert !string.contains(text_of(outcome), "Label shorthand")
  assert !string.contains(codemode.description(echoing()), "shorthand")
}

// --- the tool's own contract -----------------------------------------------

pub fn the_tool_is_replay_never_and_exclusive_test() {
  // Both are load-bearing. A program's capability calls are arbitrary
  // external effects with no minted identifier to reconcile onto, so a
  // crash must synthesize an interrupted result rather than run it twice;
  // and the broker pools budget per `{op_id, step_id}`, so a concurrent
  // call in the same step would open that ledger with its own budget —
  // and a satellite needs two outstanding effects to exist at all.
  let made = codemode.tool_for(echoing())
  assert made.name == codemode.tool_name
  assert made.replay == tool.Never
  assert made.execution_mode == tool.Exclusive
}

pub fn the_description_states_the_real_allowlist_test() {
  // Read off the seam rather than copied, so the sentence the model is
  // charged for on every request cannot drift from the policy the program
  // is judged against.
  let described = codemode.description(echoing())
  list.each(allowlist, fn(module) {
    assert string.contains(described, module)
  })
  assert string.contains(described, "proc.run")
  assert string.contains(described, "report.Outcome")
}

pub fn the_requirements_ask_for_the_workspace_and_nothing_else_test() {
  let wanted = codemode.requirements("/work")
  assert wanted.writable_roots == ["/work"]

  // The Gleam and Erlang toolchains live outside the workspace, and this
  // tool does not name them: the pipeline's own clearances do, against a
  // session base that carries the regions as mounts.
  assert wanted.readable_roots == []
  assert wanted.network == policy.NetworkOff
}

// --- the prelude signatures in the description -----------------------------

pub fn the_description_indexes_types_and_discovery_returns_signatures_test() {
  // The cached description gives a model the import map and record shapes.
  // One virtual read supplies the full signature before compilation.
  let described = codemode.description(echoing())
  assert string.contains(described, "### cap/proc")
  assert string.contains(described, "### cap/report")
  assert !string.contains(described, "pub fn run(Command)")
  let assert Ok(surface) =
    codemode.cap_scheme(echoing()).read(ctx_for("discovery"), "proc")
  assert string.contains(
    surface,
    "pub fn run(Command) -> Result(Output, ProcError)",
  )
  // The record a signature returns, not only the signature: a program
  // that cannot name `stdout` cannot read the output it just paid for.
  assert string.contains(described, "stdout: String")
  // And the labelled/positional convention the rendering depends on is
  // stated rather than left to be guessed at.
  assert string.contains(described, "`label: Type` is labelled")
}

pub fn cap_discovery_obeys_the_offered_seam_allowlist_test() {
  let mode = echoing_over(codemode.one_seam(workspace_offer()))
  let scheme = codemode.cap_scheme(mode)
  let ctx = ctx_for("discovery")
  let assert Ok(index) = scheme.read(ctx, "")
  assert string.contains(index, "cap/proc:")
  assert !string.contains(index, "cap/strand:")
  assert scheme.read(ctx, "strand")
    == Error(fs.NotFound(what: "prelude module `cap/strand`"))
  assert scheme.read(ctx, "runtime")
    == Error(fs.NotFound(what: "prelude module `cap/runtime`"))
}

pub fn the_signatures_never_advertise_a_module_the_seam_refuses_test() {
  // `gleam export package-interface` reports eleven modules and the two
  // seams admit ten between them: `cap/runtime`, the satellite's trusted
  // boot runtime, is on neither allowlist. Advertising it would be a map
  // to the forbidden — the model would write against something vetting
  // rejects and read a refusal it has no way to understand.
  //
  // The first assertion is what keeps the second from being vacuous: the
  // generated artifact does carry `cap/runtime`, so its absence from the
  // description is the allowlist filter working rather than an empty
  // input.
  let carried =
    list.any(prelude.surfaces, fn(entry) { entry.0 == "cap/runtime" })
  assert carried

  let served = [
    codemode.description(echoing()),
    codemode.description(echoing_over(codemode.one_seam(orchestration_offer()))),
    codemode.description(echoing_over(both_seams())),
  ]
  list.each(served, fn(described) {
    assert !string.contains(described, "### cap/runtime")
    assert !string.contains(described, "pub fn boot(")
  })
}

pub fn an_orchestration_only_host_renders_no_workspace_signatures_test() {
  // An orchestration-only host pays for `cap/strand` and `cap/report` and
  // for none of the other nine. These bytes are the prefix of the
  // provider's cached head, so a module rendered for a seam this host
  // does not serve is paid for on every request of every strand for the
  // life of the session, to describe something no submission can use.
  let described =
    codemode.description(echoing_over(codemode.one_seam(orchestration_offer())))
  assert string.contains(described, "### cap/strand")
  assert string.contains(described, "### cap/report")
  assert !string.contains(described, "### cap/proc")
  assert !string.contains(described, "pub fn run(Command)")
  assert !string.contains(described, "### cap/fs")
}

pub fn a_single_seam_description_guides_batches_without_a_choice_test() {
  // Selection guidance applies to every host, while a host with one seam
  // pays for no prose asking it to choose an unavailable alternative.
  let described = codemode.description(echoing())
  let before =
    "Run a Gleam program in a jailed satellite; only its returned result "
    <> "enters the conversation. Use it for any batch of "
    <> "git/gh queries or checks you can list now, including the first round "
    <> "of an investigation: one program runs every probe and returns every "
    <> "result. Judge between programs, not between commands. "
    <> "Write `pub fn main() -> report.Outcome`, returning `report.text(...)` "
    <> "or `report.value(...)`. Filter internally; return relevant facts, "
    <> "paths and failures. Supply exactly one of `program` (inline source) "
    <> "or `program_path` (a source file loaded once after read authorization). "
    <> "This is Gleam: import each stdlib module you use, one `import` line "
    <> "per module; match on a `Result` with `case` (`Ok(x) -> ...`, "
    <> "`Error(e) -> ...`) rather than reading a field off it; join strings "
    <> "with `<>`, there is no `+` on strings; group with `{ }`, not "
    <> "parentheses; use `case`, there is no `if`; no semicolons. Names "
    <> "models guess wrong: `int.to_string`, not `string.from_int`. "
    <> "Imports are restricted to: cap/proc, "
    <> "cap/report, gleam/int. `@external` is refused. Capabilities "
    <> "serviced today: proc.run; the other `cap/*` modules compile but "
    <> "answer unsupported_cap. Compile errors and refusals include "
    <> "diagnostics. Warnings fail the build, except that when the only "
    <> "diagnostics are unused imports, arguments or bindings the harness "
    <> "removes or underscores them, builds once more, and lists each edit in "
    <> "the result; an underscored `let` or `use` binding usually means the "
    <> "program forgot to use a value. Use qualified stdlib functions "
    <> "(string.contains, int.to_string) rather than writing replacement "
    <> "helpers. On a compile failure, repair the named lines and keep the "
    <> "rest. If a program fails at runtime, fix it and run it again; do not "
    <> "move its remaining probes to other tools. "
  assert string.starts_with(described, before)
  // And no word about a seam anywhere in the prose it pays for, which is
  // the half of the sentence this host controls. The signature blocks
  // below carry the prelude's own doc comments verbatim, so what they say
  // is `packages/cap`'s business rather than this rendering's.
  let assert [prose, ..] = string.split(described, "Each importable module")
  assert !string.contains(prose, "seam")
}

pub fn full_mode_description_advertises_composition_once_test() {
  let described = codemode.description(echoing_over(both_full_seams()))
  assert string.contains(
    described,
    "combine workspace effects and child operations",
  )
  assert string.contains(
    described,
    "Workspace and orchestration admit the same",
  )
  assert string.contains(described, "cap/fs")
  assert string.contains(described, "cap/strand")
  assert string.contains(described, "workflow.step")
  assert occurrences(described, "### cap/strand") == 1
  assert occurrences(described, "### cap/fs") == 1
  assert !string.contains(described, "adds imports:")
}

pub fn generated_surface_shared_by_full_modes_is_rendered_once_test() {
  let shared = "### cap/mcp/github\n\npub fn issues()"
  let full = both_full_seams()
  let workspace = codemode.SeamOffer(..full.default, extra_surfaces: [shared])
  let assert [other] = full.alternates
  let orchestration = codemode.SeamOffer(..other, extra_surfaces: [shared])
  let described =
    codemode.description(
      echoing_over(
        codemode.Seams(default: workspace, alternates: [orchestration]),
      ),
    )
  assert occurrences(described, "### cap/mcp/github") == 1
  assert !string.contains(described, "pub fn issues()")
  assert string.contains(described, "## On every seam")
}

pub fn a_generated_surface_is_rendered_after_the_committed_ones_test() {
  // A `cap/mcp/<server>` façade is generated from one host's configured
  // server (issue #106), so it can never be in the committed artifact
  // `make gen-prelude` produces. It is rendered the same way and read
  // the same way; only where the bytes came from differs.
  let generated = "### cap/mcp/github\n\npub fn create_issue(title: String)"
  let offer =
    codemode.SeamOffer(..workspace_offer(), extra_surfaces: [generated])
  let described = codemode.description(echoing_over(codemode.one_seam(offer)))
  assert string.contains(described, "### cap/mcp/github")
  assert !string.contains(described, "pub fn create_issue")
  let mode = echoing_over(codemode.one_seam(offer))
  assert codemode.cap_scheme(mode).read(ctx_for("discovery"), "mcp/github")
    == Ok(generated)
  // After the committed blocks, not instead of them.
  let assert [_before, after] = string.split(described, "### cap/mcp/github")
    as "the generated block appears exactly once"
  assert !string.contains(after, "### cap/proc")
  assert string.contains(described, "### cap/proc")
}

pub fn sql_capture_guidance_depends_on_its_own_offer_test() {
  let sql_only =
    codemode.SeamOffer(
      ..workspace_offer(),
      allowed_imports: ["cap/lsp_sql"],
      serviced_caps: ["lsp.snapshot"],
    )
  let described =
    codemode.description(echoing_over(codemode.one_seam(sql_only)))
  assert string.contains(described, "bounded observation once")
  assert !string.contains(described, "### cap/lsp\n")
  let closed = [
    codemode.SeamOffer(..sql_only, allowed_imports: []),
    codemode.SeamOffer(..sql_only, serviced_caps: []),
  ]
  list.each(closed, fn(offer) {
    assert !string.contains(
      codemode.description(echoing_over(codemode.one_seam(offer))),
      "bounded observation once",
    )
  })
}

pub fn lsp_supplements_extend_the_existing_api_without_shadowing_test() {
  let supplement =
    "### cap/lsp\n\nInstalled language guidance.\nFirst profile. Second sentence.\nLast profile."
  let offer =
    codemode.SeamOffer(
      ..workspace_offer(),
      allowed_imports: ["cap/lsp"],
      extra_surfaces: [supplement],
    )
  let mode = echoing_over(codemode.one_seam(offer))
  let described = codemode.description(mode)
  assert occurrences(described, "### cap/lsp\n") == 1
  assert string.contains(described, "First profile. Second sentence.")
  assert string.contains(described, "Last profile.")
  let assert Ok(read) =
    codemode.cap_scheme(mode).read(ctx_for("discovery"), "lsp")
  assert occurrences(read, "### cap/lsp\n") == 1
  let assert [_api, notes] = string.split(read, "pub fn definition(Query)")
  assert string.contains(notes, "Installed language guidance.")
  let assert Ok(index) =
    codemode.cap_scheme(mode).read(ctx_for("discovery"), "")
  assert occurrences(index, "cap/lsp:") == 1

  // A fragment cannot admit the committed module on a closed offer.
  let closed = codemode.SeamOffer(..offer, allowed_imports: [])
  let closed_mode = echoing_over(codemode.one_seam(closed))
  assert !string.contains(
    codemode.description(closed_mode),
    "Installed language",
  )
  let assert Error(fs.NotFound(..)) =
    codemode.cap_scheme(closed_mode).read(ctx_for("discovery"), "lsp")
}

pub fn a_host_that_generated_nothing_renders_exactly_what_it_did_test() {
  // The empty list is the ordinary case, and it must cost nothing: an
  // empty block joined into the rendering would leave a stray blank line
  // in the provider's cached prefix on every host in the world.
  let with_none =
    codemode.description(
      echoing_over(codemode.one_seam(
        codemode.SeamOffer(..workspace_offer(), extra_surfaces: []),
      )),
    )
  assert with_none == codemode.description(echoing())
}

pub fn a_generated_surface_is_never_shared_between_seams_test() {
  // A generated module belongs to exactly the seam whose allowlist names
  // it, so it renders under that seam's heading and never under the
  // shared one — where it would read as a claim about the other seam
  // that no host makes.
  let generated = "### cap/mcp/github"
  let seams =
    codemode.Seams(
      default: codemode.SeamOffer(..workspace_offer(), extra_surfaces: [
        generated,
      ]),
      alternates: [orchestration_offer()],
    )
  let described = codemode.description(echoing_over(seams))
  let assert [_shared, workspace_and_after] =
    string.split(described, "## Only on the `workspace` seam")
    as "the workspace section is rendered"
  assert string.contains(workspace_and_after, generated)
  let assert [workspace, _orchestration] =
    string.split(workspace_and_after, "## Only on the `orchestration` seam")
    as "the orchestration section follows it"
  assert string.contains(workspace, generated)
}

pub fn two_seams_state_a_shared_module_once_test() {
  // The same split the import lists take, applied to the same lists:
  // `cap/report` is on both allowlists, so it is rendered once under a
  // shared heading rather than twice. Duplicating it would cost its whole
  // block a second time in the cached prefix and hand the model two
  // listings to reconcile.
  let described = codemode.description(echoing_over(both_seams()))
  assert occurrences(described, "### cap/report") == 1
  assert string.contains(described, "## On every seam")
  assert string.contains(described, "## Only on the `workspace` seam")
  assert string.contains(described, "## Only on the `orchestration` seam")
  assert string.contains(described, "### cap/proc")
  assert string.contains(described, "### cap/strand")
}

// The link that made every other widening test hypothetical. Grants are
// consumed for one call by the driver and land on the `Ctx`; `Request` is
// the only channel from there into the pipeline, so if this does not
// carry them the whole path is inert however well the far end threads
// them. It was, until it was wired.
pub fn a_request_carries_the_grants_this_call_was_approved_test() {
  let wanted = policy.GrantEnv(name: "LOOM_CAP_SOCK")
  let ctx = tool.Ctx(..ctx_for("turn-1:tools"), grants: [wanted])
  let built =
    codemode.request(
      echoing(),
      ctx,
      "pub fn main() { todo }",
      option.None,
      on: codemode.WorkspaceSeam,
    )
  assert built.grants == [wanted]
}

// And the ordinary case stays empty, so a widening is something an
// approval did rather than something the request shape hands out.
pub fn an_unapproved_request_carries_no_grants_test() {
  let built =
    codemode.request(
      echoing(),
      ctx_for("turn-1:tools"),
      "pub fn main() { todo }",
      option.None,
      on: codemode.WorkspaceSeam,
    )
  assert built.grants == []
}

// --- raising a refusal the pipeline could not raise itself (#97) ------------

// `code_mode` clears nothing through `Ctx.clear_call`: its clearances
// happen inside the code-mode pipeline, against the broker that pipeline
// holds. So a policy refusal there reached no escalation plane at all,
// and grants could be spent in the pipeline with nothing able to mint
// one. The shell's answer is `Ctx.raise_refusal` — raised once, for the
// whole submission — and these pin what it does with each answer.

const raised_grant = policy.GrantEnv(name: "LOOM_CAP_SOCK")

// A seam that refuses the run phase until the call carries the grant, and
// records every request that crossed it so a test can count executions
// rather than infer them.
fn widenable(crossings: Subject(List(policy.Grant))) -> codemode.CodeMode {
  codemode.CodeMode(
    background: None,
    submit: fn(submission) {
      case submission {
        Run(request) -> {
          process.send(crossings, request.grants)
          case list.contains(request.grants, raised_grant) {
            True ->
              Synchronous(codemode.Execution(
                result: codemode.Ran(
                  outcome: codemode.Completed(value: msgpack.StringValue(
                    "widened",
                  )),
                  manifest_hash: "sha256-widened",
                ),
                enforcement: jailed(),
                refusal: codemode.NothingRefused,
                calls: call_record.empty(),
                edits: [],
                last_failure: None,
              ))
            False -> Synchronous(run_refused())
          }
        }
        Launch(_) -> Admitted(Error("widenable seam has no launch"))
      }
    },
    seams: codemode.one_seam(workspace_offer()),
    default_within_ms: 300_000,
    max_within_ms: 900_000,
  )
}

// A seam that refuses however wide the call gets: what the second refusal
// after an approval looks like from the shell's side.
fn always_refusing(
  crossings: Subject(List(policy.Grant)),
) -> codemode.CodeMode {
  codemode.CodeMode(
    background: None,
    submit: fn(submission) {
      case submission {
        Run(request) -> {
          process.send(crossings, request.grants)
          Synchronous(run_refused())
        }
        Launch(_) -> Admitted(Error("always-refusing seam has no launch"))
      }
    },
    seams: codemode.one_seam(workspace_offer()),
    default_within_ms: 300_000,
    max_within_ms: 900_000,
  )
}

fn run_refused() -> codemode.Execution {
  codemode.Execution(
    result: codemode.RunFailed(codemode.StartFailed(
      reason: "the session base cannot host a satellite node",
    )),
    enforcement: nothing_ran(),
    refusal: codemode.RunRefused(
      denial: escalation.Denial(
        reason: "the session base cannot host a satellite node",
        source: escalation.PolicyDenial,
        wanted: [raised_grant],
      ),
      deadline_ms: 9000,
    ),
    calls: call_record.empty(),
    edits: [],
    last_failure: None,
  )
}

// A `Ctx` whose raise seam answers `answer` and reports what it was
// asked. The whole point of the seam is that the *host* decides, so a
// test drives it by being the host.
fn raising_ctx(
  answer: tool.Escalated,
  asked: Subject(tool.RaisedRefusal),
) -> Ctx {
  tool.Ctx(
    ..ctx_for("turn-1:tools"),
    raise_refusal: fn(refusal: tool.RaisedRefusal) {
      process.send(asked, refusal)
      answer
    },
  )
}

fn drained(inbox: Subject(a), taken: List(a)) -> List(a) {
  case process.receive(inbox, within: 0) {
    Error(Nil) -> list.reverse(taken)
    Ok(item) -> drained(inbox, [item, ..taken])
  }
}

fn submitted(seam: codemode.CodeMode, ctx: Ctx) -> tool.ToolOutcome {
  codemode.tool_for(seam).run(
    ctx,
    json.Object([#("program", json.String("pub fn main() { todo }"))]),
  )
}

pub fn a_run_refusal_is_raised_once_with_the_wanted_diff_test() {
  // Once for the whole submission, not once per clearance inside it: a
  // program makes many clearances, and a human asked about one of them
  // would be answering about something no client rendered. The consent
  // unit is the program, which is what the arguments are.
  let crossings = process.new_subject()
  let asked = process.new_subject()
  let _outcome =
    submitted(widenable(crossings), raising_ctx(tool.Settle, asked))
  let assert [refusal] = drained(asked, [])
    as "exactly one refusal must reach the host"
  assert refusal.denial.wanted == [raised_grant]
  assert refusal.deadline_ms == 9000
}

pub fn an_approval_re_executes_the_submission_once_test() {
  // Design §5.3 read literally: one re-execution under the widened
  // policy. The grants are *appended* to what the call already carried,
  // because a call can arrive holding an approval the driver consumed for
  // it a turn earlier and this one is a second grant for the same call,
  // not a replacement.
  let crossings = process.new_subject()
  let asked = process.new_subject()
  let outcome =
    submitted(
      widenable(crossings),
      raising_ctx(tool.Resume(grants: [raised_grant]), asked),
    )
  assert !outcome.is_error
  assert string.contains(text_of(outcome), "widened")
  // Twice, and no more: the refused attempt, then the approved one.
  assert drained(crossings, []) == [[], [raised_grant]]
  assert list.length(drained(asked, [])) == 1
}

pub fn a_settled_refusal_executes_once_and_stands_test() {
  // Nobody widened it — no plane, nobody attached, a denial, a window
  // that closed. The model reads the refusal the first execution
  // produced, and nothing ran a second time.
  let crossings = process.new_subject()
  let asked = process.new_subject()
  let outcome = submitted(widenable(crossings), raising_ctx(tool.Settle, asked))
  assert outcome.is_error
  assert string.contains(text_of(outcome), "could not start")
  assert drained(crossings, []) == [[]]
}

pub fn a_second_refusal_after_an_approval_stands_test() {
  // The retry is not a loop. If the widened policy still does not satisfy
  // the pipeline, the second refusal settles in band — it is not raised
  // again, which would let one want drive a human round the same question
  // for as long as the model kept submitting.
  let crossings = process.new_subject()
  let asked = process.new_subject()
  let outcome =
    submitted(
      always_refusing(crossings),
      raising_ctx(tool.Resume(grants: [raised_grant]), asked),
    )
  assert outcome.is_error
  assert string.contains(text_of(outcome), "could not start")
  assert drained(crossings, []) == [[], [raised_grant]]
  assert list.length(drained(asked, [])) == 1
}

pub fn an_execution_with_nothing_refused_never_asks_test() {
  // The common case, and the one that would be most expensive to get
  // wrong: a healthy execution must not put a question to anybody.
  let asked = process.new_subject()
  let outcome =
    submitted(
      scripted(ran(codemode.Completed(value: msgpack.StringValue("fine")))),
      raising_ctx(tool.Settle, asked),
    )
  assert !outcome.is_error
  assert drained(asked, []) == []
}

pub fn request_carries_the_callers_output_observer_test() {
  // The hermetic build is the longest jailed stage a terminal waits on,
  // so the request must hand the tool's observer down to it rather than
  // leaving the build to watch nothing.
  let observed = process.new_subject()
  let ctx =
    tool.Ctx(..ctx_for("turn-1:tools"), observe_output: fn(observed_tail) {
      process.send(observed, observed_tail)
    })
  let request =
    codemode.request(
      echoing(),
      ctx,
      "pub fn main() {}",
      option.None,
      on: codemode.WorkspaceSeam,
    )
  let seen =
    tool.OutputTail(stream: framing.Stdout, tail: "compiling", total_bytes: 9)
  request.observe_output(seen)
  assert process.receive(observed, 100) == Ok(seen)
}

// Keep the real submission's original source coordinate: the error belongs
// to the nested parenthesis, not the enclosing call or generated scaffolding.
pub fn a_parse_rejection_shows_the_submitted_line_and_caret_test() {
  let source = "pub fn main() {\n  float.to_string((10.0 -. 5.0) /. 5.0)\n}"
  let text = text_of(parse_failure_at(source, codemode.SourcePoint(34)))
  assert string.contains(text, "[byte 34]")
  assert string.contains(text, "submitted program:2:19")
  assert string.contains(text, "  2 |   float.to_string((10.0 -. 5.0) /. 5.0)")
  assert string.contains(text, "    |                   ^")
}

pub fn source_positions_use_utf8_bytes_and_keep_tabs_aligned_test() {
  // The multibyte comment shifts every later byte offset; the tab occupies
  // one source column and four display spaces, including before the caret.
  let source = "// café\r\n\tbad(\n"
  let text = text_of(parse_failure_at(source, codemode.SourcePoint(14)))
  assert string.contains(text, "submitted program:2:5")
  assert string.contains(text, "  2 |     bad(")
  assert string.contains(text, "    |        ^")
}

pub fn eof_and_span_locations_have_source_context_test() {
  let source = "pub fn main() {\n"
  let eof = text_of(parse_failure_at(source, codemode.SourcePoint(16)))
  assert string.contains(eof, "submitted program:2:1\n  2 | \n    | ^")
  let span = text_of(parse_failure_at(source, codemode.SourceSpan(4, 6)))
  assert string.contains(span, "[bytes 4-6]")
  assert string.contains(span, "submitted program:1:5")
}

pub fn unusable_source_locations_do_not_invent_coordinates_test() {
  // The mocked seam can supply a stale or malformed offset. Rendering keeps
  // its original refusal instead of crashing or pointing at unrelated text.
  let source = "é"
  list.each(
    [
      codemode.SourcePoint(-1),
      codemode.SourcePoint(1),
      codemode.SourcePoint(3),
      codemode.Unlocated,
    ],
    fn(location) {
      let text = text_of(parse_failure_at(source, location))
      assert string.contains(text, "unexpected token")
      assert !string.contains(text, "submitted program:")
    },
  )
}

pub fn long_source_lines_are_clipped_around_the_error_test() {
  let source = string.repeat("a", 1000) <> "(" <> string.repeat("b", 1000)
  let text = text_of(parse_failure_at(source, codemode.SourcePoint(1000)))
  assert string.contains(text, "submitted program:1:1001")
  assert string.contains(text, "..." <> string.repeat("a", 60) <> "(")
  assert string.contains(text, string.repeat("b", 59) <> "...")
  assert string.length(text) < 600
}

fn parse_failure_at(
  source: String,
  location: codemode.Location,
) -> tool.ToolOutcome {
  call(
    scripted(codemode.Execution(
      result: codemode.VetRejected([
        codemode.Rejection(
          rule: codemode.Unparseable,
          detail: "unexpected token",
          location:,
        ),
      ]),
      enforcement: nothing_ran(),
      refusal: codemode.NothingRefused,
      calls: call_record.empty(),
      edits: [],
      last_failure: None,
    )),
    [#("program", json.String(source))],
  )
}

pub fn recipes_are_advertised_only_with_their_required_imports_test() {
  let workspace =
    codemode.SeamOffer(..workspace_offer(), allowed_imports: [
      "cap/fs",
      "cap/task",
      "cap/notes",
      "cap/report",
      "gleam/list",
      "gleam/result",
    ])
  let orchestration =
    codemode.SeamOffer(..orchestration_offer(), allowed_imports: [
      "cap/strand",
      "cap/notes",
      "cap/report",
      "gleam/list",
      "gleam/result",
    ])
  let both = codemode.Seams(default: workspace, alternates: [orchestration])
  let description = codemode.description(echoing_over(both))
  assert string.contains(description, "Workspace recipe")
  assert string.contains(description, "Orchestration recipe")
  let limited =
    codemode.SeamOffer(..workspace, allowed_imports: ["cap/notes", "cap/report"])
  let description =
    codemode.description(echoing_over(codemode.one_seam(limited)))
  assert !string.contains(description, "Workspace recipe")
  assert !string.contains(description, "Orchestration recipe")
  let description =
    codemode.description(echoing_over(codemode.one_seam(orchestration)))
  assert string.contains(description, "Orchestration recipe")
  assert !string.contains(description, "Workspace recipe")
}

pub fn the_attention_guidance_is_offered_only_with_the_module_test() {
  let with =
    codemode.SeamOffer(..workspace_offer(), allowed_imports: [
      "cap/attention",
      "cap/report",
    ])
  let described = codemode.description(echoing_over(codemode.one_seam(with)))
  assert string.contains(described, "cap/attention.ask(questions")
  assert string.contains(described, "does not end your turn")
  assert string.contains(described, "end your turn yourself")
  assert string.contains(described, "must never request a secret")
  let without =
    codemode.SeamOffer(..workspace_offer(), allowed_imports: ["cap/report"])
  let described = codemode.description(echoing_over(codemode.one_seam(without)))
  assert !string.contains(described, "cap/attention")
}

pub fn the_inference_guidance_is_offered_only_with_the_module_test() {
  let described = fn(imports) {
    let offer =
      codemode.SeamOffer(..workspace_offer(), allowed_imports: imports)
    codemode.description(echoing_over(codemode.one_seam(offer)))
  }
  let with = described(["cap/infer", "cap/report"])
  assert string.contains(with, "cap/infer.ask(question")
  assert string.contains(with, "never in the question")
  assert !string.contains(described(["cap/report"]), "cap/infer")
}

// A model fills fields from the schema, so a conditional requirement the
// `required` list cannot express has to be in the property itself. With
// run and launch require exactly one source input; interactions need
// a handle and never read either source input.
pub fn the_schema_states_which_mode_needs_program_or_handle_test() {
  let assert Ok(json.Object(sync)) =
    schema_field(codemode.tool_for(echoing()).schema, "properties")
  let assert Ok(json.Array(sync_required)) =
    schema_field(codemode.tool_for(echoing()).schema, "required")
  assert sync_required == []
  assert string.contains(description_of(sync, "program"), "exactly one")
  assert string.contains(description_of(sync, "program_path"), "Exactly one")

  let background =
    codemode.CodeMode(
      ..echoing(),
      background: option.Some(
        codemode.Background(interact: fn(_, _, _, _) { Error("unused") }),
      ),
    )
  let assert Ok(json.Array([])) =
    schema_field(codemode.tool_for(background).schema, "required")
    as "with the async modes nothing is required outright"
  let assert Ok(json.Object(async)) =
    schema_field(codemode.tool_for(background).schema, "properties")
  assert string.starts_with(
    description_of(async, "program"),
    "For mode=run (default) and mode=launch",
  )
  assert string.starts_with(
    description_of(async, "handle"),
    "REQUIRED for mode=send, check, join and cancel",
  )
}

fn schema_field(
  value: json.JsonValue,
  key: String,
) -> Result(json.JsonValue, Nil) {
  case value {
    json.Object(fields:) -> list.key_find(fields, key)
    _ -> Error(Nil)
  }
}

fn description_of(
  properties: List(#(String, json.JsonValue)),
  name: String,
) -> String {
  let assert Ok(property) = list.key_find(properties, name)
    as "the schema carries the property"
  let assert Ok(json.String(text)) = schema_field(property, "description")
    as "the property is described"
  text
}

pub fn own_message_inspection_is_discoverable_in_offered_program_modes_test() {
  list.each([workspace_offer(), orchestration_offer()], fn(offer) {
    let offer =
      codemode.SeamOffer(..offer, allowed_imports: [
        "cap/peer",
        ..offer.allowed_imports
      ])
    let mode = echoing_over(codemode.one_seam(offer))
    let assert Ok(surface) =
      codemode.cap_scheme(mode).read(ctx_for("messages"), "peer")
      as "both host modes expose the peer capability block"
    assert string.contains(
      surface,
      "pub fn inbox(after: PendingCursor, limit: Int)",
    )
    assert string.contains(surface, "pub fn inbox_get(id: EntryId)")
    assert string.contains(
      surface,
      "pub fn history(before: HistoryCursor, limit: Int)",
    )
    assert string.contains(
      surface,
      "pub fn received(after: ReceiptCursor, limit: Int)",
    )
    assert string.contains(
      surface,
      "pub fn received_get(source_session: SessionId, source_strand: String, message_id: String)",
    )
    assert string.contains(
      surface,
      "pub fn sent_receipt(session: SessionId, message_id: String)",
    )
    assert string.contains(surface, "never an inbound mailbox row")
  })
}

// --- the call record (protocol change 060) ---------------------------------

// A record with one failed call, so a result that carries it is told apart
// from one that carries the empty log.
fn some_calls() -> call_record.CallLog {
  call_record.CallLog(
    started_unix_ms: 1_790_000_000_000,
    elapsed_ms: 40,
    total: 1,
    failed: 1,
    cancelled: 0,
    unsettled: 0,
    items: [
      call_record.CallRecord(
        cap: "fs.read",
        args: Some("a.txt"),
        status: call_record.CallFailed,
        error: Some("policy"),
        start_ms: 3,
        duration_ms: 0,
      ),
    ],
  )
}

fn with_calls(execution: codemode.Execution) -> codemode.Execution {
  codemode.Execution(..execution, calls: some_calls())
}

fn has_key(fields: List(#(String, json.JsonValue)), key: String) -> Bool {
  case list.key_find(fields, key) {
    Ok(_) -> True
    Error(Nil) -> False
  }
}

pub fn a_completed_result_carries_the_call_record_test() {
  let outcome =
    call(
      scripted(with_calls(ran(codemode.Completed(msgpack.StringValue("done"))))),
      [#("program", json.String("..."))],
    )
  let assert Some(json.Object(fields)) = outcome.details
  assert list.contains(fields, #("calls", call_record.to_json(some_calls())))
}

pub fn a_failed_program_result_carries_the_call_record_test() {
  let outcome =
    call(
      scripted(
        with_calls(
          ran(codemode.Errored(message: "no", details: msgpack.NilValue)),
        ),
      ),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  let assert Some(json.Object(fields)) = outcome.details
  assert list.contains(fields, #("calls", call_record.to_json(some_calls())))
}

pub fn a_run_failure_carries_the_calls_made_so_far_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.RunFailed(codemode.DeadlineExceeded),
        enforcement: jailed(),
        refusal: codemode.NothingRefused,
        calls: some_calls(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  let assert Some(json.Object(fields)) = outcome.details
  assert list.contains(fields, #("status", json.String("run_failed")))
  assert list.contains(fields, #("calls", call_record.to_json(some_calls())))
}

pub fn a_vetting_failure_has_no_call_record_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.VetRejected([]),
        enforcement: nothing_ran(),
        refusal: codemode.NothingRefused,
        calls: some_calls(),
        edits: [],
        last_failure: None,
      )),
      [#("program", json.String("..."))],
    )
  let assert Some(json.Object(fields)) = outcome.details
  assert !has_key(fields, "calls")
}

pub fn the_background_value_never_carries_the_call_record_test() {
  // `execution_value` is what a background execution stores and the model
  // reads back, so a record there would spend model context. The record is
  // foreground only.
  let value =
    codemode.execution_value(
      with_calls(ran(codemode.Completed(msgpack.StringValue("done")))),
    )
  let assert json.Object(fields) = value
  assert !has_key(fields, "calls")
}

pub fn a_program_cannot_forge_the_call_record_test() {
  // The program's value is its own, and a `calls` key inside it is data.
  // The record the result carries at the top level is the host's, and the
  // forged one is visible only nested under `value`.
  let forged =
    msgpack.MapValue([
      #(msgpack.StringValue("calls"), msgpack.StringValue("forged")),
    ])
  let outcome =
    call(scripted(with_calls(ran(codemode.Completed(forged)))), [
      #("program", json.String("...")),
    ])
  let assert Some(json.Object(fields)) = outcome.details
  assert list.key_find(fields, "calls") == Ok(call_record.to_json(some_calls()))
  assert list.key_find(fields, "value")
    == Ok(json.Object([#("calls", json.String("forged"))]))
}

// The prelude generator keeps only the prose before a doc's first heading,
// so a fact written under `## Tables` never reached a model, and nothing
// failed. This pins what the model is actually shown: every table line of
// `lsp_sql.schema()` is in the generated `cap/lsp_sql` surface (collapsed
// of line wrapping), and the description carries the compiling recipe.
pub fn the_lsp_sql_schema_and_recipe_reach_the_model_test() {
  let sql =
    codemode.SeamOffer(
      ..workspace_offer(),
      allowed_imports: [
        "cap/lsp_sql", "cap/report", "gleam/int", "gleam/list", "gleam/string",
      ],
      serviced_caps: ["lsp.snapshot"],
    )
  let mode = echoing_over(codemode.one_seam(sql))
  let collapse = fn(text) {
    text
    |> string.split(" ")
    |> list.filter(fn(w) { w != "" })
    |> string.join(" ")
  }
  let flatten = fn(text) {
    collapse(string.replace(text, "\n", " ") |> string.replace("/// ", ""))
  }
  let assert Ok(surface) =
    codemode.cap_scheme(mode).read(ctx_for("discovery"), "lsp_sql")
  let surface = flatten(surface)
  list.each(string.split(lsp_sql.schema(), "\n"), fn(line) {
    assert string.contains(surface, line)
  })
  assert string.contains(
    codemode.description(mode),
    codemode_recipes.lsp_sql_skeleton(),
  )
}

pub fn the_shell_probe_recipe_needs_every_module_it_imports_test() {
  let imports = [
    "cap/proc", "cap/report", "gleam/dynamic/decode", "gleam/int", "gleam/json",
    "gleam/list", "gleam/result", "gleam/string",
  ]
  let offer = codemode.SeamOffer(..workspace_offer(), allowed_imports: imports)
  assert string.contains(
    codemode.description(echoing_over(codemode.one_seam(offer))),
    codemode_recipes.shell_probes(),
  )

  // Removing any one import removes the recipe, so it is never shown to a
  // host whose vetting would refuse it.
  list.each(imports, fn(missing) {
    let narrowed =
      codemode.SeamOffer(
        ..offer,
        allowed_imports: list.filter(imports, fn(name) { name != missing }),
      )
    assert !string.contains(
      codemode.description(echoing_over(codemode.one_seam(narrowed))),
      "Shell probe recipe",
    )
  })
}

pub fn the_shell_probe_recipe_appears_once_however_many_seams_admit_it_test() {
  let imports = [
    "cap/proc", "cap/report", "gleam/dynamic/decode", "gleam/int", "gleam/json",
    "gleam/list", "gleam/result", "gleam/string",
  ]
  let seams =
    codemode.Seams(
      default: codemode.SeamOffer(..workspace_offer(), allowed_imports: imports),
      alternates: [
        codemode.SeamOffer(..orchestration_offer(), allowed_imports: imports),
      ],
    )
  assert occurrences(
      codemode.description(echoing_over(seams)),
      codemode_recipes.shell_probes(),
    )
    == 1
}

pub fn the_lsp_sql_recipe_appears_once_however_many_seams_admit_it_test() {
  let imports = [
    "cap/lsp_sql", "cap/report", "gleam/int", "gleam/list", "gleam/string",
  ]
  let seams =
    codemode.Seams(
      default: codemode.SeamOffer(
        ..workspace_offer(),
        allowed_imports: imports,
        serviced_caps: ["lsp.snapshot"],
      ),
      alternates: [
        codemode.SeamOffer(
          ..orchestration_offer(),
          allowed_imports: imports,
          serviced_caps: ["lsp.snapshot"],
        ),
      ],
    )
  assert occurrences(
      codemode.description(echoing_over(seams)),
      codemode_recipes.lsp_sql_skeleton(),
    )
    == 1
}

pub fn the_lsp_edit_recipe_needs_every_module_and_diagnostics_cap_test() {
  let imports = [
    "cap/fs", "cap/lsp", "cap/report", "gleam/int", "gleam/list", "gleam/option",
    "gleam/string",
  ]
  let offer =
    codemode.SeamOffer(
      ..workspace_offer(),
      allowed_imports: imports,
      serviced_caps: ["lsp.diagnostics"],
    )
  assert occurrences(
      codemode.description(echoing_over(codemode.one_seam(offer))),
      codemode_recipes.lsp_edit(),
    )
    == 1
  let without_cap = codemode.SeamOffer(..offer, serviced_caps: [])
  assert !string.contains(
    codemode.description(echoing_over(codemode.one_seam(without_cap))),
    "LSP edit recipe",
  )
}

// --- a seam that admits only search -----------------------------------------

const search_only_imports = [
  "cap/report", "cap/search", "gleam/int", "gleam/list", "gleam/string",
]

fn search_only_offer() -> codemode.SeamOffer {
  codemode.SeamOffer(
    seam: codemode.WorkspaceSeam,
    allowed_imports: search_only_imports,
    serviced_caps: [
      "search.glob", "search.grep", "search.stat", "search.read_lines",
    ],
    extra_surfaces: [],
  )
}

pub fn a_search_only_seam_is_shown_a_worked_search_program_test() {
  let described =
    codemode.description(echoing_over(codemode.one_seam(search_only_offer())))
  assert occurrences(described, codemode_recipes.search()) == 1
  assert string.contains(described, "Search recipe")
  assert string.contains(described, "This is Gleam: import each stdlib module")
}

pub fn the_search_recipe_needs_every_module_and_both_calls_test() {
  let offer = search_only_offer()
  list.each(search_only_imports, fn(missing) {
    let narrowed =
      codemode.SeamOffer(
        ..offer,
        allowed_imports: list.filter(offer.allowed_imports, fn(name) {
          name != missing
        }),
      )
    assert !string.contains(
      codemode.description(echoing_over(codemode.one_seam(narrowed))),
      "Search recipe",
    )
  })
  list.each(["search.glob", "search.grep"], fn(missing) {
    let narrowed =
      codemode.SeamOffer(
        ..offer,
        serviced_caps: list.filter(offer.serviced_caps, fn(name) {
          name != missing
        }),
      )
    assert !string.contains(
      codemode.description(echoing_over(codemode.one_seam(narrowed))),
      "Search recipe",
    )
  })
}

/// The description is charged on every request, so it must not offer what
/// the seam refuses: no `cap/` module the seam does not admit, and no
/// command-line probes when `cap/proc` is not importable.
pub fn a_search_only_description_names_no_module_the_seam_does_not_admit_test() {
  let described =
    codemode.description(echoing_over(codemode.one_seam(search_only_offer())))
  let assert Ok(module) = regexp.from_string("cap/[a-z_]+")
    as "the module pattern must compile"
  list.each(regexp.scan(module, described), fn(found) {
    assert list.contains(search_only_imports, found.content)
  })
  assert !string.contains(described, "git/gh")
  assert !string.contains(described, "cap/proc")
  assert !string.contains(described, "cap/fs")
  assert string.contains(described, "any batch of searches you can list now")
}

pub fn the_opening_sentence_offers_exactly_what_the_admitted_modules_do_test() {
  let opening = fn(imports: List(String)) {
    codemode.description(
      echoing_over(codemode.one_seam(
        codemode.SeamOffer(..search_only_offer(), allowed_imports: imports),
      )),
    )
  }
  assert string.contains(
    opening(["cap/report", "cap/fs", "cap/search", "cap/proc"]),
    "any batch of reads, searches, git/gh queries or checks you can list now",
  )
  assert string.contains(
    opening(["cap/report"]),
    "any batch of computations you can list now",
  )
  // A name correction is given only for a stdlib module the seam admits.
  assert !string.contains(opening(["cap/report"]), "string.from_int")
  assert string.contains(
    opening(["cap/report", "gleam/int"]),
    "string.from_int",
  )
}

// --- the last failing command -----------------------------------------------

fn failure_record() -> proc_failure.ProcFailure {
  proc_failure.ProcFailure(
    command: "git log --format %h %s",
    exit_code: 128,
    ending: proc_failure.Exited,
    stderr_tail: "fatal: ambiguous argument",
  )
}

fn with_failure(execution: codemode.Execution) -> codemode.Execution {
  codemode.Execution(..execution, last_failure: Some(failure_record()))
}

const failing_line =
  "last failing command: `git log --format %h %s` exited 128: fatal: ambiguous argument"

pub fn a_failed_program_shows_the_last_failing_command_test() {
  let outcome =
    call(
      scripted(
        with_failure(
          ran(codemode.Errored(message: "exit 128", details: msgpack.NilValue)),
        ),
      ),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  assert string.contains(text_of(outcome), failing_line)
  let assert Some(json.Object(fields)) = outcome.details
  assert list.contains(fields, #(
    "last_failed_command",
    proc_failure.to_json(failure_record()),
  ))
}

pub fn a_completed_program_does_not_show_the_last_failing_command_test() {
  let outcome =
    call(
      scripted(with_failure(ran(codemode.Completed(msgpack.StringValue("ok"))))),
      [#("program", json.String("..."))],
    )
  assert !outcome.is_error
  assert !string.contains(text_of(outcome), "last failing command")
}

pub fn a_run_failure_shows_the_last_failing_command_test() {
  let outcome =
    call(
      scripted(codemode.Execution(
        result: codemode.RunFailed(codemode.DeadlineExceeded),
        enforcement: jailed(),
        refusal: codemode.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: Some(failure_record()),
      )),
      [#("program", json.String("..."))],
    )
  assert outcome.is_error
  assert string.contains(text_of(outcome), failing_line)
}

pub fn a_program_failure_without_a_failed_command_has_no_line_test() {
  let outcome =
    call(
      scripted(ran(codemode.Errored(message: "no", details: msgpack.NilValue))),
      [#("program", json.String("..."))],
    )
  assert !string.contains(text_of(outcome), "last failing command")
  let assert Some(json.Object(fields)) = outcome.details
  assert !has_key(fields, "last_failed_command")
}

// A host violating the dispatcher pairing must fail in band, not retry or
// report a background handle as a completed program.
pub fn synchronous_submission_rejects_an_admission_answer_test() {
  let mode =
    codemode.CodeMode(..echoing(), submit: fn(_) {
      Admitted(Ok(json.String("not-a-run")))
    })
  let outcome = call(mode, [#("program", json.String("source"))])
  assert outcome.is_error
  assert string.contains(
    text_of(outcome),
    "run answered with a background admission",
  )
}

pub fn launch_submission_rejects_a_synchronous_answer_test() {
  let mode =
    codemode.CodeMode(
      ..echoing(),
      submit: fn(_) { Synchronous(ran(codemode.Completed(msgpack.NilValue))) },
      background: Some(
        codemode.Background(interact: fn(_, _, _, _) { Error("unused") }),
      ),
    )
  let outcome =
    call(mode, [
      #("mode", json.String("launch")),
      #("program", json.String("source")),
    ])
  assert outcome.is_error
  assert string.contains(
    text_of(outcome),
    "launch answered with a synchronous run",
  )
}
