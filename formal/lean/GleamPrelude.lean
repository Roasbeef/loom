/-! Hand-written models of what Gleam source cannot define. This file is trusted. -/

/-- A Gleam float. Its arithmetic is deliberately uninterpreted. -/
structure GleamFloat where
  bits : UInt64
  deriving DecidableEq, Inhabited

namespace GleamFloat
opaque literal : String → GleamFloat
opaque add : GleamFloat → GleamFloat → GleamFloat
opaque sub : GleamFloat → GleamFloat → GleamFloat
opaque mul : GleamFloat → GleamFloat → GleamFloat
opaque div : GleamFloat → GleamFloat → GleamFloat
opaque lt : GleamFloat → GleamFloat → Bool
opaque le : GleamFloat → GleamFloat → Bool
end GleamFloat

namespace GleamInt
/-- Truncated division, with division by zero giving zero. -/
def div (a b : Int) : Int := Int.tdiv a b
/-- Truncated remainder. Lean's `tmod a 0` is `a`, but Gleam's `a % 0` is `0`. -/
def rem (a b : Int) : Int := if b = 0 then 0 else Int.tmod a b
end GleamInt
