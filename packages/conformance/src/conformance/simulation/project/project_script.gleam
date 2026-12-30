//// What a run of the project simulation is asked to do, drawn from a seed.
////
//// A run drives one project actor through a Jev pass
//// (docs/design-notes/project-jev-routing.md). The script is the semantic
//// half: who writes what, what the router decides and which tickets a person
//// stops or closes. The schedule is what goes wrong around it: how the service
//// answers, when time passes, when the actor dies and when the owner's note
//// cannot be read. The two are drawn from separate streams, so a draw added to
//// one does not shift the other's values.
////
//// Both halves are kept as one list of steps. Every step carries everything it
//// needs and means nothing where it does not apply (an answer with no request
//// waiting, a stop with no ticket open), so any sublist of a script is a script.
//// That is what lets a failing one be shrunk by dropping steps, in both halves,
//// which the session simulation cannot do, since a turn there means what its
//// predecessors made of it. It is also why a failing script can be pinned as the
//// list that was printed.

import conformance/simulation/random.{type Rng}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Which service the daemon asks, fixed from one start of the actor to the
/// next.
pub type Service {
  /// The hosted service, with a key.
  Hosted

  /// The hosted service, on a daemon that has no key.
  Keyless

  /// A service on this machine.
  Local
}

/// Who writes a comment.
pub type Writer {
  Alice
  Bob

  /// A bot the owner listed.
  Robot

  /// Someone nobody listed, whom the rule still matches.
  Stranger
}

/// What a message is about, which decides how the service answers.
pub type Meaning {
  /// Work of its own.
  Work

  /// A question that wants an answer.
  Question

  /// Nothing to do.
  Noise

  /// Work for another project than the owner's note describes.
  Offside

  /// More about an earlier message, named by its number.
  FollowUp(of: Int)
}

/// One message. `mood` varies the service's answers, so two messages of one
/// meaning do not get the same probabilities.
pub type Message {
  Message(number: Int, writer: Option(Writer), meaning: Meaning, mood: Int)
}

/// What a person, the router or a worker does.
pub type Act {
  /// The owner posts in the composer.
  Posts(message: Message)

  /// Several comments are written and one poll reads them. A comment that
  /// addresses the agent is explicit, and any other is inferred.
  Comments(messages: List(#(Message, Bool)))

  /// Several messages are written in a chat room and its relay delivers each,
  /// under its writer's name. The flag says whether it was said to the agent.
  /// The relay sends again what it heard no answer about.
  Relays(messages: List(#(Message, Bool)))

  /// The relay reads what the project has for the room and posts it. One that dies
  /// before it stored the page asks for the same again.
  ReadsOutbox(keeps: Keeping)

  /// The owner rules on a reply that waits. The number picks which, and whether
  /// it is sent.
  Rules(pick: Int)

  /// The router starts a thread or a hand-off in the room. The number picks which,
  /// and for whom.
  Starts(pick: Int)

  /// The relay says what became of something it posted for the project. The number
  /// picks which, and what became of it.
  Reports(pick: Int)

  /// The router decides what it holds, except the messages whose number leaves
  /// this remainder by four. Four leaves none.
  Routes(leaving: Int)

  /// The router reads the candidates, which it may do at any time, and decides
  /// them all. A pass may be asking about them.
  RoutesAhead

  /// A run of the router ends, whatever it decided.
  RunEnds

  /// A person stops, closes or retries a ticket, and a worker's session is
  /// lost. The number picks among the tickets it could be.
  Stops(pick: Int)
  Closes(pick: Int)
  Retries(pick: Int)
  LosesWorker(pick: Int)

  /// A person queues again a trigger that was ignored, answered or left to
  /// them. The number picks among those it could be.
  Requeues(pick: Int)

  /// The owner writes a new note.
  EditsNote
}

/// What becomes of a page that a relay was given.
pub type Keeping {
  /// It is stored, with the last item's id.
  Keeps

  /// The relay dies first.
  Loses
}

/// How the service answers a waiting request.
pub type Answer {
  /// A valid answer.
  Truth

  /// A valid answer from a newer model than the last.
  NewerModel

  /// No connection.
  Down

  /// An HTTP status other than 200.
  Refuses

  /// A 200 whose body is not JSON.
  Garbage

  /// A 200 that leaves a question out.
  Incomplete

  /// A valid answer that names its model with characters a page must not show.
  UnsafeName
}

/// How the daemon comes back after the actor died.
pub type Restart {
  Restart(
    /// The service it asks from now on.
    service: Service,
    /// Whether the owner's rule is measured again meanwhile, which lets
    /// inferred work act under the pin the new start announces.
    measured: Bool,
  )
}

/// What goes wrong, or only takes time.
pub type Weather {
  /// The service answers one of the requests that wait.
  Answers(pick: Int, how: Answer)

  /// Time passes and the actor ticks.
  Passes(ms: Int)

  /// The actor dies while nothing runs in it.
  Dies(then: Restart)

  /// The actor dies inside the next step, at this read of its clock. It reads
  /// the clock before every write, so the count reaches the gap between any two
  /// commits.
  DiesWithin(reads: Int, then: Restart)

  /// The note cannot be read from now on, or can again.
  LosesNote
  FindsNote
}

/// One step of a run.
pub type Step {
  Act(Act)
  Weather(Weather)
}

/// A whole run.
pub type Script {
  Script(service: Service, steps: List(Step))
}

/// Draws the script of a seed.
///
/// ## Examples
///
/// ```gleam
/// // project_script.generate(33).service
/// ```
pub fn generate(seed: Int) -> Script {
  let #(semantic, rest) = random.split(random.from_seed(seed))
  let #(faults, _) = random.split(rest)
  let #(service, faults) = draw_service(faults)
  let #(length, semantic) = random.int_between(semantic, 6, 14)
  let #(ends, semantic) = random.weighted(semantic, [#(1, 2), #(1, 9)], 2)
  let #(acts, _) = draw_acts(semantic, length, ends, [], [])
  let #(climate, faults) =
    random.weighted(faults, [#(2, mild), #(1, harsh)], mild)
  Script(service:, steps: weave(acts, climate, faults, []))
}

/// How the weather of a whole run leans. Some faults matter only close
/// together, such as a death during a pass and then a run of the router that
/// ends before anything was answered, and steps drawn one by one at the usual
/// odds seldom meet that way. A third of the runs lean towards deaths and
/// silence, and half towards runs of the router that end.
type Climate {
  Climate(
    /// How often a step after an act is an answer, in percent.
    answers: Int,
    /// The weight of a death between steps.
    deaths: Int,
  )
}

const mild = Climate(answers: 65, deaths: 1)

const harsh = Climate(answers: 10, deaths: 5)

fn draw_service(rng: Rng) -> #(Service, Rng) {
  random.weighted(rng, [#(7, Hosted), #(2, Local), #(1, Keyless)], Hosted)
}

/// The kinds of act, drawn before their details.
type Kind {
  ToPost
  ToComment
  ToRelay
  ToReadOutbox
  ToRule
  ToStart
  ToReport
  ToRoute
  ToRouteAhead
  ToEnd
  ToStop
  ToClose
  ToRetry
  ToLose
  ToRequeue
  ToEdit
}

/// Draws acts in order. `written` holds every message so far, newest first, for
/// a follow-up to name, and `ends` is the weight of a run of the router ending.
fn draw_acts(
  rng: Rng,
  left: Int,
  ends: Int,
  written: List(Message),
  so_far: List(Act),
) -> #(List(Act), Rng) {
  // The acts are drawn newest first.
  case left {
    0 -> #(list.reverse(so_far), rng)
    _ -> {
      let #(kind, rng) =
        random.weighted(
          rng,
          [
            #(5, ToPost),
            #(8, ToComment),
            #(4, ToRelay),
            #(5, ToReadOutbox),
            #(5, ToRule),
            #(5, ToStart),
            #(7, ToReport),
            #(10, ToRoute),
            #(1, ToRouteAhead),
            #(ends, ToEnd),
            #(1, ToStop),
            #(2, ToClose),
            #(1, ToRetry),
            #(1, ToLose),
            #(2, ToRequeue),
            #(1, ToEdit),
          ],
          ToPost,
        )
      let #(act, written, rng) = draw_act(rng, kind, written)
      draw_acts(rng, left - 1, ends, written, [act, ..so_far])
    }
  }
}

/// Draws the details of an act, and adds the messages it writes to `written`.
fn draw_act(
  rng: Rng,
  kind: Kind,
  written: List(Message),
) -> #(Act, List(Message), Rng) {
  let picked = fn(make: fn(Int) -> Act) {
    let #(pick, rng) = random.int_between(rng, 0, 7)
    #(make(pick), written, rng)
  }

  // Only the three kinds that write a message add to what was written.
  case kind {
    ToPost -> {
      let #(message, rng) = draw_message(rng, None, written)
      #(Posts(message), [message, ..written], rng)
    }
    ToComment -> {
      let #(count, rng) = random.int_between(rng, 1, 3)
      let #(comments, written, rng) = draw_comments(rng, count, 15, written, [])
      #(Comments(comments), written, rng)
    }
    ToRelay -> {
      let #(count, rng) = random.int_between(rng, 1, 3)
      let #(said, written, rng) = draw_comments(rng, count, 50, written, [])
      #(Relays(said), written, rng)
    }
    ToReadOutbox -> {
      let #(keeping, rng) =
        random.weighted(rng, [#(3, Keeps), #(1, Loses)], Keeps)
      #(ReadsOutbox(keeping), written, rng)
    }
    ToRule -> picked(Rules)
    ToStart -> picked(Starts)
    ToReport -> picked(Reports)
    ToRoute -> {
      let #(leaving, rng) =
        random.weighted(rng, [#(3, 4), #(1, 0), #(1, 1), #(1, 2)], 4)
      #(Routes(leaving), written, rng)
    }
    ToRouteAhead -> #(RoutesAhead, written, rng)
    ToEnd -> #(RunEnds, written, rng)
    ToStop -> picked(Stops)
    ToClose -> picked(Closes)
    ToRetry -> picked(Retries)
    ToLose -> picked(LosesWorker)
    ToRequeue -> picked(Requeues)
    ToEdit -> #(EditsNote, written, rng)
  }
}

/// Draws a batch of comments, or of a room's messages, and whether each addresses
/// the agent.
fn draw_comments(
  rng: Rng,
  left: Int,
  addressed_in_100: Int,
  written: List(Message),
  so_far: List(#(Message, Bool)),
) -> #(List(#(Message, Bool)), List(Message), Rng) {
  // Each comment may follow the one before it.
  case left {
    0 -> #(list.reverse(so_far), written, rng)
    _ -> {
      let #(writer, rng) =
        random.weighted(
          rng,
          [#(4, Alice), #(3, Bob), #(2, Robot), #(2, Stranger)],
          Alice,
        )
      let #(message, rng) = draw_message(rng, Some(writer), written)
      let #(addressed, rng) = random.chance(rng, addressed_in_100)
      draw_comments(rng, left - 1, addressed_in_100, [message, ..written], [
        #(message, addressed),
        ..so_far
      ])
    }
  }
}

/// Draws a message by this writer. A follow-up needs an earlier message.
fn draw_message(
  rng: Rng,
  writer: Option(Writer),
  written: List(Message),
) -> #(Message, Rng) {
  let number = list.length(written) + 1
  let #(mood, rng) = random.int_between(rng, 0, 999)

  // A follow-up is usually to the writer's own message.
  let own = list.filter(written, fn(each) { each.writer == writer })
  let #(stays, rng) = random.chance(rng, 80)

  // A writer with no message yet follows somebody else's.
  let earlier = case stays, own {
    True, [_, ..] -> own
    _, _ -> written
  }

  let #(of, rng) =
    random.pick(rng, list.map(earlier, fn(each) { each.number }), 0)

  let #(meaning, rng) =
    random.weighted(
      rng,
      [
        #(6, Work),
        #(4, Question),
        #(2, Noise),
        #(2, Offside),
        #(
          case earlier {
            [] -> 0
            [_, ..] -> 5
          },
          FollowUp(of),
        ),
      ],
      Work,
    )
  #(Message(number:, writer:, meaning:, mood:), rng)
}

/// Puts weather around the acts: some before each act, so that a death can be
/// armed for it, and more after it, so that what it began usually ends.
fn weave(
  acts: List(Act),
  climate: Climate,
  rng: Rng,
  so_far: List(Step),
) -> List(Step) {
  // The weather of an act is drawn when its turn comes.
  case acts {
    [] -> list.reverse(so_far)
    [first, ..rest] -> {
      let #(before, rng) = random.int_between(rng, 0, 1)
      let #(early, rng) = random.list_of(rng, before, draw_weather(_, climate))
      let #(after, rng) = random.int_between(rng, 0, 4)
      let #(late, rng) =
        random.list_of(rng, after, draw_answer_or_weather(_, climate))
      let steps =
        list.flatten([
          list.map(early, Weather),
          [Act(first)],
          list.map(late, Weather),
        ])
      weave(rest, climate, rng, list.append(list.reverse(steps), so_far))
    }
  }
}

/// Draws a step that comes after an act.
fn draw_answer_or_weather(rng: Rng, climate: Climate) -> #(Weather, Rng) {
  let #(answers, rng) = random.chance(rng, climate.answers)

  // An answer is not weather, but it comes when it comes.
  case answers {
    True -> draw_answer(rng)
    False -> draw_weather(rng, climate)
  }
}

/// Draws an answer, which is usually a good one.
fn draw_answer(rng: Rng) -> #(Weather, Rng) {
  let #(pick, rng) = random.int_between(rng, 0, 3)
  let #(how, rng) =
    random.weighted(
      rng,
      [
        #(24, Truth),
        #(1, NewerModel),
        #(2, Down),
        #(1, Refuses),
        #(1, Garbage),
        #(1, Incomplete),
        #(1, UnsafeName),
      ],
      Truth,
    )
  #(Answers(pick:, how:), rng)
}

/// The kinds of weather other than an answer.
type Sky {
  ToPass
  ToDie
  ToDieWithin
  ToLoseNote
  ToFindNote
}

/// Draws weather other than an answer.
fn draw_weather(rng: Rng, climate: Climate) -> #(Weather, Rng) {
  let #(sky, rng) =
    random.weighted(
      rng,
      [
        #(8, ToPass),
        #(climate.deaths, ToDie),
        #(3, ToDieWithin),
        #(1, ToLoseNote),
        #(2, ToFindNote),
      ],
      ToPass,
    )

  // The times are chosen around the row of a pass, which is due again after
  // eighty-five seconds, and the router's turn, which ends after two minutes.
  case sky {
    ToPass -> {
      let #(ms, rng) =
        random.weighted(
          rng,
          [#(3, 1000), #(2, 30_000), #(2, 65_000), #(2, 90_000), #(1, 125_000)],
          1000,
        )
      #(Passes(ms), rng)
    }
    ToDie -> {
      let #(then, rng) = draw_restart(rng)
      #(Dies(then), rng)
    }
    ToDieWithin -> {
      let #(reads, rng) = random.int_between(rng, 1, 12)
      let #(then, rng) = draw_restart(rng)
      #(DiesWithin(reads:, then:), rng)
    }
    ToLoseNote -> #(LosesNote, rng)
    ToFindNote -> #(FindsNote, rng)
  }
}

fn draw_restart(rng: Rng) -> #(Restart, Rng) {
  let #(service, rng) = draw_service(rng)
  let #(measured, rng) = random.chance(rng, 85)
  #(Restart(service:, measured:), rng)
}

/// The simpler scripts to try in place of one that failed: it without each run
/// of steps, the longest runs first.
///
/// ## Examples
///
/// ```gleam
/// // project_script.shrink(script) -> scripts that each lack some steps
/// ```
pub fn shrink(script: Script) -> List(Script) {
  let count = list.length(script.steps)
  runs(count / 2, count)
  |> list.map(fn(window) {
    let #(from, size) = window
    let steps =
      list.append(
        list.take(script.steps, from),
        list.drop(script.steps, from + size),
      )
    Script(..script, steps:)
  })
}

/// Every window of `size` steps, then of half that size, down to one step.
fn runs(size: Int, count: Int) -> List(#(Int, Int)) {
  case size {
    0 -> []
    _ -> list.append(windows(0, size, count), runs(size / 2, count))
  }
}

fn windows(from: Int, size: Int, count: Int) -> List(#(Int, Int)) {
  case from >= count {
    True -> []
    False -> [#(from, size), ..windows(from + size, size, count)]
  }
}

/// A script as the text a failure prints, one step to a line. It is Gleam that
/// can be pasted into a pinned case.
///
/// ## Examples
///
/// ```gleam
/// assert project_script.describe(project_script.Script(project_script.Hosted, []))
///   == "service Hosted"
/// ```
pub fn describe(script: Script) -> String {
  let steps = list.map(script.steps, string.inspect)
  string.join(["service " <> string.inspect(script.service), ..steps], "\n    ")
}

/// The login of whoever wrote a message. The owner's settings list all of them
/// but the last, on GitHub and in the room alike.
///
/// ## Examples
///
/// ```gleam
/// assert project_script.login(option.Some(project_script.Alice)) == "alice"
/// ```
pub fn login(writer: Option(Writer)) -> String {
  case writer {
    Some(Alice) -> "alice"
    Some(Bob) -> "bob"
    Some(Robot) -> "dependabot[bot]"
    Some(Stranger) | None -> "mallory"
  }
}

/// The text of a message. It begins with a word no other message holds, which
/// is how a request, a title or a delivery is traced to the message it came
/// from.
///
/// ## Examples
///
/// ```gleam
/// // project_script.text(message, False) == "m7x please look at this"
/// ```
pub fn text(message: Message, addressed: Bool) -> String {
  // Addressing the agent is what makes a comment explicit.
  let call = case addressed {
    True -> " @loom-bot"
    False -> ""
  }

  marker(message.number) <> call <> " please look at this"
}

/// The word that only this message's text holds.
///
/// ## Examples
///
/// ```gleam
/// assert project_script.marker(7) == "m7x"
/// ```
pub fn marker(number: Int) -> String {
  "m" <> int.to_string(number) <> "x"
}
