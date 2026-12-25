//// The daemon's one transport to the Jev service, or to a service on this machine
//// that answers the same request.
////
//// Jev answers typed questions about a message with probabilities. The pure
//// half of routing with it, the request to build and the rule that turns the
//// answers into a decision, is `project/jev`. This module is the half that
//// touches the network and the one secret: it holds the key, adds it to the
//// request, bounds the exchange and reports a failure as a `Failure`. It is a
//// shared client and knows nothing of routing: `Failure` names only what went
//// wrong with the exchange, and a caller that keeps a reason of its own, as the
//// project actor's routing pass does, converts it. There is no registry and no
//// cache.
////
//// ## Flow
////
//// `key_from` → `client` → `evaluate` → `pass`
////
//// 1. `key_from` reads the key from the variable the file names. The daemon
////    reaches it through `client/jev_key`, which resolves it once, at the first
////    use, so a daemon in which nothing uses Jev never reads it. A rotated key
////    needs a restart.
//// 2. `client` pairs a key with the per-request bound and the production fetch,
////    and `keyed_by` takes the key from that holder instead.
//// 3. `evaluate` sends one prepared request, counts the use and returns the
////    decoded answer or a `Failure`.
//// 4. `pass` runs a batch's requests one after another, under one bound, and
////    stops asking at the first `Unavailable`.
////
//// ## What is counted
////
//// A client the daemon builds at startup carries a `client/jev_meter` meter,
//// and `evaluate` reports each use to it: how it ended, how long it took and
//// the tokens the service billed. Counting is a send to another process and
//// never waits, and a client with no meter, as in a test, counts nothing.
//// A request that is in flight when the task that sent it is killed ends with
//// the task and is not counted, since the count is made when the exchange
//// returns.
////
//// ## Where the key goes
////
//// The key is a header value built inside `send` and nowhere else. It is
//// not in a log line, an error, a ledger record or the `Client`'s printed
//// form, and the origin it is sent to is `jevelin.origin`, fixed in code. A
//// client of a local service holds a port and has no place for a key, and its
//// address is `127.0.0.1`, fixed here. A client asks one service and never the
//// other: a local one that does not answer is `Unavailable`. The
//// fetch is `client/codex/network`'s, which adopts the request into a managed
//// scope, so a cancellation waits for the connection to drain, and the
//// transport refuses redirects, so the header cannot follow one to another
//// host. No new egress path and no new Erlang foreign function is involved.
////
//// ## Why there is no retry
////
//// The model router is the fallback for any trigger Jev cannot answer, and it
//// can decide a candidate now. A retry would delay that candidate to give a
//// failing service another turn, and `network.Response` carries no headers to
//// read the service's retry guidance from. A failed request is therefore a
//// reason, not a loop.

import client/codex/network
import client/jev_key
import client/jev_meter
import client/jev_settings
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import jevelin
import project/model
import provider/http

/// The most response bytes the transport reads. A response is a few hundred
/// bytes of probabilities, so a larger body is not Jev's.
pub const response_limit_bytes = 65_536

/// The bound on a whole pass over one batch, in milliseconds. It is well under
/// the router's turn deadline, which a pass that overran would otherwise eat.
pub const pass_bound_ms = 45_000

/// Why an exchange got no usable answer. The variants are the transport's:
/// whether the key was missing, the service unreachable or its answer refused.
/// A caller that records the reason in its own vocabulary converts it, so
/// nothing here depends on what the answer was for.
pub type Failure {
  /// No key was available to ask with.
  NoKey

  /// The service did not answer in time or at all, or answered with a status
  /// other than 200.
  Unavailable

  /// The service answered 200 with a body that is not a valid answer to this
  /// request.
  Invalid
}

/// How one exchange is carried out: the request, the most bytes of response to
/// keep and the bound on the whole exchange in milliseconds. The production
/// function is `network.fetch_within` over the shared transport; a test passes
/// its own.
pub type Fetch =
  fn(http.HttpRequest, Int, Int) -> Result(network.Response, String)

/// Where a client's requests go. The key belongs to the hosted service alone, so
/// a client of a local one cannot send it.
type Destination {
  ToHosted(key: fn() -> jev_key.Key)
  ToLocal(port: Int)
}

/// Where the requests go, a bound and a way to fetch. The key is found by a
/// function and handed out as a function that returns it, so printing a
/// `Client`, or a process's state that holds one, shows a function and not the
/// key. Only `send` reveals it. A client built with a key answers from memory;
/// one made by `keyed_by` asks the key's holder, which resolves it on the first
/// use and not before.
pub opaque type Client {
  Client(
    to: Destination,
    timeout_ms: Int,
    fetch: Fetch,
    meter: Option(jev_meter.Meter),
    clock: fn() -> Int,
  )
}

/// The key named by the settings, or none. A variable that is unset or holds
/// only whitespace is no key, which the daemon treats as `NoKey` and not as a
/// failure to start.
///
/// ## Examples
///
/// ```gleam
/// assert jev.key_from(settings, fn(_) { Ok(" k ") }) == Some("k")
/// assert jev.key_from(settings, fn(_) { Error(Nil) }) == None
/// ```
pub fn key_from(
  settings: jev_settings.Settings,
  getenv: fn(String) -> Result(String, Nil),
) -> Option(String) {
  case getenv(settings.api_key_env) {
    Error(Nil) -> None
    Ok(value) ->
      case string.trim(value) {
        "" -> None
        trimmed -> Some(trimmed)
      }
  }
}

/// The client that talks to the real service.
///
/// ## Examples
///
/// ```gleam
/// // jev.client(Some(key), 3000)
/// ```
pub fn client(key: Option(String), timeout_ms: Int) -> Client {
  client_with(key, timeout_ms, over_network)
}

/// The production fetch, over the shared transport.
///
/// ## Examples
///
/// ```gleam
/// // jev.over_network(request, jev.response_limit_bytes, 3000)
/// ```
pub fn over_network(
  request: http.HttpRequest,
  limit: Int,
  timeout_ms: Int,
) -> Result(network.Response, String) {
  network.fetch_within(
    http.httpc_transport_with_timeout(timeout_ms),
    request,
    limit,
    timeout_ms,
  )
}

/// A client of the service on this machine at `port`. It has no key and sends
/// none.
///
/// ## Examples
///
/// ```gleam
/// // jev.local_with(8009, 3000, jev.over_network)
/// ```
pub fn local_with(port: Int, timeout_ms: Int, fetch: Fetch) -> Client {
  Client(..client_with(None, timeout_ms, fetch), to: ToLocal(port:))
}

/// Which service this client asks. Whatever has to name the service reads it
/// here, from the client that sends, so the name cannot differ from where the
/// messages went.
///
/// ## Examples
///
/// ```gleam
/// assert jev.service(jev.client(None, 3000)) == model.Hosted
/// ```
pub fn service(from: Client) -> model.DecisionService {
  case from.to {
    ToHosted(_) -> model.Hosted
    ToLocal(_) -> model.Local
  }
}

/// A client that fetches with `fetch`, for a test with no network.
///
/// ## Examples
///
/// ```gleam
/// // jev.client_with(Some("k"), 3000, scripted)
/// ```
pub fn client_with(
  key: Option(String),
  timeout_ms: Int,
  fetch: Fetch,
) -> Client {
  Client(
    to: ToHosted(key: fn() { hidden(key) }),
    timeout_ms:,
    fetch:,
    meter: None,
    clock: bootstrap.monotonic_time_ms,
  )
}

/// The same client with its uses counted by `meter`. A client built without
/// this counts nothing.
///
/// ## Examples
///
/// ```gleam
/// // jev.metered(jev.client(Some(key), 3000), meter)
/// ```
pub fn metered(from: Client, meter: jev_meter.Meter) -> Client {
  Client(..from, meter: Some(meter))
}

/// The same client with its key taken from `holder`, which resolves it at the
/// first use and answers every later use the same. A use waits at most
/// `within_ms` for the answer and says `NoKey` when none comes, so a key that
/// is slow to resolve fails that use and no other. A client of a local service
/// is unchanged, since it uses no key.
///
/// ## Examples
///
/// ```gleam
/// // jev.keyed_by(jev.client(None, 3000), holder, 12_000)
/// ```
pub fn keyed_by(
  from: Client,
  holder: jev_key.Holder,
  within_ms: Int,
) -> Client {
  case from.to {
    ToHosted(_) ->
      Client(..from, to: ToHosted(fn() { jev_key.ask(holder, within_ms) }))
    ToLocal(_) -> from
  }
}

/// The same client with `timeout_ms` as the bound on each request, for a
/// feature that needs a different one from `[jev] timeout_ms`. The key, the
/// meter and the clock are the client's own, so the use is counted with every
/// other. A bound outside what `[jev]` allows is moved to the nearest one that
/// it does, so a feature cannot ask for a wait the file would refuse.
///
/// ## Examples
///
/// ```gleam
/// // jev.bounded(client, 8000)
/// ```
pub fn bounded(from: Client, timeout_ms: Int) -> Client {
  Client(
    ..from,
    timeout_ms: int.clamp(
      timeout_ms,
      min: jev_settings.min_timeout_ms,
      max: jev_settings.max_timeout_ms,
    ),
  )
}

/// The same client reading time from `clock`, in milliseconds, for a test that
/// asserts a latency.
///
/// ## Examples
///
/// ```gleam
/// // jev.timed(client, fn() { 0 })
/// ```
pub fn timed(from: Client, clock: fn() -> Int) -> Client {
  Client(..from, clock:)
}

/// What the client's meter holds, or none for a client that is not metered or
/// whose meter did not answer within `within_ms`.
///
/// ## Examples
///
/// ```gleam
/// assert jev.totals(jev.client(None, 3000), 100) == None
/// ```
pub fn totals(from: Client, within_ms: Int) -> Option(jev_meter.Totals) {
  option.then(from.meter, fn(meter) { jev_meter.read(meter, within_ms) })
}

/// Counts one trigger left to the model router, under the ledger's word for
/// why. A client that is not metered counts nothing.
///
/// ## Examples
///
/// ```gleam
/// // jev.fell_back(client, "low_probability")
/// ```
pub fn fell_back(from: Client, reason: String) -> Nil {
  case from.meter {
    Some(meter) -> jev_meter.fell_back(meter, reason)
    None -> Nil
  }
}

/// The key behind a function, so it does not print.
fn hidden(key: Option(String)) -> jev_key.Key {
  option.map(key, fn(secret) { fn() { secret } })
}

/// Sends one prepared evaluation and decodes the answer, counting the use.
///
/// A client of the hosted service with no key sends nothing and says `NoKey`. Every failure to get
/// an answer, whether the connection, the bound, an oversized body or any
/// status but 200, is `Unavailable`. A 200 whose body is not a valid answer to
/// this request is `Invalid`: the service answered, and the answer is
/// refused. Neither carries the response's text, which could echo a message.
///
/// ## Examples
///
/// ```gleam
/// // jev.evaluate(client, request) -> Error(NoKey) for a client with no key
/// ```
pub fn evaluate(
  from: Client,
  request: jevelin.Request(jevelin.Evaluation(a)),
) -> Result(jevelin.Evaluation(a), Failure) {
  // The key is found before the clock starts, so the first use's latency does
  // not include running a `[secrets]` command.
  let target = target_of(from)
  let started = from.clock()
  let outcome = result.try(target, send(from, _, request))
  count(from, outcome, from.clock() - started)
  outcome
}

/// An origin, and the headers that go to it and to no other.
type Target {
  Target(origin: String, headers: List(#(String, String)))
}

/// Where a request goes, with the key when the service there takes one.
fn target_of(from: Client) -> Result(Target, Failure) {
  case from.to {
    ToLocal(port:) ->
      Ok(
        Target(origin: "http://127.0.0.1:" <> int.to_string(port), headers: []),
      )

    // A client with no key never builds the request.
    ToHosted(key:) ->
      case key() {
        None -> Error(NoKey)
        Some(reveal) ->
          Ok(
            Target(origin: jevelin.origin, headers: [
              #("authorization", "Bearer " <> reveal()),
            ]),
          )
      }
  }
}

/// Reports one use of the transport to the meter, if the client has one.
fn count(
  from: Client,
  outcome: Result(jevelin.Evaluation(a), Failure),
  elapsed_ms: Int,
) -> Nil {
  case from.meter {
    None -> Nil
    Some(meter) -> jev_meter.record(meter, sample_of(outcome, elapsed_ms))
  }
}

/// What one evaluation came to, in the meter's words. Time and tokens are the
/// service's and are kept only where it answered or the exchange was timed.
fn sample_of(
  outcome: Result(jevelin.Evaluation(a), Failure),
  elapsed_ms: Int,
) -> jev_meter.Sample {
  case outcome {
    Ok(answered) ->
      jev_meter.Sample(
        jev_meter.Answered,
        elapsed_ms,
        answered.usage.input_tokens,
        answered.usage.output_tokens,
      )
    Error(NoKey) -> jev_meter.Sample(jev_meter.WithoutKey, 0, 0, 0)
    Error(Unavailable) ->
      jev_meter.Sample(jev_meter.Unreachable, elapsed_ms, 0, 0)
    Error(Invalid) -> jev_meter.Sample(jev_meter.Malformed, elapsed_ms, 0, 0)
  }
}

/// Sends the request to its target and reads the answer.
fn send(
  from: Client,
  target: Target,
  request: jevelin.Request(a),
) -> Result(a, Failure) {
  let prepared = jevelin.http_request(request)
  let sent =
    http.HttpRequest(
      method: method_word(prepared.method),
      url: target.origin <> prepared.path,
      headers: list.append(target.headers, prepared.headers),
      body: prepared.body,
    )

  // A failed exchange carries no response, so there is nothing to decode.
  case from.fetch(sent, response_limit_bytes, from.timeout_ms) {
    Error(_) -> Error(Unavailable)
    Ok(response) -> read(request, response)
  }
}

/// Reads a response as the answer to a request.
fn read(
  request: jevelin.Request(a),
  response: network.Response,
) -> Result(a, Failure) {
  let received = jevelin.HttpResponse(response.status, [], response.body)

  // The service refusing is not the service answering badly: only a 200 whose
  // body fails decoding is `Invalid`.
  case jevelin.decode_response(request, received) {
    Ok(answered) -> Ok(answered)
    Error(jevelin.HttpFailure(_)) -> Error(Unavailable)
    Error(jevelin.InvalidResponse(_)) -> Error(Invalid)
  }
}

fn method_word(method: jevelin.Method) -> String {
  case method {
    jevelin.Get -> "GET"
    jevelin.Post -> "POST"
  }
}

/// What one candidate's request came to in a pass.
pub type Attempt(a) {
  /// The service answered.
  Answered(jevelin.Evaluation(a))

  /// The request got no usable answer, for this reason.
  Failed(Failure)

  /// The pass stopped before this candidate, so no request was sent for it.
  /// The model router receives it with no fallback recorded, since Jev was
  /// not tried.
  Skipped
}

/// Runs the requests of a batch one after another, in order, and answers each
/// with what came of it.
///
/// There is one request in flight. The pass stops asking at the first
/// `Unavailable`, since a service that is down for one candidate is down for
/// the rest, and before a request that could not finish inside `bound_ms` of
/// the pass's start. Every later candidate is `Skipped`. An `Invalid` answer
/// does not stop the pass, because the service did answer. `now_ms` is a
/// monotonic clock, so the bound holds across a change of the wall clock.
///
/// ## Examples
///
/// ```gleam
/// // jev.pass(client, [#("c1", request)], now, 45_000) == [#("c1", Answered(_))]
/// ```
pub fn pass(
  from: Client,
  items: List(#(key, jevelin.Request(jevelin.Evaluation(a)))),
  now_ms: fn() -> Int,
  bound_ms: Int,
) -> List(#(key, Attempt(a))) {
  let deadline = now_ms() + bound_ms
  let #(done, _halted) =
    list.fold(items, #([], False), fn(acc, item) {
      let #(so_far, halted) = acc

      // A halted pass, or one with too little time left for another request,
      // sends nothing.
      case halted || now_ms() + from.timeout_ms > deadline {
        True -> #([#(item.0, Skipped), ..so_far], True)
        False ->
          case evaluate(from, item.1) {
            Ok(answered) -> #([#(item.0, Answered(answered)), ..so_far], False)
            Error(Unavailable) -> #(
              [#(item.0, Failed(Unavailable)), ..so_far],
              True,
            )
            Error(why) -> #([#(item.0, Failed(why)), ..so_far], False)
          }
      }
    })
  list.reverse(done)
}
