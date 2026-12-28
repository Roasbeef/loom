//// Where a launch lands: a plain `loom` starts a new session, and choosing a
//// saved one is asked for with `--resume`.

import tui

pub fn a_plain_launch_starts_a_new_session_test() {
  assert tui.launch_landing([]) == Ok(tui.ToNewSession)
  assert tui.launch_landing(["--workspace", "/work"]) == Ok(tui.ToNewSession)
}

pub fn resume_alone_opens_the_picker_test() {
  assert tui.launch_landing(["--resume"]) == Ok(tui.ToPicker)

  // A flag after it is not taken for a session id.
  assert tui.launch_landing(["--resume", "--workspace", "/work"])
    == Ok(tui.ToPicker)
}

pub fn resume_and_session_with_an_id_open_that_session_test() {
  assert tui.launch_landing(["--resume", "abc"]) == Ok(tui.ToSession("abc"))
  assert tui.launch_landing(["--workspace", "/w", "--resume", "abc"])
    == Ok(tui.ToSession("abc"))
  assert tui.launch_landing(["--session", "abc"]) == Ok(tui.ToSession("abc"))
}

// Each of these says where a session is made or names one another way.
pub fn resume_refuses_a_second_way_of_choosing_a_session_test() {
  let assert Error(_) = tui.launch_landing(["--resume", "--session", "abc"])
  let assert Error(_) = tui.launch_landing(["--resume", "--worktree"])
  let assert Error(_) = tui.launch_landing(["--resume", "--executor", "box"])
  let assert Error(_) = tui.launch_landing(["--resume", "--pool", "p"])
  let assert Error(_) = tui.launch_landing(["--resume", "--resume"])
  let assert Error(_) = tui.launch_landing(["--vm", "--resume"])
}
