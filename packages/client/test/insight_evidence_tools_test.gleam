//// The tools that session insights counts as evidence must be real built-in
//// tools. `session_view` cannot import `tools`, so it holds their names as
//// text, and a name that is not a tool (as `job` once was, for `job_poll`)
//// would silently never match. This test sees both sides and takes each name
//// from the tool's own value or constant.

import gleam/list
import gleam/string
import session_view/insight/validate
import tools/bash
import tools/fs
import tools/grep
import tools/job
import tools/working_directory

fn built_in_names() -> List(String) {
  [
    bash.tool(job.unavailable()).name,
    grep.tool().name,
    fs.read_tool().name,
    fs.edit_tool().name,
    fs.write_tool().name,
    job.poll_tool_name,
    working_directory.tool(working_directory.workspace_only()).name,
  ]
}

pub fn every_evidence_tool_is_a_real_built_in_tool_test() {
  let real = built_in_names()

  list.each(validate.evidence_tools(), fn(name) {
    assert list.contains(real, name)
  })
}

pub fn the_list_is_exactly_the_tools_this_test_names_test() {
  assert list.sort(validate.evidence_tools(), string.compare)
    == list.sort(built_in_names(), string.compare)
}
