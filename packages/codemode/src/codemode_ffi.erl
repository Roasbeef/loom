%% Erlang shims for the codemode package (house rule: one flat FFI module
%% per package; every function here is reached only through the Gleam
%% externals in codemode/internal/ffi_*.gleam).
%%
%% Most operations serve the broker end of one AF_UNIX capability socket: the
%% link a jailed satellite node connects back on. Options mirror the
%% satellite side in cap_ffi:connect_unix/1 exactly — binary, passive,
%% raw packets — because the two ends must agree that Gleam, not the port
%% driver, owns frame boundaries. Bounded literal inflation is the other native
%% operation: the pure Gleam byte parser inspects its output without interning
%% atoms or decoding untrusted Erlang terms.
%%
%% Each shim converts to Gleam conventions at the boundary: exceptions are
%% caught, results come back as {ok, X} | {error, E}, and error reasons are
%% rendered to binaries so the Gleam side stays total and printable.
-module(codemode_ffi).

-export([
    clone_tree/3,
    measure/2,
    measure_for/3,
    listen_unix/1,
    accept_unix/2,
    socket_recv/1,
    socket_send/2,
    socket_close/1,
    listener_close/1,
    literal_bytes/1
]).

%% gen_tcp:listen/2 with an {ifaddr, {local, Path}} address — the BEAM's
%% only route to an AF_UNIX listener. A stale socket file from a crashed
%% previous run is unlinked first; bind(2) refuses an existing path even
%% when nothing is listening on it. backlog 1 is deliberate: exactly one
%% satellite per execution ever connects.
listen_unix(Path) ->
    try
        PathList = unicode:characters_to_list(Path),
        _ = file:delete(PathList),
        Options = [
            {ifaddr, {local, PathList}},
            binary,
            {active, false},
            {packet, raw},
            {backlog, 1}
        ],
        case gen_tcp:listen(0, Options) of
            {ok, Listener} -> {ok, Listener};
            {error, Reason} -> {error, describe(Reason)}
        end
    catch
        _:Error -> {error, describe(Error)}
    end.

%% gen_tcp:accept/2. A timeout is its own Gleam variant (the atom
%% accept_timeout) rather than an error string, so the caller can poll:
%% between attempts it checks whether the node it launched has already
%% died, which is the only way to notice a satellite that never connects.
accept_unix(Listener, TimeoutMs) ->
    try
        case gen_tcp:accept(Listener, TimeoutMs) of
            {ok, Socket} -> {ok, Socket};
            {error, timeout} -> {error, accept_timeout};
            {error, Reason} -> {error, {accept_failed, describe(Reason)}}
        end
    catch
        _:Error -> {error, {accept_failed, describe(Error)}}
    end.

%% gen_tcp:recv/2 with length 0: block until some bytes arrive on the
%% passive socket and return whatever is available. A closed peer is the
%% ordinary end of an execution, so it is described plainly rather than as
%% a fault. Callable only by the process that accepted the socket.
socket_recv(Socket) ->
    try
        case gen_tcp:recv(Socket, 0) of
            {ok, Data} -> {ok, Data};
            {error, closed} -> {error, <<"the cap channel reached end of stream">>};
            {error, Reason} -> {error, describe(Reason)}
        end
    catch
        _:Error -> {error, describe(Error)}
    end.

%% gen_tcp:send/2 — write a whole frame. Callable from a process other
%% than the socket's owner, which is what lets the writer process serve
%% the host's outbound frames while the reader blocks in recv.
socket_send(Socket, Bytes) ->
    try
        case gen_tcp:send(Socket, Bytes) of
            ok -> {ok, nil};
            {error, Reason} -> {error, describe(Reason)}
        end
    catch
        _:Error -> {error, describe(Error)}
    end.

%% gen_tcp:close/1 on an accepted connection. Closing is what unblocks the
%% reader and what the satellite observes as EOF, so it is the teardown
%% primitive; idempotent from the caller's view.
socket_close(Socket) ->
    try gen_tcp:close(Socket) of
        _ -> nil
    catch
        _:_ -> nil
    end.

%% gen_tcp:close/1 on the listener. Unblocks an accept in flight; does not
%% unlink the socket file, which the Gleam side removes explicitly.
listener_close(Listener) ->
    try gen_tcp:close(Listener) of
        _ -> nil
    catch
        _:_ -> nil
    end.

%% Renders any Erlang error term as a printable binary, so no Gleam
%% signature has to admit a Dynamic.
describe(Reason) when is_atom(Reason) ->
    atom_to_binary(Reason, utf8);
describe(Reason) ->
    unicode:characters_to_binary(io_lib:format("~0p", [Reason])).

%% Literal inflation cannot use binary_to_term: that would intern names before
%% the cumulative atom budget can reserve them. safeInflate bounds actual
%% output even when the table's declared expanded size lies.
literal_bytes(<<0:32, Bytes/binary>>) when byte_size(Bytes) =< 8388608 ->
    {ok, Bytes};
literal_bytes(<<Size:32, Compressed/binary>>) when Size > 0, Size =< 8388608 ->
    Z = zlib:open(),
    try
        zlib:inflateInit(Z),
        Bytes = literal_inflate(Z, Compressed, 0, []),
        true = byte_size(Bytes) =:= Size,
        {ok, Bytes}
    catch _:_ -> {error, <<"invalid or oversized BEAM literal compression">>}
    after zlib:close(Z) end;
literal_bytes(_) -> {error, <<"BEAM expanded literals exceed 8 MiB">>}.

literal_inflate(Z, Input, Written, Acc) ->
    {Status, Output} = zlib:safeInflate(Z, Input),
    Next = Written + iolist_size(Output),
    true = Next =< 8388608,
    case Status of
        continue -> literal_inflate(Z, <<>>, Next, [Acc, Output]);
        finished -> iolist_to_binary([Acc, Output])
    end.

%% Darwin cp -c requests clonefile and copies normally on other volumes.
%% Passing absolute paths as separate arguments keeps the shell out of the
%% build. Never merge a partial copy with the portable implementation.
clone_tree(Source, Destination, Portable) ->
    case os:type() of
        {unix, darwin} ->
            Src = filename:absname(Source),
            Dst = filename:absname(Destination),
            try open_port({spawn_executable, "/bin/cp"},
                          [exit_status, use_stdio, stderr_to_stdout, binary,
                           {args, ["-cRp", Src, Dst]}]) of
                Port -> copied(Port)
            catch
                error:Reason -> {error, atom_to_binary(Reason)}
            end;
        _ -> Portable()
    end.

%% Drain diagnostics without copying workspace paths into the result.
copied(Port) ->
    receive
        {Port, {data, _}} -> copied(Port);
        {Port, {exit_status, 0}} -> {ok, nil};
        {Port, {exit_status, Status}} ->
            {error, <<"cp exited ", (integer_to_binary(Status))/binary>>}
    end.

%% The execution process identifies overlapping runs without logging source,
%% paths or the tool result. Disabled runs pay only the environment lookup.
measure(Phase, Operation) -> measure_for(self(), Phase, Operation).

measure_for(Owner, Phase, Operation) ->
    case os:getenv("LOOM_CODEMODE_TIMING") of
        "1" ->
            {Us, Result} = timer:tc(Operation),
            logger:notice("codemode phase=~s pid=~p us=~B", [Phase, Owner, Us]),
            Result;
        _ -> Operation()
    end.
