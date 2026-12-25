//// Which tickets are compared, when, and what a comparison may still say
//// after the tickets moved on.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import project/event
import project/model.{CommitId}
import project/overlap.{
  Changed, Compare, Conflicts, Findings, Head, MergeUnknown, MergesCleanly,
  Overlap, Rest, Watch,
}
import project/state
import qcheck
import support/gen
import support/world.{accept, arrival, fresh, owner, run, ticket, ticket_of}

fn head(name: String) -> overlap.Head {
  Head(ticket_of(name), CommitId("commit-" <> name))
}

/// A state with one accepted ticket per name, each edited by `edit`.
fn with_tickets(
  names: List(#(String, fn(state.Ticket) -> state.Ticket)),
) -> state.State {
  list.fold(names, fresh(), fn(current, each) {
    let #(name, edit) = each
    let current =
      run(current, [arrival(owner(name)), accept(name), event.RouterTurnEnded])
    let edited = edit(ticket(current, ticket_of(name)))
    state.State(
      ..current,
      tickets: dict.insert(current.tickets, edited.id, edited),
    )
  })
}

fn committed(ticket: state.Ticket) -> state.Ticket {
  state.Ticket(..ticket, head: Some(CommitId("commit-" <> trigger(ticket))))
}

fn trigger(ticket: state.Ticket) -> String {
  ["a", "b", "c", "d", "e"]
  |> list.filter(fn(name) { ticket_of(name) == ticket.id })
  |> string.concat
}

// A ticket that ended or was withdrawn is no longer going to be merged, and
// one with no commit the host holds can't be read.
pub fn only_open_tickets_with_a_held_commit_are_compared_test() {
  let current =
    with_tickets([
      #("a", committed),
      #("b", fn(ticket) { ticket }),
      #("c", fn(ticket) {
        state.Ticket(..committed(ticket), outcome: Some(model.Merged))
      }),
      #("d", fn(ticket) {
        state.Ticket(
          ..committed(ticket),
          review: Some(model.IntakeRefused("too large")),
        )
      }),
      #("e", committed),
    ])

  assert overlap.heads(current) == [head("e"), head("a")]
}

// A project with more open tickets than one comparison takes says how many it
// left out.
pub fn tickets_past_the_limit_are_counted_test() {
  let many =
    int.range(from: 0, to: overlap.max_heads + 2, with: [], run: fn(acc, n) {
      [#(int.to_string(n), committed), ..acc]
    })
  let current = with_tickets(many)

  assert list.length(overlap.heads(current)) == overlap.max_heads
  assert overlap.left_out(current) == list.length(many) - overlap.max_heads
}

pub fn a_pair_names_the_files_both_change_test() {
  let one = Changed(head("a"), ["src/b", "src/a", "only"])
  let two = Changed(head("b"), ["src/a", "src/b", "other"])
  let three = Changed(head("c"), ["elsewhere"])

  assert overlap.pairs([one, two, three])
    == [Overlap(head("a"), head("b"), ["src/a", "src/b"], 2, MergeUnknown)]
}

// One commit makes `lib` a file and the other writes beneath it, so they
// share no path and still can't both land. `library` is a different name.
pub fn a_file_meets_a_path_beneath_it_test() {
  let file = Changed(head("a"), ["lib"])
  let beneath = Changed(head("b"), ["lib/deep/x"])
  let beside = Changed(head("c"), ["library/x"])

  assert overlap.pairs([file, beneath, beside])
    == [Overlap(head("a"), head("b"), ["lib/deep/x"], 1, MergeUnknown)]
  assert overlap.pairs([beneath, file])
    == [Overlap(head("b"), head("a"), ["lib/deep/x"], 1, MergeUnknown)]
}

pub fn pairs_that_share_the_most_come_first_and_all_are_counted_test() {
  let all =
    int.range(from: 0, to: 10, with: [], run: fn(acc, n) {
      [Changed(head(int.to_string(n)), ["shared"]), ..acc]
    })
  let most = [
    Changed(head("x"), ["one", "two", "three", "four"]),
    Changed(head("y"), ["one", "two", "three", "four"]),
  ]
  let found = overlap.pairs(list.append(all, most))

  // Ten that share one file make forty-five pairs, and two more make another. A pair names a few of its
  // files and counts them all.
  assert list.length(found) == 46
  assert list.first(found)
    == Ok(Overlap(
      head("x"),
      head("y"),
      ["four", "one", "three"],
      4,
      MergeUnknown,
    ))
}

// Which of two tickets is named first can't change what they share.
pub fn sharing_is_symmetric_property_test() {
  let paths =
    qcheck.generic_list(
      gen.one_of(["a", "a/b", "a/b/c", "b", "b/a", "ab", "c"]),
      qcheck.bounded_int(0, 5),
    )
  use #(left, right) <- qcheck.given(qcheck.tuple2(paths, paths))
  let shared = fn(one, two) {
    overlap.pairs([Changed(head("a"), one), Changed(head("b"), two)])
    |> list.map(fn(each) { each.paths })
  }

  assert shared(left, right) == shared(right, left)
}

pub fn commits_are_compared_once_test() {
  let heads = [head("a"), head("b")]
  let #(watch, first) = overlap.next(overlap.new(), heads, 10)
  assert first == Compare(heads)

  // While it runs, nothing more is asked, even about newer commits.
  assert overlap.next(watch, [head("c"), ..heads], 20) == #(watch, Rest)

  // Once it ends, the same commits are not compared again and new ones are.
  let watch = overlap.settled(watch, heads, 10, Ok(overlap.nothing))
  assert overlap.next(watch, heads, 1_000_000_000).1 == Rest
  let more = [head("c"), ..heads]
  assert overlap.next(watch, more, 40).1 == Compare(more)
}

pub fn one_ticket_has_nothing_to_overlap_with_test() {
  let #(watch, next) = overlap.next(overlap.new(), [head("a")], 10)
  assert next == Rest
  assert watch.compared == Some([head("a")])
}

// The task that compares can die without a word. Its lease is what frees the
// watch. The same commits then wait like any failure, so a repository too slow
// to compare is not compared without pause, and a late answer is not taken.
pub fn a_lost_comparison_is_a_failure_and_its_answer_ignored_test() {
  let heads = [head("a"), head("b")]
  let #(watch, _) = overlap.next(overlap.new(), heads, 0)
  assert overlap.next(watch, heads, overlap.lease_ms - 1) == #(watch, Rest)
  let #(watch, lost) = overlap.next(watch, heads, overlap.lease_ms)
  assert lost == Rest
  assert overlap.visible(watch, heads).unread == heads

  let late = Ok(overlap.nothing)
  assert overlap.settled(watch, heads, 0, late) == watch
  assert overlap.next(watch, heads, overlap.retry_ms).1 == Compare(heads)
}

pub fn a_failure_keeps_the_findings_and_is_tried_again_later_test() {
  let heads = [head("a"), head("b")]
  let known = [Overlap(head("a"), head("b"), ["x"], 1, Conflicts)]
  let watch =
    Watch(
      compared: Some([head("b")]),
      going: Some(#(heads, 5)),
      retry_at_ms: None,
      findings: Findings(known, []),
    )
  let watch = overlap.settled(watch, heads, 5, Error("no git"))

  assert overlap.visible(watch, heads) == Findings(known, heads)
  assert overlap.next(watch, heads, 4 + overlap.retry_ms).1 == Rest
  assert overlap.next(watch, heads, 5 + overlap.retry_ms).1 == Compare(heads)
}

// A ticket that could not be read may be readable later, so an answer with one
// in it is not the last word on these commits.
pub fn an_unread_ticket_is_tried_again_test() {
  let heads = [head("a"), head("b")]
  let #(watch, _) = overlap.next(overlap.new(), heads, 0)
  let watch = overlap.settled(watch, heads, 0, Ok(Findings([], [head("a")])))

  assert overlap.visible(watch, heads).unread == [head("a")]
  assert overlap.next(watch, heads, overlap.retry_ms).1 == Compare(heads)
}

pub fn findings_about_commits_that_moved_on_are_not_shown_test() {
  let clean = Overlap(head("a"), head("b"), ["x"], 1, MergesCleanly)
  let conflict = Overlap(head("b"), head("c"), ["y"], 1, Conflicts)
  let watch =
    Watch(..overlap.new(), findings: Findings([clean, conflict], [head("a")]))

  // Conflicts lead, whatever order they were found in.
  assert overlap.visible(watch, [head("a"), head("b"), head("c")])
    == Findings([conflict, clean], [head("a")])

  // The ticket's next commit is not the one the finding is about.
  let moved = Head(ticket_of("a"), CommitId("newer"))
  assert overlap.visible(watch, [moved, head("b"), head("c")])
    == Findings([conflict], [])
}

// The end of a path is what tells files apart, and a worker can put anything in
// a name.
pub fn a_long_or_hostile_path_is_cut_and_kept_on_one_line_test() {
  let long = string.repeat("d/", 100) <> "file.gleam"
  let words = overlap.path_words(long)

  assert string.length(words) == 80
  assert string.starts_with(words, "…")
  assert string.ends_with(words, "/file.gleam")
  assert overlap.path_words("a\nb\u{1b}[31m") == "ab[31m"
}

/// One thing that happens to a watch, for the property below.
type Move {
  Commit(List(String))
  Answer
  Fail
  Wait(Int)
}

// Over any order of commits, answers, failures and waiting: at most one
// comparison is out within its lease, and once things go quiet the watch ends
// up having compared the current commits.
pub fn a_watch_settles_on_the_current_commits_property_test() {
  let move =
    qcheck.from_generators(
      qcheck.map(
        gen.one_of([[], ["a"], ["a", "b"], ["b", "c"], ["a", "b", "c"]]),
        Commit,
      ),
      [
        qcheck.return(Answer),
        qcheck.return(Fail),
        qcheck.map(qcheck.bounded_int(1, 2 * overlap.lease_ms), Wait),
      ],
    )
  use moves <- qcheck.given(qcheck.generic_list(move, qcheck.bounded_int(0, 25)))
  let #(watch, heads, now) =
    list.fold(moves, #(overlap.new(), [], 0), fn(held, move) {
      let #(watch, heads, now) = act(held, move)
      let #(after, next) = overlap.next(watch, heads, now)
      case next, watch.going {
        Compare(_), Some(#(_, began)) -> {
          assert now - began >= overlap.lease_ms
        }
        Compare(_), None | Rest, _ -> Nil
      }
      #(after, heads, now)
    })

  // Quiet: one answer to what is out, then one to whatever that let start.
  let #(watch, _, now) = act(#(watch, heads, now), Answer)
  let #(watch, _) = overlap.next(watch, heads, now)
  let #(watch, _, _) = act(#(watch, heads, now), Answer)
  assert watch.compared == Some(heads)
  assert watch.going == None
}

fn act(held: #(overlap.Watch, List(overlap.Head), Int), move: Move) {
  let #(watch, heads, now) = held
  case move, watch.going {
    Commit(names), _ -> #(watch, list.map(names, head), now)
    Wait(ms), _ -> #(watch, heads, now + ms)
    Answer, Some(#(asked, began)) -> #(
      overlap.settled(watch, asked, began, Ok(overlap.nothing)),
      heads,
      now,
    )
    Fail, Some(#(asked, began)) -> #(
      overlap.settled(watch, asked, began, Error("failed")),
      heads,
      now,
    )
    Answer, None | Fail, None -> held
  }
}
