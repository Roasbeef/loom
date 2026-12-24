/-! Sketch of the effect language, sized for `runtime/writer`.

Pure Gleam stays plain Lean functions. An effectful function becomes a value of
`Eff`, one constructor per thing the outside world can observe or answer. A step
runs one effect, so a crash can land between any two of them. -/

/-- `Out` is what a process sends, `Tx` and `Res` are the storage contract. -/
inductive Eff (Out Tx Res Err α : Type) where
  | done (value : α)
  | send (message : Out) (next : Eff Out Tx Res Err α)
  | commit (tx : Tx) (next : Except Err Res → Eff Out Tx Res Err α)
  /-- Injected code the translator cannot see. It may also never return. -/
  | hook (ordinal : Int) (next : Eff Out Tx Res Err α)
  | exit (reason : String)

namespace Writer
variable {Tx Res Err : Type}

/-- What the writer sends. A reply names the request it answers. -/
inductive Out (Res Err : Type) where
  | reply (request : Nat) (result : Except Err Res)
  | hint (subscriber : Nat) (ordinal : Int) (result : Res)

structure State where
  ordinal : Int
  subscribers : List Nat

inductive Message (Tx : Type) where
  | commit (request : Nat) (tx : Tx)
  | subscribe (subscriber : Nat)
  | renewTick (held : Bool)

/-- The request a message asks the writer to answer with a commit result. -/
def Message.request : Message Tx → Option Nat
  | .commit n _ => some n
  | _ => none

def publish (ordinal : Int) (r : Res) (rest : Eff (Out Res Err) Tx Res Err State) :
    List Nat → Eff (Out Res Err) Tx Res Err State
  | [] => rest
  | s :: ss => .send (.hint s ordinal r) (publish ordinal r rest ss)

/-- `runtime/writer.handle`, transcribed by hand in the shape a translator would
emit. The read-only messages are left out. -/
def handle (state : State) : Message Tx → Eff (Out Res Err) Tx Res Err State
  | .commit request tx => .commit tx fun
    | .ok r =>
      let ordinal := state.ordinal + 1
      publish ordinal r (.hook ordinal
        (.send (.reply request (.ok r)) (.done { state with ordinal }))) state.subscribers
    | .error e => .send (.reply request (.error e)) (.done state)
  | .subscribe s => .done { state with subscribers := s :: state.subscribers }
  | .renewTick true => .done state
  | .renewTick false => .exit "writer lease renewal failed"

/-- `log` is durable. The mailbox and the process die in a crash. `sent` is what
the outside has seen, which no crash takes back. `serving` is a ghost: the
request whose handler is running. -/
structure World (Tx Res Err : Type) where
  log : List (Nat × Tx)
  sent : List (Out Res Err)
  mailbox : List (Message Tx)
  running : Eff (Out Res Err) Tx Res Err State
  serving : Option Nat

variable (boot : State)

inductive Step : World Tx Res Err → World Tx Res Err → Prop where
  | arrive {w} (m) : Step w { w with mailbox := w.mailbox ++ [m] }
  | receive {w s m rest} (idle : w.running = .done s) (head : w.mailbox = m :: rest) :
      Step w { w with
        mailbox := rest, running := handle s m
        serving := m.request }
  | send {w m k} (at_ : w.running = .send m k) :
      Step w { w with sent := m :: w.sent, running := k }
  | hook {w n k} (at_ : w.running = .hook n k) : Step w { w with running := k }
  | commitOk {w tx k} (r : Res) (at_ : w.running = .commit tx k) :
      Step w { w with
        log := (w.serving.getD 0, tx) :: w.log, running := k (.ok r) }
  | commitError {w tx k} (e : Err) (at_ : w.running = .commit tx k) :
      Step w { w with running := k (.error e) }
  /-- The process dies between any two effects and the supervisor starts it. -/
  | crash {w} : Step w { w with mailbox := [], running := .done boot, serving := none }

inductive Reaches : World Tx Res Err → Prop where
  | start : Reaches ⟨[], [], [], .done boot, none⟩
  | step {w w'} : Reaches w → Step boot w w' → Reaches w'

/-- Every success the program may still report is already in the log. -/
def Honest (log : List (Nat × Tx)) (serving : Option Nat) :
    Eff (Out Res Err) Tx Res Err State → Prop
  | .done _ | .exit _ => True
  | .send (.reply n (.ok _)) k => (∃ tx, (n, tx) ∈ log) ∧ Honest log serving k
  | .send _ k | .hook _ k => Honest log serving k
  | .commit tx k => (∀ r, Honest ((serving.getD 0, tx) :: log) serving (k (.ok r))) ∧
      ∀ e, Honest log serving (k (.error e))

theorem publish_honest {log : List (Nat × Tx)} {serving o} {r : Res}
    {rest : Eff (Out Res Err) Tx Res Err State} (h : Honest log serving rest) (ss) :
    Honest log serving (publish o r rest ss) := by
  induction ss with
  | nil => exact h
  | cons s ss ih => exact ih

theorem handle_honest (log : List (Nat × Tx)) (s : State) (m : Message Tx) :
    Honest (Res := Res) (Err := Err) log m.request (handle s m) := by
  cases m with
  | commit n tx =>
    refine ⟨fun r => publish_honest ?_ _, fun e => trivial⟩
    exact ⟨⟨tx, by simp [Message.request]⟩, trivial⟩
  | subscribe => trivial
  | renewTick held => cases held <;> trivial

/-- An acknowledged commit is durable, however the writer crashed or restarted. -/
theorem acknowledged_is_durable {w : World Tx Res Err} (run : Reaches boot w)
    {n r} (seen : Out.reply n (.ok r) ∈ w.sent) : ∃ tx, (n, tx) ∈ w.log := by
  suffices h : (∀ n r, Out.reply n (.ok r) ∈ w.sent → ∃ tx, (n, tx) ∈ w.log) ∧
      Honest w.log w.serving w.running from h.1 n r seen
  clear seen
  induction run with
  | start => exact ⟨by simp, trivial⟩
  | step _ s ih =>
    obtain ⟨told, honest⟩ := ih
    cases s with
    | arrive => exact ⟨told, honest⟩
    | receive => exact ⟨told, handle_honest _ _ _⟩
    | crash => exact ⟨told, trivial⟩
    | hook at_ => rw [at_] at honest; exact ⟨told, honest⟩
    | commitError e at_ => rw [at_] at honest; exact ⟨told, honest.2 e⟩
    | commitOk r at_ =>
      rw [at_] at honest
      refine ⟨fun n r h => ?_, honest.1 r⟩
      obtain ⟨tx, h⟩ := told n r h
      exact ⟨tx, List.mem_cons_of_mem _ h⟩
    | @send m k at_ =>
      rw [at_] at honest
      cases m with
      | hint => exact ⟨fun n r h => told n r (by simpa using h), honest⟩
      | reply n' res =>
        cases res with
        | error => exact ⟨fun n r h => told n r (by simpa using h), honest⟩
        | ok r' =>
          refine ⟨fun n r h => ?_, honest.2⟩
          rcases List.mem_cons.mp h with h | h
          · cases h; exact honest.1
          · exact told n r h

#print axioms acknowledged_is_durable
end Writer
