import Queue
/-! Translated `gleam/list` functions agree with Lean's own, so that proofs can
use Lean's list library. These are proved once for every project. -/

namespace gleam.list

@[simp] theorem reverse_and_prepend_eq {a : Type} (xs ys : List a) :
    reverse_and_prepend xs ys = xs.reverse ++ ys := by
  induction xs generalizing ys with
  | nil => simp [reverse_and_prepend]
  | cons x xs ih => simp [reverse_and_prepend, ih]

@[simp] theorem reverse_eq {a : Type} (xs : List a) : reverse xs = xs.reverse := by
  simp [reverse]

theorem append_loop_eq {a : Type} (xs ys : List a) :
    append_loop xs ys = xs.reverse ++ ys := by
  induction xs generalizing ys with
  | nil => simp [append_loop]
  | cons x xs ih => simp [append_loop, ih]

@[simp] theorem append_eq {a : Type} (xs ys : List a) : append xs ys = xs ++ ys := by
  simp [append, append_loop_eq]

@[simp] theorem contains_eq {a : Type} [DecidableEq a] (xs : List a) (x : a) :
    contains xs x = decide (x ∈ xs) := by
  induction xs with
  | nil => simp [contains]
  | cons y ys ih =>
    simp only [contains, ih]
    by_cases h : y = x
    · simp [h]
    · simp [h, Ne.symm h]

theorem filter_loop_eq {a : Type} (xs : List a) (p : a → Bool) (acc : List a) :
    filter_loop xs p acc = acc.reverse ++ xs.filter p := by
  induction xs generalizing acc with
  | nil => simp [filter_loop]
  | cons x xs ih => cases h : p x <;> simp [filter_loop, ih, h]

@[simp] theorem filter_eq {a : Type} (xs : List a) (p : a → Bool) :
    filter xs p = xs.filter p := by
  simp [filter, filter_loop_eq]

end gleam.list
