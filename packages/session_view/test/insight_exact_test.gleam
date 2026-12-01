//// Masking exact secret values: every form, every alignment, overlaps, cuts,
//// and the rules that keep a value out of anything printed.
////
//// The oracle writes its own forms. JSON comes from the real `core/json`
//// encoder, percent-encoding is written out here, and the characters of a
//// base64 form that a value fixes are found by encoding the value between
//// three different fillers and keeping the characters on which all three agree.
//// None of it calls `exact`. A value is built from letters, digits and a few
//// marks, the text around it from characters that no form can contain, and
//// the check is that no three characters in a row of any form remain in the
//// output. A value that holds non-ASCII text is checked by example, because no
//// such filler exists for it.

import core/json
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import insight_support as support
import qcheck
import session_view/insight/exact
import session_view/insight/mask
import session_view/insight/render

const seed = 20_261_250

// What a value is built from: letters, digits and the marks that make a
// JSON, URL and shell escape differ.
const alphabet =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\"\\/+ %=_-.~"

// Text around a value. No encoding of an ASCII value holds any of it.
const filler = "§é¿¡ ¶"

const marker = "[secret]"

// The integers from `from` to `to`, both included.
fn span(from: Int, to: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, int.max(to - from + 1, 0)), fn(_, i) {
    from + i
  })
}

fn value_from(picks: List(Int)) -> String {
  picks
  |> list.map(fn(n) { string.slice(alphabet, n % string.length(alphabet), 1) })
  |> string.concat
}

// The policy for values the test expects to be accepted. A refusal fails the
// test here and does not fall back to a policy with no values, which would make
// every "nothing survives" check below pass for the wrong reason.
fn policy(values: List(String)) -> mask.Policy {
  let assert Ok(found) = mask.with_secrets(mask.default, values)
    as "the test's values are within the bounds"

  found
}

// ---------------------------------------------------------------------------
// The oracle's forms
// ---------------------------------------------------------------------------

fn json_form(value: String) -> String {
  let quoted = json.to_string(json.String(value))

  string.slice(quoted, 1, string.length(quoted) - 2)
}

fn percent_form(value: String, upper: Bool, plus: Bool) -> String {
  bytes_of(bit_array.from_string(value), [])
  |> list.map(fn(n) {
    let unreserved =
      { n >= 48 && n <= 57 }
      || { n >= 65 && n <= 90 }
      || { n >= 97 && n <= 122 }
      || n == 45
      || n == 46
      || n == 95
      || n == 126

    case n == 32, unreserved {
      True, _ ->
        case plus {
          True -> "+"
          False -> "%20"
        }
      _, True -> bit_text(n)
      _, False -> {
        let hex = string.pad_start(int.to_base16(n), 2, "0")

        case upper {
          True -> "%" <> hex
          False -> "%" <> string.lowercase(hex)
        }
      }
    }
  })
  |> string.concat
}

fn bytes_of(bits: BitArray, found: List(Int)) -> List(Int) {
  case bits {
    <<byte, rest:bytes>> -> bytes_of(rest, [byte, ..found])
    _ -> list.reverse(found)
  }
}

fn bit_text(n: Int) -> String {
  case bit_array.to_string(<<n>>) {
    Ok(text) -> text
    Error(Nil) -> ""
  }
}

// The characters of the value inside base64 text, after `before` bytes and
// before `after` bytes of other content, that the value alone fixes. Found by
// encoding the value between three fillers and keeping the characters on which
// they all agree. `url` chooses the alphabet and `end` the padded end.
fn fixed_run(value: String, before: Int, after: Int, url: Bool) -> String {
  let make = fn(byte) {
    let pad = fn(n) { bit_array.concat(list.repeat(<<byte>>, n)) }
    let whole =
      bit_array.concat([pad(before), bit_array.from_string(value), pad(after)])

    case url {
      True -> bit_array.base64_url_encode(whole, after == 0)
      False -> bit_array.base64_encode(whole, after == 0)
    }
  }
  let a = string.to_graphemes(make(0))
  let b = string.to_graphemes(make(255))
  let c = string.to_graphemes(make(85))

  list.zip(list.zip(a, b), c)
  |> list.map(fn(trio) {
    case trio.0.0 == trio.0.1 && trio.0.0 == trio.1 {
      True -> trio.0.0
      False -> "\u{0}"
    }
  })
  |> string.concat
  |> string.split("\u{0}")
  |> list.sort(fn(x, y) { int.compare(string.length(y), string.length(x)) })
  |> list.first
  |> result_or("")
}

fn result_or(found: Result(String, Nil), otherwise: String) -> String {
  case found {
    Ok(text) -> text
    Error(Nil) -> otherwise
  }
}

// Every form the oracle expects to be gone, as the strings that are fixed by
// the value alone.
fn forms(value: String) -> List(String) {
  let base = [
    value,
    json_form(value),
    string.replace(json_form(value), "/", "\\/"),
    percent_form(value, True, False),
    percent_form(value, False, False),
    percent_form(value, True, True),
    percent_form(value, False, True),
  ]
  let encoded =
    list.flat_map([0, 1, 2], fn(before) {
      list.flat_map([0, 1, 2, 3], fn(after) {
        [
          fixed_run(value, before, after, False),
          fixed_run(value, before, after, True),
        ]
      })
    })

  list.append(base, encoded)
}

// Whether any three characters in a row of `form` appear in `output`.
fn leaks(output: String, form: String) -> Bool {
  let size = string.length(form)

  list.any(span(0, int.max(size - 3, -1)), fn(i) {
    size >= 3 && string.contains(output, string.slice(form, i, 3))
  })
}

fn output_of(
  policy: mask.Policy,
  before: String,
  inside: String,
  after: String,
) -> String {
  mask.text(policy, before <> inside <> after)
  |> string.replace(marker, "§")
}

// ---------------------------------------------------------------------------
// Examples
// ---------------------------------------------------------------------------

const secret = "correct horse battery staple"

pub fn a_value_in_plain_text_is_masked_test() {
  assert mask.text(policy([secret]), "pw is " <> secret <> ", ok")
    == "pw is [secret], ok"
}

pub fn text_with_no_value_is_exactly_what_it_was_test() {
  let text = "nothing to hide here, only ordinary words 12345\n  and indent"

  assert mask.text(policy([secret]), text) == mask.text(mask.default, text)
  assert mask.bounded(policy([secret]), text, 10, 10)
    == mask.bounded(mask.default, text, 10, 10)
}

pub fn a_value_in_a_json_string_is_masked_with_quotes_and_slashes_test() {
  let value = "a\"quote\\and/slash\nnewline and more text"
  let escaped = json_form(value)
  let slashed = string.replace(escaped, "/", "\\/")
  let on = policy([value])

  assert mask.text(on, "{\"k\":\"" <> escaped <> "\"}")
    == "{\"k\":\"[secret]\"}"
  assert mask.text(on, "{\"k\":\"" <> slashed <> "\"}")
    == "{\"k\":\"[secret]\"}"
  assert mask.text(on, "raw " <> value <> " end") == "raw [secret] end"
}

pub fn a_value_in_a_url_is_masked_in_both_cases_and_with_a_plus_test() {
  let value = "p@ss word/with:marks=1"
  let on = policy([value])

  list.each(
    [
      percent_form(value, True, False),
      percent_form(value, False, False),
      percent_form(value, True, True),
      percent_form(value, False, True),
    ],
    fn(form) {
      assert mask.text(on, "https://h/?q=" <> form <> "&x=1")
        == "https://h/?q=[secret]&x=1"
    },
  )
}

pub fn a_value_inside_base64_is_masked_at_each_alignment_test() {
  let value = "tok3n-with-enough-length"
  let on = policy([value])

  list.each([0, 1, 2], fn(before) {
    list.each([0, 1, 2], fn(after) {
      let wrap = fn(byte, n) { bit_array.concat(list.repeat(<<byte>>, n)) }
      let whole =
        bit_array.concat([
          wrap(0xF0, before),
          bit_array.from_string(value),
          wrap(0x80, after),
        ])

      list.each(
        [
          bit_array.base64_encode(whole, True),
          bit_array.base64_encode(whole, False),
          bit_array.base64_url_encode(whole, True),
          bit_array.base64_url_encode(whole, False),
        ],
        fn(text) {
          let output = mask.text(on, "§ " <> text <> " §")

          assert !leaks(
            string.replace(output, marker, "§"),
            fixed_run(value, before, after, False),
          )
          assert !leaks(
            string.replace(output, marker, "§"),
            fixed_run(value, before, after, True),
          )
        },
      )
    })
  })
}

pub fn a_short_or_repeated_value_is_counted_and_not_matched_test() {
  let on = policy(["seven77", "x", "aaaaaaaaaaaa", "ok value long enough"])

  assert mask.secrets_skipped(on) == 3
  assert mask.text(on, "seven77 x aaaaaaaaaaaa") == "seven77 x aaaaaaaaaaaa"
  assert mask.text(on, "ok value long enough") == "[secret]"

  // Eight bytes is the least that matches, and counts bytes.
  assert mask.text(policy(["12345678"]), "a 12345678 b") == "a [secret] b"
  assert mask.text(policy(["éàéà"]), "a éàéà b") == "a [secret] b"
  assert mask.text(policy(["éàé"]), "a éàé b") == "a éàé b"
}

pub fn more_than_128_distinct_values_are_refused_and_128_are_not_test() {
  let many = fn(n) {
    list.map(span(1, n), fn(i) { "value-number-" <> int.to_string(i) })
  }

  assert mask.with_secrets(mask.default, many(129))
    == Error(exact.TooManyValues(129))
  assert case mask.with_secrets(mask.default, many(128)) {
    Ok(_) -> True
    Error(_) -> False
  }

  // The same value twice is one value.
  assert case
    mask.with_secrets(mask.default, list.append(many(128), many(128)))
  {
    Ok(_) -> True
    Error(_) -> False
  }
}

pub fn a_value_inside_another_leaves_no_part_of_either_test() {
  let outer = "prefix-inner-secret-suffix"
  let inner = "inner-secret"
  let on = policy([inner, outer])

  assert mask.text(on, "a " <> outer <> " b") == "a [secret] b"
  assert mask.text(policy([outer, inner]), "a " <> outer <> " b")
    == "a [secret] b"
  assert mask.text(on, "a " <> inner <> " b") == "a [secret] b"
}

pub fn overlapping_values_are_masked_as_one_stretch_test() {
  let on = policy(["abcdefghij", "fghijklmno"])

  assert mask.text(on, "x abcdefghijklmno y") == "x [secret] y"
}

pub fn adjacent_values_leave_nothing_between_them_test() {
  let on = policy(["first-value-here", "second-value-here"])
  let output = mask.text(on, "first-value-heresecond-value-here")

  assert output == "[secret][secret]"
}

pub fn the_same_value_in_two_forms_next_to_each_other_is_masked_test() {
  let value = "a\"b-long-enough-value"

  assert mask.text(policy([value]), value <> " " <> json_form(value))
    == "[secret] [secret]"
}

pub fn a_value_with_unicode_is_masked_raw_json_and_percent_test() {
  let value = "pässwörd-日本語-🙂-long"
  let on = policy([value])

  assert mask.text(on, "a " <> value <> " b") == "a [secret] b"
  assert mask.text(on, "a " <> percent_form(value, True, False) <> " b")
    == "a [secret] b"
  assert mask.text(on, "a " <> percent_form(value, False, False) <> " b")
    == "a [secret] b"
  assert mask.text(on, "a " <> json_form(value) <> " b") == "a [secret] b"
}

pub fn a_value_with_newlines_is_masked_only_whole_test() {
  let value = "line one of it\nline two of it"
  let on = policy([value])

  assert mask.text(on, "a " <> value <> " b") == "a [secret] b"
  assert mask.text(on, "a line one of it\nsomething else line two of it b")
    == "a line one of it\nsomething else line two of it b"
}

pub fn a_policy_never_shows_a_value_when_printed_test() {
  let value = "the-quick-brown-fox-0123456789"
  let on = policy([value])
  let shown = string.inspect(on)

  assert !string.contains(shown, "quick")
  assert !string.contains(shown, "0123")
  assert !string.contains(
    string.inspect(mask.with_secrets(mask.default, [value])),
    "quick",
  )
  assert !string.contains(
    string.inspect(mask.with_secrets(mask.default, [value, value, "x"])),
    "brown",
  )
}

pub fn a_refusal_names_a_count_and_never_a_value_test() {
  let values =
    list.map(span(1, 200), fn(i) { "secret-material-" <> int.to_string(i) })

  assert !string.contains(
    string.inspect(mask.with_secrets(mask.default, values)),
    "material",
  )
}

// ---------------------------------------------------------------------------
// Properties
// ---------------------------------------------------------------------------

// A value of any length from 8 to 40, embedded as it is, JSON-escaped and
// percent-encoded, at any offset among text no form can contain, leaves no run
// of three characters of any form behind, with shape masking running too.
pub fn no_form_of_a_value_survives_at_any_offset_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(seed))
  let generator =
    qcheck.tuple3(
      qcheck.generic_list(qcheck.bounded_int(0, 200), qcheck.bounded_int(8, 40)),
      qcheck.bounded_int(0, 30),
      qcheck.bounded_int(0, 30),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(picks, left, right) = drawn
    let value = value_from(picks)
    let on = policy([value])
    let before = string.repeat(filler, left)
    let after = string.repeat(filler, right)

    list.each(
      [
        value,
        json_form(value),
        string.replace(json_form(value), "/", "\\/"),
        percent_form(value, True, False),
        percent_form(value, False, True),
      ],
      fn(form) {
        let output = output_of(on, before, form, after)

        list.each(forms(value), fn(piece) {
          assert !leaks(output, piece)
        })
      },
    )
  })
}

// The same, for a value inside base64 text at every alignment, and with the
// text ending after it, padded or not.
pub fn no_fixed_character_of_a_base64_form_survives_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(seed + 1))
  let generator =
    qcheck.tuple4(
      qcheck.generic_list(qcheck.bounded_int(0, 200), qcheck.bounded_int(8, 40)),
      qcheck.bounded_int(0, 2),
      qcheck.bounded_int(0, 3),
      qcheck.bounded_int(0, 1),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(picks, before, after, url) = drawn
    let value = value_from(picks)
    let on = policy([value])
    let pad = fn(byte, n) { bit_array.concat(list.repeat(<<byte>>, n)) }
    let whole =
      bit_array.concat([
        pad(0xF0, before),
        bit_array.from_string(value),
        pad(0x80, after),
      ])
    let text = case url, after {
      0, 0 -> bit_array.base64_encode(whole, True)
      0, _ -> bit_array.base64_encode(whole, False)
      _, 0 -> bit_array.base64_url_encode(whole, True)
      _, _ -> bit_array.base64_url_encode(whole, False)
    }
    let output = output_of(on, filler, text, filler)

    list.each(forms(value), fn(piece) {
      assert !leaks(output, piece)
    })
  })
}

// The same, for a value inside base64 text, with every combination and none
// drawn at random: the three alignments, the four numbers of bytes after the
// value, padded and unpadded, both alphabets, and values from 8 to 13 bytes,
// which is each remainder of 3 twice. That is 3 x 4 x 2 x 2 x 6 = 288 cases, and
// each is checked against every form the oracle writes, `forms(value)`, and
// against the run its own alignment fixes. One exception, stated here and made
// in the code: when the text is padded and bytes follow the value, a base64
// form that ends in padding shares its `=` with the padding of the text, which
// is not part of the secret, so the trailing `=` of the base64 forms is removed
// before the check in those cases only. The raw, JSON and percent forms are
// never changed. At least one case in the URL alphabet holds a `-` or `_`, so
// that alphabet's own characters are among those checked.
pub fn no_fixed_character_of_a_base64_form_survives_in_any_combination_test() {
  let cases =
    list.flat_map(span(8, 13), fn(size) {
      list.flat_map(span(0, 2), fn(before) {
        list.flat_map(span(0, 3), fn(after) {
          list.flat_map([True, False], fn(padded) {
            list.map([True, False], fn(url) {
              #(size, before, after, padded, url)
            })
          })
        })
      })
    })

  assert list.length(cases) == 288

  assert list.any(cases, fn(one) {
    let #(size, before, after, padded, url) = one

    url
    && {
      let text = base64_case(size, before, after, padded, url).1

      string.contains(text, "-") || string.contains(text, "_")
    }
  })
    as "a URL-alphabet case writes one of the characters only that alphabet has"

  list.each(cases, fn(one) {
    let #(size, before, after, padded, url) = one
    let #(value, text) = base64_case(size, before, after, padded, url)
    let on = policy([value])
    let output = output_of(on, filler, text, filler)
    let encoded = base64_forms(value)

    list.each(forms(value), fn(piece) {
      let shared_padding = padded && after > 0 && list.contains(encoded, piece)
      let checked = case shared_padding {
        True -> without_padding(piece)
        False -> piece
      }

      assert !leaks(output, checked)
    })

    // The run this alignment and ending fix, which is also one of the forms.
    let fixed = fixed_run(value, before, after, url)

    assert string.length(fixed) >= 8
    assert !leaks(output, fixed)
  })
}

// A newline's four high bits are zero, the same as base64 padding, so the
// trimmed value's own end form matches inside longer text too. `abcdefghij\n`
// followed by `xyzw` is `YWJjZGVmZ2hpagp4eXp3`. The `g` is two bits of the `j` and
// the four high bits of what follows, which are zero for a newline, so both
// patterns remove it, and the `p` (four bits of the newline and two of the `x`)
// stays in both. `abcdefghij` alone ends `...pag`, which is a prefix of this
// text, so it removes the `g` here as well.
pub fn a_newline_has_zero_high_bits_so_the_trimmed_end_form_removes_the_g_too_test() {
  let text = filler <> "YWJjZGVmZ2hpagp4eXp3" <> filler

  assert mask.text(policy(["abcdefghij\n"]), text)
    == filler <> "[secret]p4eXp3" <> filler
  assert mask.text(policy(["abcdefghij"]), text)
    == filler <> "[secret]p4eXp3" <> filler
}

// A space at the start of a value is two bits and four bits of the characters
// around it in base64, and the trimmed value cannot remove them. ` abcdefghij`
// is `IGFiY2RlZmdoaWo`: the `G` is the low two bits of the space and the high
// four bits of the `a`. The value with its space removes all of it, and the
// trimmed value alone leaves `IG`.
pub fn a_space_before_a_value_is_removed_with_the_untrimmed_pattern_test() {
  let text = filler <> "IGFiY2RlZmdoaWo" <> filler

  assert mask.text(policy([" abcdefghij"]), text)
    == filler <> "[secret]" <> filler
  assert mask.text(policy(["abcdefghij"]), text)
    == filler <> "IG[secret]" <> filler
}

// A space at the end of a value, with bytes after it. `abcdefghij xyz` is
// `YWJjZGVmZ2hpaiB4eXo`: the `i` is the low two bits of the `j` and the high four
// bits of the space. The value with its space removes through the `i`, and stops
// before the `B` (the low four bits of the space and the high two of the `x`).
// The trimmed value alone fixes only through the `h` and leaves `iB4eXo`.
pub fn a_space_after_a_value_is_removed_with_the_untrimmed_pattern_test() {
  let text = filler <> "YWJjZGVmZ2hpaiB4eXo" <> filler

  assert mask.text(policy(["abcdefghij "]), text)
    == filler <> "[secret]B4eXo" <> filler
  assert mask.text(policy(["abcdefghij"]), text)
    == filler <> "[secret]iB4eXo" <> filler
}

// What the pattern with the newline removes, worked out from the matcher's
// forms. Besides the characters a value fixes inside longer text, the matcher
// holds its whole encoding for a text that ends there, unpadded and padded.
// `abcdefghij` ends `...pag` and `abcdefghij\n` ends `...pago`, padded `ago=`.
// The `o` comes from the newline and the padding bits, and the `=` is padding:
// they are not more of the secret's own text. The trimmed value alone removes
// `...pag` and leaves them, and the value with its newline removes them too.
pub fn a_value_with_a_newline_loses_its_whole_base64_at_the_end_of_a_text_test() {
  let value = policy(["abcdefghij\n"])
  let trimmed = policy(["abcdefghij"])

  assert mask.text(value, filler <> "YWJjZGVmZ2hpago" <> filler)
    == filler <> "[secret]" <> filler
  assert mask.text(value, filler <> "YWJjZGVmZ2hpago=" <> filler)
    == filler <> "[secret]" <> filler
  // The trimmed value ends `...pag`, and removes all of that text.
  assert mask.text(trimmed, filler <> "YWJjZGVmZ2hpag" <> filler)
    == filler <> "[secret]" <> filler
  // The trimmed value alone leaves the characters of the newline.
  assert mask.text(trimmed, filler <> "YWJjZGVmZ2hpago" <> filler)
    == filler <> "[secret]o" <> filler
  assert mask.text(trimmed, filler <> "YWJjZGVmZ2hpago=" <> filler)
    == filler <> "[secret]o=" <> filler
}

// A value of distinct characters, so no part of it repeats inside itself, and
// the base64 text that holds it after `before` bytes and before `after` bytes.
fn base64_case(
  size: Int,
  before: Int,
  after: Int,
  padded: Bool,
  url: Bool,
) -> #(String, String) {
  let value = value_from(list.map(span(1, size), fn(i) { i * 5 + size }))
  let pad = fn(byte, n) { bit_array.concat(list.repeat(<<byte>>, n)) }
  let whole =
    bit_array.concat([
      pad(0xF0, before),
      bit_array.from_string(value),
      pad(0x80, after),
    ])
  let text = case url {
    False -> bit_array.base64_encode(whole, padded)
    True -> bit_array.base64_url_encode(whole, padded)
  }

  #(value, text)
}

// The base64 forms among `forms(value)`: the run each alignment, ending and
// alphabet fixes.
fn base64_forms(value: String) -> List(String) {
  list.flat_map(span(0, 2), fn(before) {
    list.flat_map(span(0, 3), fn(after) {
      [
        fixed_run(value, before, after, False),
        fixed_run(value, before, after, True),
      ]
    })
  })
}

fn without_padding(form: String) -> String {
  case string.ends_with(form, "=") {
    True -> without_padding(string.drop_end(form, 1))
    False -> form
  }
}

// Values that overlap or contain one another, in any order, in any list order.
pub fn overlapping_and_nested_values_leave_nothing_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(seed + 2))
  let generator =
    qcheck.tuple3(
      qcheck.generic_list(
        qcheck.bounded_int(0, 200),
        qcheck.bounded_int(20, 40),
      ),
      qcheck.bounded_int(8, 12),
      qcheck.bounded_int(0, 8),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(picks, size, shift) = drawn
    let whole = value_from(picks)
    let first = string.slice(whole, 0, size + shift)
    let second = string.slice(whole, shift, string.length(whole))
    let inner = string.slice(whole, 2, size)
    let both = [first, second, inner, whole]

    list.each([both, list.reverse(both)], fn(values) {
      let output = output_of(policy(values), filler, whole, filler)

      list.each(values, fn(value) {
        list.each(forms(value), fn(piece) {
          assert !leaks(output, piece)
        })
      })
    })
  })
}

// ---------------------------------------------------------------------------
// The cut
// ---------------------------------------------------------------------------

// `bounded` cuts a long text to a head and a tail. A value whose bytes cross
// either cut must leave no fragment, because the exact pass runs over the whole
// text before the cut. The value is plain words, so no shape rule masks it and
// the exact pass is the only thing that can remove it.
const cut_value = "violet river stone harbor lamp"

fn cut_text(at: Int, form: String) -> String {
  cut_text_of(
    "an ordinary line of text that carries no secret at all\n",
    at,
    form,
  )
}

fn cut_text_of(line: String, at: Int, form: String) -> String {
  let body = string.repeat(line, 14)

  string.slice(body, 0, at)
  <> form
  <> string.slice(body, at, string.length(body))
}

// Head bytes are 100 + 20 and tail bytes 100 + 20, and the text is about 780.
fn cut_bounds() -> mask.Bounds {
  mask.Bounds(whole_bytes: 300, margin: 20)
}

pub fn a_value_at_every_position_around_the_cut_leaves_no_fragment_test() {
  let on = policy([cut_value])
  let size = string.length(cut_text(0, cut_value))

  // Positions across the end of the head, and across the start of the tail.
  let positions = list.append(span(60, 180), span(size - 200, size - 60))

  list.each(positions, fn(at) {
    let output =
      mask.bounded_with(on, cut_text(at, cut_value), 100, 100, cut_bounds())

    assert !string.contains(output, "violet")
    assert !string.contains(output, "harbor")
    assert !string.contains(output, "lamp")
  })
}

pub fn the_test_would_see_the_value_without_the_pass_test() {
  let size = string.length(cut_text(0, cut_value))
  let seen =
    list.filter(span(0, size), fn(at) {
      string.contains(
        mask.bounded_with(
          mask.default,
          cut_text(at, cut_value),
          100,
          100,
          cut_bounds(),
        ),
        "harbor",
      )
    })

  // Without the pass the value shows for many positions, so the test above
  // can fail.
  assert list.length(seen) > 100
}

pub fn every_form_near_the_cut_leaves_no_fragment_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(60)
    |> qcheck.with_seed(qcheck.seed(seed + 3))
  let generator =
    qcheck.tuple2(qcheck.bounded_int(20, 180), qcheck.bounded_int(0, 4))

  qcheck.run(config, generator, fn(drawn) {
    let #(at, which) = drawn
    let value = "violet river stone harbor lamp"
    let form = case which {
      0 -> value
      1 -> json_form(value <> "\"/\"")
      2 -> percent_form(value, True, False)
      3 -> percent_form(value, False, True)
      _ -> string.replace(json_form(value <> "/"), "/", "\\/")
    }
    let known = case which {
      1 -> value <> "\"/\""
      4 -> value <> "/"
      _ -> value
    }
    let output =
      mask.bounded_with(
        policy([known]),
        cut_text_of("§é¿¡ ¶ §é¿¡ ¶ §é¿¡ ¶ §é¿¡ ¶ §é¿¡ ¶ §é¿¡ ¶\n", at, form),
        100,
        100,
        cut_bounds(),
      )
      |> string.replace(marker, "§")

    list.each(forms(known), fn(piece) {
      assert !leaks(output, piece)
    })
  })
}

// 128 values and a long text through the renderer, which cuts the text after
// the exact pass has read all of it. The values are plain words with no digit,
// so no shape rule masks them: they survive a renderer that holds no values
// (checked first), and only the exact pass removes them.
pub fn the_renderer_removes_128_values_from_a_long_text_test() {
  let values =
    list.map(span(1, 128), fn(i) { "violet harbor lamp " <> letters_of(i) })
  let assert Ok(on) = mask.sending([], None, values)
  let words =
    list.map(span(1, 40_000), fn(i) {
      case i % 300 == 0 {
        True -> "x " <> value_at(values, i / 300)
        False -> "word" <> int.to_string(i % 97)
      }
    })
  // A value at the start and at the end too, which the rendered text keeps
  // whatever it cuts out of the middle.
  let text =
    "agent says: "
    <> value_at(values, 0)
    <> " "
    <> string.join(words, " ")
    <> " "
    <> value_at(values, 127)
  let shown = fn(sending) {
    render.parts([support.agent(1, text)], None, sending)
    |> list.flat_map(fn(part) { list.map(part.records, fn(r) { r.text }) })
  }
  let without = shown(support.sending())

  // Without the values the same words reach the request, so the check below
  // would fail if the pass did nothing. The rendered text is cut to its head and
  // its tail, so it holds the first of the values.
  assert list.length(without) == 1
  assert list.all(without, fn(t) { string.contains(t, "violet harbor lamp") })
  assert string.contains(
    mask.text(mask.default, text),
    "violet harbor lamp " <> letters_of(1),
  )

  // With them none of the words remain, in the rendered text or in the whole.
  let masked = shown(on)

  assert list.length(masked) == 1
  assert list.all(masked, fn(t) { !string.contains(t, "violet harbor") })
  assert string.contains(mask.text(mask.policy_of(on), text), marker)
  assert !string.contains(mask.text(mask.policy_of(on), text), "violet harbor")
}

// A distinct run of letters for each number: base 26, with no digit in it.
fn letters_of(i: Int) -> String {
  case i < 26 {
    True -> string.slice("abcdefghijklmnopqrstuvwxyz", i, 1)
    False -> letters_of(i / 26) <> letters_of(i % 26)
  }
}

fn value_at(values: List(String), i: Int) -> String {
  case list.drop(values, i % 128) {
    [first, ..] -> first
    [] -> ""
  }
}
