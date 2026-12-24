# Checks two laws about src/conc.gleam with Lynx, in every interleaving.
# Run from a Lynx checkout, after `gleam build` here:
#   mix run --no-compile /path/to/loom/formal/lynx/verify.exs
import Lynx.Lean

for path <- Path.wildcard(Path.join(__DIR__, "build/dev/erlang/*/ebin")),
    do: Code.prepend_path(path)

# Library code these laws never reach. Lynx raises if one is reached, so a
# wrong entry fails the proof and cannot make a false law pass.
cutoffs =
  [{:proc_lib, :crash_report, 4}, {:proc_lib, :make_dummy_args, 2}] ++
    [{:erlang, :whereis, 1}, {:erlang, :nodes, 0}, {:rpc, :call, 4}, {:rpc, :call, 5}] ++
    [{:erpc, :call, 4}, {:erpc, :call, 5}] ++
    [{:erlang, :spawn_request, 4}, {:erlang, :spawn_request, 5}]

for {name, proof} <- [atomic: ~LEAN"lynx_check", racy: ~LEAN"lynx_counterexample"] do
  laws = [%{name: {:"#{name}_law", []}, ensures: name, proof: proof}]
  IO.puts("== #{name}")

  for report <- Lynx.verify(:conc, laws, cutoffs: cutoffs) do
    IO.puts("#{report.module} #{report.status}")
    for d <- report[:diagnostics] || [], do: IO.puts(d.message)
  end
end
