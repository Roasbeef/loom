//// A project page's reads and changes that answer nothing, for the home tests
//// that are about something else.

import web_view/home

/// Reads and changes that never answer.
pub fn silent() -> home.Place {
  home.Place(
    conversation: fn(_, _, _) { Nil },
    record: fn(_, _) { Nil },
    edit: fn(_, _, _, _) { Nil },
    archive: fn(_, _) { Nil },
    react: fn(_, _, _, _, _) { Nil },
    files: fn(_, _) { Nil },
    file: fn(_, _, _) { Nil },
    pin: fn(_, _, _, _) { Nil },
    remove: fn(_, _, _) { Nil },
  )
}
