import Stdlib
/-! Properties of Loom's `machine/queue`, stated over the translated source. -/

open core.tx core.register core.ids machine.operation machine.queue
open machine.internal.build

/-! ## A model of the store

`core/tx` documents the contract: every expectation is checked first, then the
writes apply in order, all or none. A crash therefore leaves the store either
as it was before a commit or as it was after. -/

structure Store where
  cell : RegisterNs → String → Option (RegisterValue × Int)
  next : Int

def Store.write (s : Store) : Write → Store
  | .SetRegister ns key value =>
    { cell := fun n k => if n = ns ∧ k = key then some (value, s.next) else s.cell n k
      next := s.next + 1 }
  | .DeleteRegister ns key =>
    { cell := fun n k => if n = ns ∧ k = key then none else s.cell n k
      next := s.next + 1 }
  | _ => { s with next := s.next + 1 }

def Store.holds (s : Store) (e : SeqExpectation) : Prop :=
  (s.cell e.ns e.key).map Prod.snd = e.seq

open Classical in
noncomputable def Store.commit (s : Store) (tx : Tx) : Option Store :=
  if ∀ e ∈ tx.expected, s.holds e then some (tx.writes.foldl Store.write s) else none

/-! ## The invariant -/

/-- The ids an abort has moved out of the inbox. -/
def drained : Control → List EntryId
  | .Running => []
  | .CancelRequested _ steer follow_up => steer ++ follow_up

/-- Every id whose payload a state still owns. -/
def owned : OperationState → List EntryId
  | .RunState c _ _ inbox _ => inbox.steer ++ inbox.follow_up ++ inbox.writes ++ drained c
  | .CompactionState c _ _ => drained c
  | .NavigationState c _ => drained c

/-- The payload register of an entry exists. -/
def Store.has (s : Store) (id : EntryId) : Prop :=
  (s.cell .PendingEntry (pending_key id)).isSome

/-- The ranges `core/ids` keeps behind its opaque types. Gleam callers cannot
build an id outside them, but Lean can, so the invariant has to say so. -/
def InRange (id : EntryId) : Prop :=
  0 ≤ id.uuid.ms ∧ id.uuid.ms < 2 ^ 48 ∧ 0 ≤ id.uuid.rand_a ∧ id.uuid.rand_a < 2 ^ 12 ∧
    0 ≤ id.uuid.rand_b ∧ id.uuid.rand_b < 2 ^ 62

/-- Each owned id is well formed, owned once, and has its payload stored. -/
structure Safe (s : Store) (state : OperationState) : Prop where
  ranged : ∀ id ∈ owned state, InRange id
  once : (owned state).Nodup
  present : ∀ id ∈ owned state, s.has id

/-- The one fact assumed about id text: different ids print differently. -/
def KeysInjective : Prop :=
  ∀ a b : EntryId, InRange a → InRange b → pending_key a = pending_key b → a = b

/-- A newly minted id is well formed and not already in use. `core/ids` gives the
first by masking and the second only with overwhelming probability. -/
def Fresh (id : EntryId) (state : OperationState) : Prop :=
  InRange id ∧ id ∉ owned state

/-! ## Admission -/

/-- What all three run admissions do: they put a new payload in the store and add
its id to one queue. -/
theorem admit_safe {s s' : Store} {op : Operation} {state next : OperationState}
    {seq : Int} {entry : EntryId} {payload : PendingEntry}
    (safe : Safe s state) (fresh : Fresh entry state)
    (adds : (owned next).Perm (entry :: owned state))
    (ok : s.commit ⟨[set_pending entry payload, set_op_state op.id next],
      [expect_op_state op.id seq]⟩ = some s') : Safe s' next := by
  simp only [Store.commit] at ok
  split at ok <;> simp at ok
  subst ok
  constructor
  · intro id member
    rcases List.mem_cons.mp (adds.mem_iff.mp member) with rfl | h
    · exact fresh.1
    · exact safe.ranged id h
  · exact adds.nodup_iff.mpr (List.nodup_cons.mpr ⟨fresh.2, safe.once⟩)
  · intro id member
    have := adds.mem_iff.mp member
    simp only [Store.has, set_pending, set_op_state, machine.internal.build.set, Store.write]
    by_cases same : pending_key id = pending_key entry
    · simp [same]
    · have : id ∈ owned state := by
        rcases List.mem_cons.mp this with rfl | h
        · exact absurd rfl same
        · exact h
      simpa [same, Store.has] using safe.present id this

theorem enqueue_steer_safe {s s' : Store} {op state seq gen payload plan}
    (safe : Safe s state) (fresh : Fresh (mint_entry gen).1 state)
    (planned : enqueue_steer op state seq gen payload = .ok plan)
    (ok : s.commit plan.tx = some s') : Safe s' plan.next := by
  cases state with
  | RunState c st ph inbox la =>
    cases c <;> simp [enqueue_steer, with_running_run] at planned
    subst planned
    refine admit_safe safe fresh ?_ ok
    simp only [owned, List.append_assoc, List.singleton_append]
    exact List.perm_middle
  | _ => simp [enqueue_steer, with_running_run] at planned

theorem enqueue_follow_up_safe {s s' : Store} {op state seq gen payload plan}
    (safe : Safe s state) (fresh : Fresh (mint_entry gen).1 state)
    (planned : enqueue_follow_up op state seq gen payload = .ok plan)
    (ok : s.commit plan.tx = some s') : Safe s' plan.next := by
  cases state with
  | RunState c st ph inbox la =>
    cases c <;> simp [enqueue_follow_up, with_running_run] at planned
    subst planned
    refine admit_safe safe fresh ?_ ok
    have := @List.perm_middle _ (mint_entry gen).1 (inbox.steer ++ inbox.follow_up)
      (inbox.writes ++ drained .Running)
    simpa [owned] using this
  | _ => simp [enqueue_follow_up, with_running_run] at planned

theorem enqueue_write_safe {s s' : Store} {op state seq gen payload plan}
    (safe : Safe s state) (fresh : Fresh (mint_entry gen).1 state)
    (planned : enqueue_write op state seq gen payload = .ok plan)
    (ok : s.commit plan.tx = some s') : Safe s' plan.next := by
  cases state with
  | RunState c st ph inbox la =>
    simp [enqueue_write] at planned
    subst planned
    refine admit_safe safe fresh ?_ ok
    have := @List.perm_middle _ (mint_entry gen).1
      (inbox.steer ++ inbox.follow_up ++ inbox.writes) (drained c)
    simpa [owned] using this
  | _ => simp [enqueue_write] at planned

/-! ## Cancellation and abort -/

theorem cancel_queued_safe (keys : KeysInjective) {s s' : Store}
    {op state seq entry next tx} (safe : Safe s state)
    (planned : cancel_queued op state seq entry = .CancelledQueued next tx)
    (ok : s.commit tx = some s') : Safe s' next ∧ entry ∉ owned next := by
  cases state with
  | RunState c st ph inbox la =>
    simp only [cancel_queued, gleam.bool.guard, gleam.list.contains_eq,
      gleam.list.filter_eq] at planned
    split at planned <;> simp at planned
    rename_i queued
    obtain ⟨rfl, rfl⟩ := planned
    -- `entry` is queued, and owned once, so the drained ids do not include it.
    have nodup := safe.once
    simp only [owned] at nodup
    have apart : entry ∉ drained c := by
      intro bad
      refine (List.nodup_append.mp nodup).2.2 entry ?_ entry bad rfl
      simp only [List.mem_append]
      grind
    have gone : entry ∉ owned (.RunState c st ph
        ⟨inbox.steer.filter (fun i => !(i == entry)),
         inbox.follow_up.filter (fun i => !(i == entry)),
         inbox.writes.filter (fun i => !(i == entry))⟩ la) := by
      simp [owned, apart]
    have sub : (owned (.RunState c st ph
        ⟨inbox.steer.filter (fun i => !(i == entry)),
         inbox.follow_up.filter (fun i => !(i == entry)),
         inbox.writes.filter (fun i => !(i == entry))⟩ la)).Sublist
        (owned (.RunState c st ph inbox la)) := by
      simp only [owned]
      exact ((List.filter_sublist.append List.filter_sublist).append
        List.filter_sublist).append (List.Sublist.refl _)
    refine ⟨⟨fun id h => safe.ranged id (sub.subset h), sub.nodup safe.once, ?_⟩, gone⟩
    simp only [Store.commit] at ok
    split at ok <;> simp at ok
    subst ok
    intro id member
    have differs : pending_key id ≠ pending_key entry := by
      intro same
      have ranged : InRange entry := safe.ranged entry (by
        simp only [owned, List.mem_append]
        grind)
      exact gone (keys _ _ (safe.ranged id (sub.subset member)) ranged same ▸ member)
    simpa [Store.has, set_op_state, machine.internal.build.set, delete_pending, Store.write, differs]
      using safe.present id (sub.subset member)
  | _ => simp [cancel_queued] at planned

/-- The first abort keeps every id: nothing queued is lost or duplicated. -/
theorem abort_conserves {op state seq now next tx ds df}
    (planned : request_abort op state seq now = .AbortPlanned next tx ds df) :
    (owned next).Perm (owned state) := by
  cases state with
  | RunState c st ph inbox la =>
    cases c <;> simp [request_abort, abort_running, OperationState.control] at planned
    obtain ⟨rfl, _⟩ := planned
    simp only [owned, drained, List.nil_append, List.append_nil]
    exact List.perm_append_comm
  | _ c =>
    cases c <;>
      simp [request_abort, abort_running, cancelled, OperationState.control] at planned
    obtain ⟨rfl, _⟩ := planned
    simp [owned, drained]

theorem request_abort_safe {s s' : Store} {op state seq now next tx ds df}
    (safe : Safe s state)
    (planned : request_abort op state seq now = .AbortPlanned next tx ds df)
    (ok : s.commit tx = some s') : Safe s' next := by
  have perm := abort_conserves planned
  have shape : tx = abort_tx op seq next := by
    cases state <;> rename_i c _ <;> skip
    all_goals
      simp only [request_abort, abort_running] at planned
      split at planned <;> simp at planned
      obtain ⟨rfl, rfl, _⟩ := planned
      rfl
  subst shape
  refine ⟨fun id h => safe.ranged id (perm.mem_iff.mp h), perm.nodup_iff.mpr safe.once,
    fun id member => ?_⟩
  simp only [Store.commit] at ok
  split at ok <;> simp only [Option.some.injEq, reduceCtorEq] at ok
  subst ok
  simpa [abort_tx, Store.has, set_op_state, machine.internal.build.set, Store.write] using
    safe.present id (perm.mem_iff.mp member)

/-- A repeated abort plans no write. -/
theorem abort_idempotent {op state seq now next tx ds df} (seq' now' : Int)
    (planned : request_abort op state seq now = .AbortPlanned next tx ds df) :
    request_abort op next seq' now' = .AbortAlreadyRequested ds df := by
  cases state <;> rename_i c _ <;> skip
  all_goals
    simp only [request_abort, abort_running, cancelled] at planned
    split at planned <;> simp_all
    obtain ⟨rfl, _, rfl, rfl⟩ := planned
    simp [request_abort, OperationState.control]

/-! ## Whole runs

`Plan` collects what the module can plan from a state read at `seq`. The proofs
below hold for any sequence of plans, whichever of them commit. -/

inductive Plan (op : Operation) (state : OperationState) (seq : Int) :
    Tx → OperationState → Prop where
  | steer {gen payload plan} (fresh : Fresh (mint_entry gen).1 state)
      (planned : enqueue_steer op state seq gen payload = .ok plan) :
      Plan op state seq plan.tx plan.next
  | follow_up {gen payload plan} (fresh : Fresh (mint_entry gen).1 state)
      (planned : enqueue_follow_up op state seq gen payload = .ok plan) :
      Plan op state seq plan.tx plan.next
  | write {gen payload plan} (fresh : Fresh (mint_entry gen).1 state)
      (planned : enqueue_write op state seq gen payload = .ok plan) :
      Plan op state seq plan.tx plan.next
  | cancel {entry next tx}
      (planned : cancel_queued op state seq entry = .CancelledQueued next tx) :
      Plan op state seq tx next
  | abort {now next tx ds df}
      (planned : request_abort op state seq now = .AbortPlanned next tx ds df) :
      Plan op state seq tx next

theorem Plan.safe (keys : KeysInjective) {s s' : Store} {op state seq tx next}
    (plan : Plan op state seq tx next) (safe : Safe s state)
    (ok : s.commit tx = some s') : Safe s' next := by
  cases plan with
  | steer fresh planned => exact enqueue_steer_safe safe fresh planned ok
  | follow_up fresh planned => exact enqueue_follow_up_safe safe fresh planned ok
  | write fresh planned => exact enqueue_write_safe safe fresh planned ok
  | cancel planned => exact (cancel_queued_safe keys safe planned ok).1
  | abort planned => exact request_abort_safe safe planned ok

/-- Every plan is one of three transactions, each guarded by the `op.state` seq
it was computed from and each writing the state it leads to. -/
theorem Plan.shape {op state seq tx next} (plan : Plan op state seq tx next) :
    tx.expected = [expect_op_state op.id seq] ∧
    ((∃ e p, tx.writes = [set_pending e p, set_op_state op.id next]) ∨
     (∃ e, tx.writes = [set_op_state op.id next, delete_pending e]) ∨
     tx.writes = [set_op_state op.id next]) := by
  cases plan with
  | steer _ planned =>
    cases state with
    | RunState c =>
      cases c <;> simp [enqueue_steer, with_running_run] at planned
      subst planned; exact ⟨rfl, .inl ⟨_, _, rfl⟩⟩
    | _ => simp [enqueue_steer, with_running_run] at planned
  | follow_up _ planned =>
    cases state with
    | RunState c =>
      cases c <;> simp [enqueue_follow_up, with_running_run] at planned
      subst planned; exact ⟨rfl, .inl ⟨_, _, rfl⟩⟩
    | _ => simp [enqueue_follow_up, with_running_run] at planned
  | write _ planned =>
    cases state <;> simp [enqueue_write] at planned
    subst planned; exact ⟨rfl, .inl ⟨_, _, rfl⟩⟩
  | cancel planned =>
    cases state <;> simp only [cancel_queued, gleam.bool.guard, reduceCtorEq] at planned
    split at planned <;> simp at planned
    obtain ⟨rfl, rfl⟩ := planned
    exact ⟨rfl, .inr (.inl ⟨_, rfl⟩)⟩
  | abort planned =>
    cases state <;> simp only [request_abort, abort_running] at planned <;>
      split at planned <;> simp at planned <;>
      obtain ⟨rfl, rfl, _⟩ := planned <;> exact ⟨rfl, .inr (.inr rfl)⟩

/-- The store holds `state` as the operation's durable program counter. -/
def Store.records (s : Store) (op : Operation) (state : OperationState) : Prop :=
  (s.cell .OpState (op_key op.id)).map Prod.fst =
    some (core.register.value (machine.codec.encode_state state))

/-- Seqs already in the store are older than the next one it will assign. -/
def Store.Ordered (s : Store) : Prop :=
  ∀ ns key value, s.cell ns key = some value → value.2 < s.next

theorem Store.write_ordered {s : Store} (h : s.Ordered) (w : Write) :
    (s.write w).Ordered := by
  intro ns key value found
  cases w <;> simp only [Store.write] at found ⊢
  case SetRegister =>
    split at found
    · cases found; simp; omega
    · have := h _ _ _ found; omega
  case DeleteRegister =>
    split at found
    · simp at found
    · have := h _ _ _ found; omega
  all_goals (have := h _ _ _ found; omega)

theorem Store.commit_ordered {s s' : Store} {tx : Tx} (h : s.Ordered)
    (ok : s.commit tx = some s') : s'.Ordered := by
  simp only [Store.commit] at ok
  split at ok <;> simp only [Option.some.injEq, reduceCtorEq] at ok
  subst ok
  rename_i held
  clear held
  generalize tx.writes = writes
  induction writes generalizing s with
  | nil => exact h
  | cons w ws ih => exact ih (Store.write_ordered h w)

/-- A committed plan leaves its next state as the recorded one, under a seq no
earlier reader can have seen. -/
theorem Plan.recorded {s s' : Store} {op state seq tx next}
    (plan : Plan op state seq tx next) (ok : s.commit tx = some s') :
    s'.records op next ∧
      ∀ v n, s'.cell .OpState (op_key op.id) = some (v, n) → s.next ≤ n := by
  obtain ⟨_, shape⟩ := plan.shape
  simp only [Store.commit] at ok
  split at ok <;> simp only [Option.some.injEq, reduceCtorEq] at ok
  subst ok
  rcases shape with ⟨e, p, h⟩ | ⟨e, h⟩ | h <;> rw [h] <;>
    simp [Store.records, set_pending, set_op_state, delete_pending,
      machine.internal.build.set, Store.write] <;> grind

/-- No lost update. Two plans computed from the same read cannot both commit. -/
theorem no_lost_update {s s' : Store} {op state seq tx₁ tx₂ next₁ next₂}
    (ordered : s.Ordered)
    (first : Plan op state seq tx₁ next₁) (second : Plan op state seq tx₂ next₂)
    (ok : s.commit tx₁ = some s') : s'.commit tx₂ = none := by
  obtain ⟨written, later⟩ := first.recorded ok
  have before : s.holds (expect_op_state op.id seq) := by
    simp only [Store.commit] at ok
    split at ok
    · rename_i h; exact h _ (by simp [first.shape.1])
    · simp at ok
  simp only [Store.commit]
  split
  · rename_i h
    have after := h (expect_op_state op.id seq) (by simp [second.shape.1])
    simp only [Store.holds, expect_op_state] at before after
    cases now : s'.cell .OpState (op_key op.id) with
    | none => simp [now] at after
    | some latest =>
    have := later latest.1 latest.2 now
    simp [now] at after
    cases old : s.cell .OpState (op_key op.id) with
    | none => simp [old] at before
    | some cell =>
      have := ordered _ _ _ old
      simp [old] at before
      omega
  · rfl

/-- What storage can hold after any number of plans, each of which committed,
lost its race, or was cut off by a crash. Only a commit changes the store. -/
inductive Reaches (op : Operation) (s₀ : Store) (state₀ : OperationState) :
    Store → OperationState → Prop where
  | start : Reaches op s₀ state₀ s₀ state₀
  | commit {s s' state seq tx next} (before : Reaches op s₀ state₀ s state)
      (plan : Plan op state seq tx next) (ok : s.commit tx = some s') :
      Reaches op s₀ state₀ s' next

/-- Recovery is sound. At every point a crash can expose, the store records the
state the run is in, and every payload that state owns is there exactly once. -/
theorem recovery_safe (keys : KeysInjective) {op s₀ state₀ s state}
    (safe : Safe s₀ state₀) (recorded : s₀.records op state₀)
    (run : Reaches op s₀ state₀ s state) : s.records op state ∧ Safe s state := by
  induction run with
  | start => exact ⟨recorded, safe⟩
  | commit _ plan ok ih => exact ⟨(plan.recorded ok).1, plan.safe keys ih.2 ok⟩

#print axioms recovery_safe
#print axioms no_lost_update
#print axioms abort_idempotent
