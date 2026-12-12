//// Persistent operation budgets count wall time since durable acceptance
//// and reported usage since the first request. The token counter shares the
//// planner's transaction, so a retry after a stale write cannot charge twice.

import core/ids
import core/json
import core/register
import core/tx
import gleam/list
import gleam/option.{type Option, None}

/// Per-operation limits, independent of individual request timeouts.
pub type Limits {
  Limits(
    /// Wall seconds including sleep and downtime.
    max_seconds: Option(Int),
    /// Reported tokens at which generation admission stops.
    max_tokens: Option(Int),
  )
}

/// No operator limits are implicit.
pub const unlimited = Limits(max_seconds: None, max_tokens: None)

/// Only the driver may maintain this transient fact.
pub const key_prefix = "persistent.tokens/"

/// The op id isolates overlapping strands and successive runs.
///
/// ## Examples
///
/// ```gleam
/// // persistent.key(op.id)
/// ```
pub fn key(id: ids.OpId) -> String {
  key_prefix <> ids.op_id_to_string(id)
}

/// Advance the counter using the same aggregate usage the ledger records,
/// including summary requests with no corresponding assistant entry.
///
/// ## Examples
///
/// ```gleam
/// // persistent.charge(op.id, tokens, plan_tx)
/// ```
pub fn charge(id: ids.OpId, spent: Int, plan: tx.Tx) -> tx.Tx {
  let total =
    list.fold(plan.writes, spent, fn(sum, write) {
      // No other write represents a new settled request.
      case write {
        tx.InsertUsage(row) -> sum + row.usage.total_tokens
        _ -> sum
      }
    })

  // The op.state expectation fences both the ledger and this counter.
  case total == spent {
    True -> plan
    False -> {
      let write =
        tx.SetRegister(
          register.FactCustom,
          key(id),
          register.value(json.Int(total)),
        )
      tx.Tx(..plan, writes: [write, ..plan.writes])
    }
  }
}
