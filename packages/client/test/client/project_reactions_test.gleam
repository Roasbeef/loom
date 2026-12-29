//// The reaction table: what counts as one emoji, which words name a message,
//// and that a mark added twice is one mark and a taken back one is gone.

import client/project_reactions.{Add, Line, Mark, Remove, Said}
import gleam/int
import gleam/list

pub fn one_emoji_is_a_reaction_and_words_are_not_test() {
  list.each(["👀", "👍", "✅", "❤️", "👨‍👩‍👧", "👍🏽", "1️⃣", "🇳🇬"], fn(emoji) {
    assert project_reactions.valid_emoji(emoji) as emoji
  })
  list.each(["", "eyes", "+1", "a", "1", "👍👍", "👍 ", "\u{0007}", "é"], fn(text) {
    assert !project_reactions.valid_emoji(text) as text
  })
}

pub fn a_target_word_names_a_line_or_a_thread_record_test() {
  assert project_reactions.parse_target("line:12") == Ok(Line(12))
  assert project_reactions.parse_target("thread:t-r-1:7")
    == Ok(Said("t-r-1", 7))
  list.each(
    ["line:0", "line:-1", "line:x", "thread::3", "thread:t", "post:1", ""],
    fn(word) {
      assert project_reactions.parse_target(word) == Error(Nil) as word
    },
  )
  list.each([Line(3), Said("t-1", 9)], fn(target) {
    assert project_reactions.parse_target(project_reactions.target_word(target))
      == Ok(target)
  })
}

pub fn a_mark_is_one_per_actor_and_goes_when_taken_back_test() {
  let empty = project_reactions.empty()
  let once = project_reactions.apply(empty, Line(1), "router", "👀", Add)
  let twice = project_reactions.apply(once, Line(1), "router", "👀", Add)
  let both = project_reactions.apply(twice, Line(1), "owner", "👀", Add)
  assert project_reactions.on_target(twice, Line(1)) == [Mark("👀", ["router"])]
  assert project_reactions.on_target(both, Line(1))
    == [Mark("👀", ["router", "owner"])]

  let without = project_reactions.apply(both, Line(1), "router", "👀", Remove)
  assert project_reactions.on_target(without, Line(1)) == [Mark("👀", ["owner"])]
  let gone = project_reactions.apply(without, Line(1), "owner", "👀", Remove)
  assert gone == empty
}

pub fn a_message_holds_a_bounded_number_of_emoji_test() {
  let full =
    int.range(
      from: 0,
      to: project_reactions.max_distinct,
      with: project_reactions.empty(),
      run: fn(table, n) {
        project_reactions.apply(table, Line(1), "owner", int.to_string(n), Add)
      },
    )
  assert !project_reactions.has_room(full, Line(1), "👍")
  assert project_reactions.has_room(full, Line(1), "0")
  assert project_reactions.has_room(full, Line(2), "👍")
}

pub fn the_records_of_a_table_rebuild_it_test() {
  let table =
    project_reactions.empty()
    |> project_reactions.apply(Line(2), "router", "👀", Add)
    |> project_reactions.apply(Line(2), "owner", "👍", Add)
    |> project_reactions.apply(Said("t-1", 4), "owner", "🎉", Add)
  let rebuilt =
    project_reactions.records(table)
    |> list.fold(project_reactions.empty(), fn(acc, record) {
      project_reactions.apply(acc, record.0, record.1, record.2, Add)
    })
  assert rebuilt == table

  let only_lines =
    project_reactions.kept(table, fn(target) {
      case target {
        Line(..) -> True
        Said(..) -> False
      }
    })
  assert project_reactions.in_thread(only_lines, "t-1") == []
}
