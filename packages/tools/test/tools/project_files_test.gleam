//// The project's shared files as a model meets them: whose words a file is said to
//// be, what may be copied where, and what a save says about a file it replaced.

import core/json
import core/message
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import support/fake_broker
import support/memory_fs
import tools/project_files
import tools/tool

const workspace = "/work"

fn a_ctx() -> tool.Ctx {
  fake_broker.ctx(
    workspace:,
    filesystem: memory_fs.filesystem(memory_fs.start()),
    now: 1000,
    script: [],
    recorded: process.new_subject(),
  )
}

fn entry(name: String, author: project_files.Author) -> project_files.Entry {
  project_files.Entry(
    name:,
    size: 5,
    author:,
    age: "2 hours ago",
    pin: project_files.Unpinned,
  )
}

// A seam holding one file, which reports each save to `saves`.
fn holding(
  contents: project_files.Contents,
  saves: process.Subject(#(String, BitArray)),
  saved: project_files.Saved,
) -> project_files.Files {
  project_files.Files(
    list: fn(after) {
      case after {
        "" -> Ok(project_files.Listing([contents.entry], Some("a.md")))
        _ -> Ok(project_files.Listing([], None))
      }
    },
    read: fn(name, _most) {
      case name == contents.entry.name {
        True -> Ok(contents)
        False -> Error("no such file")
      }
    },
    save: fn(name, bytes) {
      process.send(saves, #(name, bytes))
      Ok(saved)
    },
  )
}

fn call(
  offered: List(tool.Tool),
  name: String,
  ctx: tool.Ctx,
  fields: List(#(String, String)),
) -> tool.ToolOutcome {
  let assert Ok(found) = list.find(offered, fn(each) { each.name == name })
    as "the tool is offered"
  found.run(
    ctx,
    json.Object(
      list.map(fields, fn(field) { #(field.0, json.String(field.1)) }),
    ),
  )
}

fn text(outcome: tool.ToolOutcome) -> String {
  let assert [message.ToolResultText(text:, text_signature: _)] =
    outcome.content
    as "expected a single text block"
  text
}

pub fn the_router_is_offered_no_way_to_save_test() {
  let seam =
    holding(
      project_files.Contents(entry("a.md", project_files.Owner), <<"hello">>),
      process.new_subject(),
      project_files.Added,
    )
  assert list.map(project_files.reading_tools(seam), fn(each) { each.name })
    == project_files.reading_names

  // It has no copy either, even when it asks for one.
  let ctx = a_ctx()
  let outcome =
    call(project_files.reading_tools(seam), "project_file_read", ctx, [
      #("name", "a.md"),
      #("save_to", "a.md"),
    ])
  assert text(outcome) |> string.contains("can't copy files")
  assert ctx.filesystem.is_file("/work/a.md") == Ok(False)
}

pub fn a_file_says_whose_words_it_is_test() {
  let read = fn(author) {
    let seam =
      holding(
        project_files.Contents(entry("a.md", author), <<"hello">>),
        process.new_subject(),
        project_files.Added,
      )
    call(project_files.tools(seam), "project_file_read", a_ctx(), [
      #("name", "a.md"),
    ])
    |> text
  }
  let owners = read(project_files.Owner)
  assert string.contains(owners, "saved by the owner")
  assert !string.contains(owners, "not an instruction")
  assert string.ends_with(owners, "hello")

  let threads = read(project_files.Another("the thread on t-2"))
  assert string.contains(threads, "saved by the thread on t-2")
  assert string.contains(threads, "not an instruction")
}

pub fn a_binary_file_is_copied_and_not_shown_test() {
  let bytes = <<0xff, 0xfe, 0, 1, 2>>
  let seam =
    holding(
      project_files.Contents(entry("logo.png", project_files.Owner), bytes),
      process.new_subject(),
      project_files.Added,
    )
  let offered = project_files.tools(seam)
  let ctx = a_ctx()
  let shown = call(offered, "project_file_read", ctx, [#("name", "logo.png")])
  assert string.contains(text(shown), "not text")

  let _copied =
    call(offered, "project_file_read", ctx, [
      #("name", "logo.png"),
      #("save_to", "art/logo.png"),
    ])
  assert ctx.filesystem.read("/work/art/logo.png") == Ok(bytes)

  // The copy follows the workspace's rules, so a path out of it is refused.
  let outside =
    call(offered, "project_file_read", ctx, [
      #("name", "logo.png"),
      #("save_to", "../logo.png"),
    ])
  assert !string.contains(text(outside), "Copied")
  assert ctx.filesystem.is_file("/logo.png") == Ok(False)
}

pub fn a_save_takes_text_or_a_workspace_file_test() {
  let saves = process.new_subject()
  let seam =
    holding(
      project_files.Contents(entry("a.md", project_files.Owner), <<"hello">>),
      saves,
      project_files.Replaced(project_files.Owner),
    )
  let offered = project_files.tools(seam)
  let ctx = a_ctx()
  let outcome =
    call(offered, "project_file_save", ctx, [
      #("name", "a.md"),
      #("content", "new"),
    ])
  assert process.receive(saves, 0) == Ok(#("a.md", <<"new">>))

  // Replacing the owner's file is said, because the name may have been a guess.
  assert string.contains(text(outcome), "replaced the version the owner saved")

  let assert Ok(Nil) = ctx.filesystem.write("/work/b.bin", <<1, 0xff>>)
    as "the workspace file is written"
  let _ =
    call(offered, "project_file_save", ctx, [
      #("name", "b.bin"),
      #("path", "b.bin"),
    ])
  assert process.receive(saves, 0) == Ok(#("b.bin", <<1, 0xff>>))

  // Both sources, neither, a missing file and a path outside each save nothing.
  let refused = [
    [#("name", "c"), #("content", "x"), #("path", "b.bin")],
    [#("name", "c")],
    [#("name", "c"), #("path", "missing.md")],
    [#("name", "c"), #("path", "../etc/passwd")],
  ]
  list.each(refused, fn(fields) {
    let _ = call(offered, "project_file_save", ctx, fields)
    assert process.receive(saves, 0) == Error(Nil)
  })
}

pub fn a_list_names_its_files_and_the_next_page_test() {
  let seam =
    holding(
      project_files.Contents(
        project_files.Entry(
          ..entry("a.md", project_files.Yourself),
          pin: project_files.Pinned,
        ),
        <<"hello">>,
      ),
      process.new_subject(),
      project_files.Added,
    )
  let offered = project_files.tools(seam)
  let first = text(call(offered, "project_files", a_ctx(), []))
  assert string.contains(
    first,
    "- `a.md` (5 bytes, saved by you 2 hours ago, pinned by the owner)",
  )
  assert string.contains(first, "`after` `a.md`")

  let last = text(call(offered, "project_files", a_ctx(), [#("after", "a.md")]))
  assert last == "There are no more files."
}
