//// The bounded form of masking: a long text is cut to a head and a tail before
//// it is masked, and no secret may show because of the cut. The property puts
//// each secret shape at every line around both cuts, with blocks longer than
//// the margin, and reads the whole output.

import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import insight_support as support
import qcheck
import session_view/insight/answer
import session_view/insight/mask
import session_view/insight/render
import session_view/insight/validate

const sweep_seed = 20_261_180

// Small bounds, so that the cuts fall inside a text a test can build quickly.
const small = mask.Bounds(whole_bytes: 2000, margin: 300)

fn pick(items: List(String), which: Int) -> String {
  case list.drop(items, which % list.length(items)) {
    [first, ..] -> first
    [] -> ""
  }
}

/// About 25 bytes a line, with a blank line after every seventh.
fn filler(lines: Int) -> List(String) {
  list.map(support.upto(lines), fn(i) {
    case i % 7 {
      0 -> "alpha beta gamma delta\n\n"
      _ -> "alpha beta gamma delta\n"
    }
  })
}

/// A long run of lines that each hold the secret, for a block longer than the
/// margin.
fn long_block(secret: String) -> String {
  string.repeat(secret <> "\n", 60)
}

const shapes = [
  "password=SECRET", "password: \"SECRET\"", "password = \"two SECRET words\"",
  "Authorization: Bearer SECRET", "DB_PASSWORD=SECRET",
  "<password>SECRET</password>", "sshpass -p 'SECRET' ssh host",
  "docker login -u bob -p SECRET reg.test",
  "JEV_API_KEY = { value = \"SECRET\" }",
  "machine h.test login bob password SECRET", "seed phrase: SECRET",
  "https://bob:SECRET@host.io/r",
  "-----BEGIN RSA PRIVATE KEY-----\nBLOCK\n-----END RSA PRIVATE KEY-----",
  "-----BEGIN RSA PRIVATE KEY-----\nBLOCK",
  "---------------BEGIN LND CIPHER SEED---------------\nBLOCK\n---------------END LND CIPHER SEED---------------",
  "Mnemonic:\nBLOCK", "password: |\n  INDENTED", "password:\n  SECRET",
]

fn secret_text(drawn: Int) -> String {
  let chars = ["Q", "Z", "X", "K", "W", "%", "!", "$"]
  let one = fn(i) { pick(chars, drawn / int.max(1, i + 1) + i) }

  "Q" <> string.concat(list.map(support.upto(12), one)) <> "Z"
}

/// The lines near the head cut (about line 28) and the tail start (about line
/// 70) of a text of `lines` lines, and the first and last few.
fn around_the_cuts(lines: Int) -> List(Int) {
  list.filter(support.upto(lines), fn(at) {
    at <= 4
    || { at >= 18 && at <= 40 }
    || { at >= 58 && at <= 80 }
    || at >= lines - 3
  })
}

/// The text with `shape` as one line at line `at`, and the secret in it.
fn build(at: Int, lines: Int, shape: String, secret: String) -> String {
  let held =
    shape
    |> string.replace("INDENTED", string.repeat("  " <> secret <> "\n", 60))
    |> string.replace("BLOCK", long_block(secret))
    |> string.replace("SECRET", secret)
  let before = list.take(filler(lines), at)
  let after = list.drop(filler(lines), at)

  string.concat(before) <> "\n" <> held <> "\n" <> string.concat(after)
}

fn windows(value: String) -> List(String) {
  let graphemes = string.to_graphemes(value)

  list.index_map(graphemes, fn(_, i) {
    string.concat(list.take(list.drop(graphemes, i), 3))
  })
  |> list.filter(fn(window) { string.length(window) == 3 })
}

/// The output, for a text cut with the small bounds.
fn cut(text: String) -> String {
  mask.bounded_with(mask.default, text, 400, 300, small)
}

pub fn a_short_text_is_masked_whole_test() {
  assert mask.bounded(
      mask.default,
      "key sk-abcdefghijklmnopqrstuvwx ok",
      10,
      10,
    )
    == "key [secret] ok"
}

pub fn a_long_text_keeps_a_head_and_a_tail_and_says_what_was_left_out_test() {
  let text = string.concat(filler(300))
  let got = cut(text)

  assert string.contains(got, mask.omitted_marker_start)
  assert string.starts_with(got, "alpha beta gamma delta")
  assert string.ends_with(string.trim(got), "alpha beta gamma delta")
  assert string.length(got) < string.length(text) / 2
}

pub fn no_secret_shows_wherever_it_is_around_either_cut_test() {
  // Every line from the start to the end, for every shape: the cuts are
  // crossed by each shape at each position.
  let lines = 90
  let leaks =
    list.flat_map(shapes, fn(shape) {
      list.filter_map(around_the_cuts(lines), fn(at) {
        let secret = secret_text(at)
        let got = cut(build(at - 1, lines, shape, secret))

        case list.any(windows(secret), string.contains(got, _)) {
          True ->
            Ok(
              string.inspect(string.slice(shape, 0, 30))
              <> " at "
              <> int.to_string(at),
            )
          False -> Error(Nil)
        }
      })
    })

  assert leaks == []
}

pub fn no_secret_shows_at_random_positions_and_sizes_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(400)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let generator =
    qcheck.tuple3(
      qcheck.bounded_int(0, 200),
      qcheck.bounded_int(60, 160),
      qcheck.bounded_int(0, 100),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(at, lines, which) = drawn
    let secret = secret_text(at + which)
    let got = cut(build(at % lines, lines, pick(shapes, which), secret))

    list.each(windows(secret), fn(window) {
      assert !string.contains(got, window)
    })
  })
}

pub fn a_quoted_value_whose_closing_quote_is_cut_away_is_masked_test() {
  // The text is one long line, so the head is cut at a space inside the quote.
  let secret = "QZQ7Z9X QZX79 ZQX7"
  let text =
    string.repeat("alpha ", 80)
    <> "password=\""
    <> secret
    <> string.repeat(" beta", 400)
    <> "\""
  let got = cut(text)

  assert !string.contains(got, "QZX79")
  assert !string.contains(got, "ZQX7")
}

pub fn a_tail_never_starts_inside_a_seed_list_or_a_block_scalar_test() {
  let secret = "Q7Z9XQ7Z9XZ"
  let list_text =
    string.concat(filler(40))
    <> "\nMnemonic:\n"
    <> string.repeat(secret <> "\n", 150)
    <> "\n"
    <> string.concat(filler(40))
  let scalar_text =
    string.concat(filler(40))
    <> "\npassword: |\n"
    <> string.repeat("  " <> secret <> "\n", 150)
    <> "\n"
    <> string.concat(filler(40))

  assert !string.contains(cut(list_text), "Q7Z9X")
  assert !string.contains(cut(scalar_text), "Q7Z9X")
}

// A quote is compared with the text that was rendered. Rendering clips the
// bounded text to its head and tail, so the middle that was left out is never
// in what a claim can quote, and a quote of the head or the tail still matches.
fn long_message() -> String {
  "start of the note, keep the cache layer exactly as it is\n\n"
  <> string.repeat("filler paragraph line of ordinary words here\n", 3000)
  <> "\n\nlast words of the message, ship it when checks are green"
}

/// How many claims the quote gets accepted as, for the long message.
fn accepted(quote: String) -> Int {
  let part = support.one_part([support.person(1, "Alice", long_message())])
  let assert [only] = part.records
  let item = support.claim_item("chose", "x", only.rid, quote, None)
  let done =
    validate.extract(
      answer.Extract([], [item], 0),
      part,
      validate.Context(1, 1, set.new(), []),
    )

  list.length(done.claims)
}

pub fn a_quote_inside_the_head_or_the_tail_of_a_cut_message_is_accepted_test() {
  let assert [only] =
    support.rendered([support.person(1, "Alice", long_message())])

  assert string.length(only.claimable) <= 1810
  assert string.contains(only.claimable, render.clip_marker)
  assert accepted("keep the cache layer exactly as it is") == 1
  assert accepted("ship it when checks are green") == 1
}

// A credential with no key: a vendor prefix and thirty letters. Cut below
// sixteen characters it no longer looks like one, so the cut must not leave
// part of it.
const token = "sk-QZKWQZKWQZKWQZKWQZKWQZKWQZKWQZ"

/// The whole numbers from `from` to `to`, both included.
fn span(from: Int, to: Int) -> List(Int) {
  list.map(support.upto(to - from + 1), fn(i) { from + i - 1 })
}

/// The head's size under the small bounds: 400 shown and 300 of margin.
const head_bytes = 700

fn shows_part_of_the_token(got: String) -> Bool {
  list.any(windows(token), string.contains(got, _))
}

/// The filler with the token placed after `at` of its characters, set apart by
/// characters that are not part of a run.
fn with_token_at(filler: String, at: Int) -> String {
  string.slice(filler, 0, at)
  <> "/"
  <> token
  <> "/"
  <> string.slice(filler, at, 4000)
}

pub fn a_complete_token_with_no_key_is_masked_so_the_sweeps_mean_something_test() {
  assert mask.text(mask.default, "see /" <> token <> "/ here")
    == "see /[secret]/ here"
}

pub fn a_head_cut_inside_a_token_on_one_unbroken_line_shows_no_part_of_it_test() {
  // No space and no line break: the head is cut inside a run, and there is no
  // tail. The token is at every offset from before the cut to after it.
  let filler = string.repeat("alpha/beta/gamma/", 250)

  list.each(span(head_bytes - 45, head_bytes + 10), fn(at) {
    let got = cut(with_token_at(filler, at))

    assert string.contains(got, mask.omitted_marker_start)
    assert !shows_part_of_the_token(got)
  })
}

pub fn the_same_with_multi_byte_characters_at_the_cut_test() {
  let filler = string.repeat("añé€/", 800)

  list.each(span(head_bytes - 45, head_bytes + 10), fn(at) {
    assert !shows_part_of_the_token(cut(with_token_at(filler, at)))
  })
}

pub fn the_same_with_a_run_of_nothing_but_credential_characters_test() {
  // Not even a separator before the cut: the head is all one run, and the
  // marker alone is shown.
  let got = cut(string.repeat("a", 3000))

  assert got == "\n[… 3000 bytes left out …]\n"
}

pub fn lines_ending_in_carriage_returns_and_a_token_near_the_cut_show_no_part_of_it_test() {
  list.each(span(18, 38), fn(line) {
    list.each(span(0, 9), fn(pad) {
      let lines =
        list.map(support.upto(120), fn(i) {
          case i == line {
            True -> string.repeat("a", pad) <> " /" <> token <> "/\r\n"
            False -> "alpha beta gamma delta\r\n"
          }
        })

      assert !shows_part_of_the_token(cut(string.concat(lines)))
    })
  })
}

pub fn an_indented_window_at_the_end_has_no_tail_and_shows_no_token_test() {
  // The last lines are indented, so no tail can start in them.
  list.each(span(100, 150), fn(at) {
    let lines =
      list.map(support.upto(150), fn(i) {
        case i == at {
          True -> "  see /" <> token <> "/\n"
          False ->
            case i > 95 {
              True -> "  alpha beta gamma delta\n"
              False -> "alpha beta gamma delta\n"
            }
        }
      })
    let got = cut(string.concat(lines))

    assert string.ends_with(got, " bytes left out …]\n")
    assert !shows_part_of_the_token(got)
  })
}

pub fn a_quote_that_spans_the_cut_is_refused_test() {
  assert accepted("ordinary words here […] last words of the message") == 0
  assert accepted("exactly as it is [… 120000 bytes left out …] last") == 0
}
