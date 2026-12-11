//// What a session needs from its daemon to make insights, as closures.
////
//// Session assembly fills `Wiring.secret_names` from the configuration it
//// resolved, since only assembly sees the `[secrets]` entries. The daemon
//// fills `Wiring.host` with the calls that only its registry can answer, when
//// its development flag is on. A host without a daemon, and a daemon with the
//// flag off, leave it `None`, and then no machine starts and the switch cannot
//// turn insights on.
////
//// A session's assembly does not import the daemon's registry, which is why
//// these are closures and not a registry handle.

import gleam/erlang/process.{type Pid}
import gleam/option.{type Option, None}
import session_view/insight/record.{type Known}
import storage/insights

/// The most distinct principals one read of a session may ask the daemon
/// about. A session naming more is not read: nothing is sent for it
/// (protocol-change/135, the addendum of 2026-12-03).
pub const senders_most = 256

/// The daemon's part of a session's insights.
pub type Host {
  Host(
    /// The principals among those named that may be called a person in this
    /// session (section 10b). An error is a failed read and not "nobody".
    senders: fn(List(String)) -> Result(Known, Nil),
    /// The session's custody token: the operation of the move that brought it
    /// here, or `""` for a session that never moved (section 9). A session
    /// that moved away has no token and is an error.
    custody: fn() -> Result(String, Nil),
    /// Sends a copy of the session's insights to the catalogue without
    /// waiting, after the store has committed (section 5).
    write_copy: fn(insights.Copy) -> Nil,
    /// Takes one of the daemon's two request places for the process given, or
    /// refuses. The place is held until the returned function runs or the
    /// process exits.
    acquire: fn(Pid) -> Result(fn() -> Nil, Nil),
    /// Secret variable names the daemon holds beside the session's own, such
    /// as the `[jev]` key's.
    secret_names: List(String),
  )
}

/// What a session's assembly and daemon hand the insights code.
pub type Wiring {
  Wiring(
    /// The names this session's configuration looks secrets up by.
    secret_names: List(String),
    /// The daemon's calls, present when its development flag is on.
    host: Option(Host),
  )
}

/// A session with no daemon and no names.
pub const unwired = Wiring(secret_names: [], host: None)
