%% The handler keys of a rendered home, as the browser sends them, for
%% insights_socket_test. Lustre keeps the handlers beneath a `Map` node apart
%% from the table of the node's parent, under paths relative to the subtree, and
%% the browser joins the node's own path and the relative one with the subtree
%% separator, a carriage return (`lustre/vdom/path`, `separator_subtree`). This
%% helper and the socket share that literal, so `page_events_ffi:resolves/2` in
%% the web_view tests is what pins it to Lustre's own lookup.
-module(client_insights_keys_ffi).
-export([handlers/1]).

handlers(View) ->
    Cache = 'lustre@vdom@cache':from_node(View),
    Events = 'lustre@vdom@cache':events(Cache),
    lists:sort(collect(top, Events)).

collect(Prefix, Events) ->
    Own = [absolute_event(Prefix, Key)
           || Key <- maps:keys(element(2, Events))],
    Mapped = lists:append(
        [collect(absolute_path(Prefix, Path), element(3, Child))
         || {Path, Child} <- maps:to_list(element(3, Events))]),
    Own ++ Mapped.

absolute_event(top, Key) ->
    Key;
absolute_event(Prefix, Key) ->
    [Path, Name] = binary:split(Key, <<"\n">>),
    <<(absolute_path(Prefix, Path))/binary, "\n", Name/binary>>.

absolute_path(top, Path) ->
    Path;
absolute_path(Prefix, Path) ->
    <<Prefix/binary, "\r", Path/binary>>.
