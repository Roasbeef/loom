# protocol-change/141: a streamed failure names an error code Loom does not know

**Status**: ACCEPTED by the repository owner, 2026-12-27.
**Affects**: the "Diagnostics and custody" rule of 104, for the message text of
`provider/stream.StreamError` (Part 1.5). No type, durable shape or retry
decision changes.
**Raised by**: issue #1244, a terminal failure whose message said only
`error_code=unrecognized`.
**Builds on**: [104](104-streamed-failure-retry-advice.md) (the streamed failure
and what its diagnostic may hold).

## Problem

104 keeps everything the provider wrote out of a streamed failure's diagnostic,
except for codes and types on a fixed list. A code that is not on the list
becomes the word `unrecognized`.

That is the case in which the code matters most. Providers add codes for new
plan limits and policies, and each one ends a turn with a message that says a
code arrived but not which. Nothing else keeps it, so the operator can't look it
up, and can't tell us what to add to the list.

## What was considered

### Adding codes to the list as they are found (rejected as the whole answer)

A known code still belongs on the list, because the list decides retries. But
the report that would let us add one is the report that has the code removed.

### Showing the provider's message (rejected)

The message is prose and can quote the request, including a credential. The
reasons 104 gives for keeping it out still hold.

### Keeping the code in a field of its own (rejected)

A new field on `StreamError` would need every constructor and pattern to change
and a durable field to hold it. Nothing would act on the value. A person reads
it, in the message where the known codes already appear.

### Showing the first bytes of any label (rejected)

A shortened label names something the provider never sent, and the start of a
key is still part of a key.

## Decision

In a streamed Responses failure, a code or type outside the list is shown after
the word that marks it:

```
error_code=unrecognized:plan_window_spent; error_type=invalid_request_error
```

It is shown only if it is an identifier: a lowercase letter, then lowercase
letters, digits and underscores, at most 64 bytes in all, with at most four
digits. The alphabet excludes prose. The digit limit excludes most keys and
tokens, while leaving room for a status or a version. Any other label stays
`unrecognized`, whole. The gateway's credential scrub and its 400-byte bound
still apply afterwards, and two labels of the longest size fit inside the bound
with the request id.

The name decides nothing. Codes are classified against the fixed list, as
before. `retry.classify` also searches a failure's message for phrases that mean
a context overflow, so a label that would match one, such as
`request_too_large`, stays `unrecognized`. Without that rule the endpoint could
change the number of attempts through text meant only for a person.

HTTP failures are unchanged. They do not print labels today.

## Cost

Up to 64 bytes for each of two labels, chosen by the endpoint, now reach the
durable record and the screen. An endpoint that wanted to could put a lowercase
word of its choice there. It could not add a line break, markup or a sentence.

A secret made only of lowercase letters, with few digits, would pass the filter
if an endpoint sent it as an error code. The credential used for the request is
scrubbed all the same.

A code that reads like an overflow is still hidden. The remedy for one we meet
is to add it to the list.

## Proof

`responses_failure_test` covers a new code beside a known type and beside a new
one, on both failure events, with the same retry decision as before; the shape
of a name at each limit; labels that match the overflow phrases; the longest
labels against the byte bound; and a label that repeats the credential.
