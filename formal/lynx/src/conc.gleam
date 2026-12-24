import gleam/erlang/process.{type Subject}

pub type Msg {
  Get(reply: Subject(Int))
  Set(value: Int)
  Add(value: Int, reply: Subject(Nil))
  Stop(reply: Subject(Int))
}

fn counter(inbox: Subject(Msg), value: Int) -> Nil {
  case process.receive_forever(inbox) {
    Get(reply:) -> {
      process.send(reply, value)
      counter(inbox, value)
    }
    Set(value:) -> counter(inbox, value)
    Add(value: by, reply:) -> {
      process.send(reply, Nil)
      counter(inbox, value + by)
    }
    Stop(reply:) -> process.send(reply, value)
  }
}

fn start() -> Subject(Msg) {
  let ready = process.new_subject()
  process.spawn(fn() {
    let inbox = process.new_subject()
    process.send(ready, inbox)
    counter(inbox, 0)
  })
  process.receive_forever(ready)
}

fn ask(server: Subject(Msg), make: fn(Subject(a)) -> Msg) -> a {
  let reply = process.new_subject()
  process.send(server, make(reply))
  process.receive_forever(reply)
}

/// Two clients add atomically.
pub fn atomic() -> Bool {
  let server = start()
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, ask(server, Add(1, _))) })
  process.spawn(fn() { process.send(done, ask(server, Add(1, _))) })
  process.receive_forever(done)
  process.receive_forever(done)
  ask(server, Stop) == 2
}

/// Two clients read, then write back.
pub fn racy() -> Bool {
  let server = start()
  let done = process.new_subject()
  let bump = fn() {
    let seen = ask(server, Get)
    process.send(server, Set(seen + 1))
    process.send(done, Nil)
  }
  process.spawn(bump)
  process.spawn(bump)
  process.receive_forever(done)
  process.receive_forever(done)
  ask(server, Stop) == 2
}
