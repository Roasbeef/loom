//// The bounds of the exact matcher: how many values, how big each is and how
//// big they are together, what a refusal says, how whitespace around a value is
//// read, and that a mask for a request cannot be made without its values.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insight_support as support
import session_view/insight/exact
import session_view/insight/mask

// A text of `n` bytes that is not one repeated character.
fn value_of(n: Int, tag: Int) -> String {
  let head = "v" <> int.to_string(tag) <> "-"

  let whole = head <> string.repeat("ab", { n - string.length(head) } / 2 + 1)

  string.slice(whole, 0, n)
}

pub fn a_value_of_4096_bytes_is_kept_and_one_more_byte_is_refused_test() {
  assert case exact.build([value_of(4096, 1)]) {
    Ok(_) -> True
    Error(_) -> False
  }
  assert exact.build([value_of(4097, 1)]) == Error(exact.ValueTooLong(4097))
}

pub fn the_values_together_are_held_to_16384_bytes_test() {
  let of = fn(count) {
    list.map(support.upto(count), fn(i) { value_of(4096, i) })
  }

  assert case exact.build(of(4)) {
    Ok(_) -> True
    Error(_) -> False
  }
  assert exact.build(of(5)) == Error(exact.ValuesTooLong(5 * 4096))
}

// The automaton is built from what is matched, and a value with whitespace
// around it is matched twice: without the whitespace and as it is. The total
// that bounds the work counts both, so 128 values of 63 bytes with a space on
// each side are 128 patterns of 63 and 128 of 65, which is 16,384 bytes and is
// accepted, and one more byte in one value is 16,386 and is refused before the
// automaton is built. The bytes of the values as given are only 8,320 in both.
pub fn the_trimmed_copies_count_towards_the_total_test() {
  let padded = fn(core) { " " <> core <> " " }
  let at_the_limit =
    list.map(support.upto(128), fn(i) { padded(value_of(63, i)) })
  let over =
    list.map(support.upto(128), fn(i) {
      case i {
        1 -> padded(value_of(64, i))
        _ -> padded(value_of(63, i))
      }
    })

  assert case exact.build(at_the_limit) {
    Ok(_) -> True
    Error(_) -> False
  }
  assert exact.build(over) == Error(exact.ValuesTooLong(16_386))
}

// A value and the same value with a newline share the trimmed pattern, which is
// one pattern, counted once and built once. Eight pairs of a core of 1,000 bytes
// and the core with a newline are 8 x (1,000 + 1,001) = 16,008 bytes of patterns,
// and counting the trimmed copy twice would make them 24,008. A ninth pair is
// 18,009 and is refused with that number. Both values of a pair are still masked.
pub fn a_pattern_two_values_share_counts_once_test() {
  let core = fn(i) { value_of(1000, i) }
  let pairs = fn(count) {
    list.flat_map(support.upto(count), fn(i) { [core(i), core(i) <> "\n"] })
  }

  let assert Ok(on) = mask.sending([], None, pairs(8))
  let policy = mask.policy_of(on)

  assert mask.skipped(on) == 0
  assert mask.text(policy, "a " <> core(3) <> " b") == "a [secret] b"
  assert mask.text(policy, "a " <> core(3) <> "\n b") == "a [secret] b"
  assert exact.build(pairs(9)) == Error(exact.ValuesTooLong(18_009))
}

// A value of only whitespace matches ordinary whitespace wherever it occurs, so
// it is not matched and is counted as skipped, though it is long enough and has
// more than one character.
pub fn a_value_of_only_whitespace_is_skipped_and_masks_nothing_test() {
  let blank = "  \n \t \n   "
  let assert Ok(on) = mask.sending([], None, [blank, "a value long enough"])
  let policy = mask.policy_of(on)

  assert mask.skipped(on) == 1
  assert mask.secrets_skipped(policy) == 1
  assert mask.text(policy, "one  \n \t \n   two") == "one  \n \t \n   two"
  assert mask.text(policy, "a value long enough") == "[secret]"
}

// A value too short without its whitespace and long enough with it is matched
// as it is, whether the whitespace is a newline or a space at either end.
pub fn a_value_long_enough_only_with_its_whitespace_is_matched_as_it_is_test() {
  let assert Ok(on) = mask.sending([], None, ["  abcdefg ", "hijklmn\n"])
  let policy = mask.policy_of(on)

  assert mask.secrets_skipped(policy) == 0
  assert mask.text(policy, "x   abcdefg  y") == "x [secret] y"
  assert mask.text(policy, "x abcdefg y") == "x abcdefg y"
  assert mask.text(policy, "x hijklmn\ny") == "x [secret]y"
  assert mask.text(policy, "x hijklmn y") == "x hijklmn y"
}

// Values too short or of one repeated character are not matched, so they cost
// nothing and do not count towards the total: five of 4,096 bytes of one
// character together pass the 16,384 that five matched values would not.
pub fn values_that_are_not_matched_do_not_count_towards_the_total_test() {
  let of = fn(count) {
    list.map(support.upto(count), fn(i) {
      string.repeat(string.slice("abcdefghij", i, 1), 4096)
    })
  }
  let assert Ok(on) = mask.sending([], None, of(5))

  assert mask.skipped(on) == 5
}

// The same value twice is one value, and counts once towards the total.
pub fn a_repeated_value_counts_once_in_the_total_test() {
  let one = value_of(4096, 1)

  assert case exact.build(list.repeat(one, 20)) {
    Ok(_) -> True
    Error(_) -> False
  }
}

// A refusal carries a number and never a value.
pub fn a_refusal_carries_only_a_number_test() {
  let secret = "the-quick-brown-fox-" <> string.repeat("z", 5000)

  assert exact.build([secret]) == Error(exact.ValueTooLong(5020))
  assert !string.contains(string.inspect(exact.build([secret])), "quick")
  assert string.contains(string.inspect(exact.build([secret])), "5020")
  assert !string.contains(string.inspect(exact.build([secret])), "zzzz")
}

pub fn the_count_is_still_refused_first_test() {
  let many = list.map(support.upto(129), fn(i) { value_of(20, i) })

  assert exact.build(many) == Error(exact.TooManyValues(129))
}

// A command's output ends in a newline that the secret does not, so a value is
// matched without the whitespace around it, and as it is.
pub fn a_value_is_matched_without_the_whitespace_around_it_test() {
  let assert Ok(on) = mask.sending([], None, ["  api-token-value-77\n"])
  let on = mask.policy_of(on)

  // Without the whitespace.
  assert mask.text(on, "key api-token-value-77 end") == "key [secret] end"
  // As it is, with all of the whitespace taken with it.
  assert mask.text(on, "key   api-token-value-77\n end") == "key [secret] end"
}

pub fn a_value_that_is_long_enough_only_with_its_whitespace_is_matched_whole_test() {
  // Seven bytes of letters and a newline: the trimmed value is too short and the
  // value as it is is not.
  let assert Ok(on) = mask.sending([], None, ["abcdefg\n"])
  let policy = mask.policy_of(on)

  assert mask.secrets_skipped(policy) == 0
  assert mask.text(policy, "x abcdefg\ny") == "x [secret]y"
  assert mask.text(policy, "x abcdefg y") == "x abcdefg y"
}

pub fn a_value_too_short_either_way_is_counted_test() {
  let assert Ok(on) = mask.sending([], None, ["abc\n", "  a  ", "   "])

  assert mask.skipped(on) == 3
}

// The mask for a request is made by one function, and a refusal leaves no mask.
pub fn a_refused_value_leaves_no_mask_to_send_under_test() {
  let too_big = value_of(4097, 1)

  assert case mask.sending([], None, [too_big]) {
    Ok(_) -> False
    Error(exact.ValueTooLong(4097)) -> True
    Error(_) -> False
  }
}

pub fn the_mask_for_a_request_holds_the_hosts_and_the_home_test() {
  let assert Ok(on) =
    mask.sending(["gilgamesh"], Some("/Users/me"), ["a-long-enough-value"])
  let policy = mask.policy_of(on)

  assert mask.text(
      policy,
      "ssh gilgamesh.local at /Users/me/x a-long-enough-value",
    )
    == "ssh [host] at ~/x [secret]"
}
