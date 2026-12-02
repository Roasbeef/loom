%% The event handlers a rendered view registers, for page_events_test.
%% Lustre's server runtime looks a browser's event up by the key
%% `path ++ "\n" ++ name` in the handler table lustre/vdom/cache builds from
%% the view. Those modules are internal to Lustre, so the test reads the
%% table from Erlang instead of importing them.
-module(page_events_ffi).
-export([handlers/1, deep_handlers/1]).

%% The keys of the handler table of `View`'s render cache, sorted.
handlers(View) ->
    Cache = 'lustre@vdom@cache':from_node(View),
    Events = 'lustre@vdom@cache':events(Cache),
    lists:sort(maps:keys(element(2, Events))).

%% The same table with the handlers beneath `Map` nodes included, each at the
%% path the browser sends. Lustre keeps a mapped subtree's handlers apart from
%% its parent's, under keys relative to the subtree: the subtree's own root is
%% segment 0 and stands where the `Map` node stands, so a handler's browser path
%% is the node's path followed by every segment after that first one.
deep_handlers(View) ->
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
    case binary:split(Path, <<"\t">>) of
        [_Root] -> Prefix;
        [_Root, Rest] -> <<Prefix/binary, "\t", Rest/binary>>
    end.
