//// A sleep request is data, never a blocking tool effect. The planner
//// waits on the staged result before placing it in the conversation. Its
//// durable timestamp anchors the deadline even after a strand restart.

import core/clock as wall
import core/json
import gleam/int
import gleam/option.{None, Some}
import tools/tool

/// Validates a bounded delay and returns the marker the planner recognizes.
///
/// ## Examples
///
/// ```gleam
/// assert clock.sleep_tool().name == "clock_sleep"
/// ```
///
pub fn sleep_tool() -> tool.Tool {
  tool.Tool(
    name: "clock_sleep",
    description: "Pause this run for up to the requested number of milliseconds. Steering wakes it early. Call alone, without other tools in the same response.",
    prompt_snippet: None,
    schema: tool.object_schema(
      [
        #(
          "duration_ms",
          tool.integer_property(
            "Whole milliseconds to wait, 1 through 43200000 (12 hours).",
          ),
        ),
      ],
      ["duration_ms"],
    ),
    replay: tool.Safe,
    execution_mode: tool.Exclusive,
    requirements: tool.read_requirements,
    run: fn(_ctx, args) {
      use duration <- tool.with_arg(tool.optional_int(args, "duration_ms"))

      // A failed validation must never stage a sleep marker.
      case duration {
        Some(n) if n >= 1 && n <= 43_200_000 ->
          tool.success("Sleep requested.")
          |> tool.with_details(json.Object([#("duration_ms", json.Int(n))]))
        Some(_) | None ->
          tool.failure("`duration_ms` must be between 1 and 43200000.")
      }
    },
  )
}

/// Reads Unix milliseconds from the injected clock, including in simulations.
///
/// ## Examples
///
/// ```gleam
/// assert clock.time_tool().name == "clock_curr_time"
/// ```
///
pub fn time_tool() -> tool.Tool {
  tool.Tool(
    name: "clock_curr_time",
    description: "Read the current Unix time in milliseconds.",
    prompt_snippet: None,
    schema: tool.object_schema([], []),
    replay: tool.Safe,
    execution_mode: tool.Concurrent,
    requirements: tool.read_requirements,
    run: fn(ctx, _args) {
      let #(now, _) = wall.read(ctx.clock)
      tool.success(int.to_string(now))
      |> tool.with_details(json.Object([#("unix_ms", json.Int(now))]))
    },
  )
}
