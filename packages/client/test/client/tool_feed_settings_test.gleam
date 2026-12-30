//// The `[tool_feed]` table.

import client/tool_feed_settings.{Off, RecordedFor}
import gleam/list
import gleam/result
import tom

fn read(text: String) {
  let assert Ok(document) = tom.parse(text) as "the fixture is TOML"
  tool_feed_settings.from_document(document)
}

pub fn the_table_names_the_reader_test() {
  assert read("") == Ok(Off)
  assert read("[tool_feed]\nprincipal = \"watcher\"\n")
    == Ok(RecordedFor("watcher"))
}

pub fn a_table_that_names_no_reader_is_refused_test() {
  // None of these is taken for "off": whoever wrote the table wanted a feed.
  [
    "[tool_feed]\n",
    "[tool_feed]\nprincipal = \"\"\n",
    "[tool_feed]\nprincipal = \" watcher\"\n",
    "[tool_feed]\nprincipal = 3\n",
    "[tool_feed]\nprincipal = \"w\"\nenabled = false\n",
    "[tool_feed]\nreader = \"w\"\n",
    "tool_feed = false\n",
  ]
  |> list.each(fn(text) {
    assert result.is_error(read(text))
  })
}
