//// The daemon's journal of tool calls as its one reader sees it.

import broker/token
import client/call_feed
import core/json
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import simplifile
import sqlight
import storage/call_journal
import weft/poll

/// A path for one test's journal.
fn path() -> String {
  let directory =
    "build/test_db/call-feed-"
    <> bit_array.base16_encode(token.production_entropy()(8))
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "the directory is made"
  directory <> "/" <> call_feed.file_name
}

fn started(path: String) -> call_feed.Feed {
  let assert Ok(feed) = call_feed.start(path, fn() { 7 }) as "the journal opens"
  feed
}

fn numbers(page: call_feed.Page) -> List(Int) {
  list.map(page.records, fn(record) { record.seq })
}

pub fn a_reader_confirms_what_it_stored_and_gets_the_rest_test() {
  let feed = started(path())
  list.each(["{\"n\":1}", "{\"n\":2}", "{\"n\":3}"], fn(record) {
    assert call_feed.note(feed, record) == Ok(Nil)
  })

  // A reader with nothing starts with no name, and may ask twice.
  let assert Ok(first) = call_feed.read(feed, name: "", after: 0)
    as "the first page"
  assert numbers(first) == [1, 2, 3]
  assert call_feed.read(feed, name: "", after: 0) == Ok(first)

  // Naming the journal and a number deletes up to there, for good.
  let assert Ok(rest) = call_feed.read(feed, name: first.name, after: 2)
    as "the rest"
  assert numbers(rest) == [3]
  let assert Ok(again) = call_feed.read(feed, name: first.name, after: 0)
    as "what is left"
  assert numbers(again) == [3]
}

pub fn a_place_in_another_journal_deletes_nothing_test() {
  let feed = started(path())
  assert call_feed.note(feed, "{}") == Ok(Nil)

  let assert Ok(page) = call_feed.read(feed, name: "another", after: 1)
    as "the reader starts over"
  assert numbers(page) == [1]
  let assert Ok(page) = call_feed.read(feed, name: page.name, after: 0)
    as "the record is still there"
  assert numbers(page) == [1]
}

pub fn a_reader_ahead_of_the_journal_is_refused_test() {
  let feed = started(path())
  assert call_feed.note(feed, "{}") == Ok(Nil)
  let assert Ok(page) = call_feed.read(feed, name: "", after: 0) as "a page"

  assert call_feed.read(feed, name: page.name, after: 2)
    == Error(call_feed.Ahead(last: 1))
  let assert Ok(_) = call_feed.read(feed, name: page.name, after: 1)
    as "the last record can be confirmed"
}

pub fn a_record_that_is_not_on_disk_is_not_called_written_test() {
  // The caller runs its tool on the word of this answer.
  let path = path()
  let feed = started(path)
  let assert Ok(other) = sqlight.open(path) as "the file opens"
  let assert Ok(Nil) =
    sqlight.exec(
      "CREATE TRIGGER full BEFORE INSERT ON call_record
       BEGIN SELECT RAISE(ABORT, 'full'); END",
      on: other,
    )
    as "the disk is full"

  let assert Error(_) = call_feed.note(feed, "{}") as "nothing was written"
  let assert Ok(page) = call_feed.read(feed, name: "", after: 0) as "a page"
  assert numbers(page) == []
}

pub fn a_page_is_the_reply_of_the_command_test() {
  let page =
    call_feed.Page(
      name: "f",
      records: [
        call_journal.Record(seq: 4, at_ms: 7, record_json: "{\"a\":1}"),
        call_journal.Record(seq: 5, at_ms: 8, record_json: "not json"),
      ],
      rest: call_journal.More,
    )

  assert json.to_string(call_feed.page_json(page))
    == "{\"feed\":\"f\",\"items\":[{\"seq\":4,\"at_ms\":7,\"call\":{\"a\":1}},{\"seq\":5,\"at_ms\":8,\"call\":\"not json\"}],\"more\":true}"
}

pub fn a_file_that_is_no_journal_stops_the_start_test() {
  let path = path()
  assert simplifile.write(path, "this is not a database, and it is long enough")
    == Ok(Nil)
  let assert Error(_) = call_feed.start(path, fn() { 7 })
    as "the daemon must not go on without its journal"
}

pub fn a_journal_that_is_gone_says_so_test() {
  // The journal is started by a process that is then killed, which ends it too.
  let path = path()
  let handed = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(handed, started(path))
    process.kill(process.self())
  })
  let assert Ok(feed) = process.receive(handed, 5000) as "the journal started"

  let assert poll.Answered(reason) =
    poll.until(within: 5000, every: 5, attempt: fn() {
      case call_feed.note(feed, "{}") {
        Ok(Nil) -> poll.Retry
        Error(reason) -> poll.Done(reason)
      }
    })
    as "a write to a journal that is gone fails"
  assert reason == "the journal is not running"
}
