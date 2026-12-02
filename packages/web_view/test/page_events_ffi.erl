%% The event handlers a rendered view registers, for page_events_test.
%% Lustre's server runtime looks a browser's event up by the key
%% `path ++ "\n" ++ name` in the handler table lustre/vdom/cache builds from
%% the view. Those modules are internal to Lustre, so the test reads the
%% table from Erlang instead of importing them.
-module(page_events_ffi).
-export([handlers/1, deep_handlers/1, resolves/2]).

%% The keys of the handler table of `View`'s render cache, sorted.
handlers(View) ->
    Cache = 'lustre@vdom@cache':from_node(View),
    Events = 'lustre@vdom@cache':events(Cache),
    lists:sort(maps:keys(element(2, Events))).

%% The same table with the handlers beneath `Map` nodes included, each at the
%% path the browser sends. Lustre keeps a mapped subtree's handlers apart from
%% its parent's, under keys relative to the subtree, and the browser joins the
%% `Map` node's path and the relative one with the subtree separator, a carriage
%% return (`lustre/vdom/path`, `separator_subtree`).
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
    <<Prefix/binary, "\r", Path/binary>>.

%% Whether the runtime finds a handler for `Key`, a "path\nname" key as
%% `deep_handlers` returns it, and the handler's decoder accepts an event of the
%% shape a browser sends for that name. The lookup is the server component's own
%% (`lustre/vdom/cache`, `handle`), which splits the path at the subtree
%% separator, so a path in any other format finds nothing.
resolves(View, Key) ->
    Cache = 'lustre@vdom@cache':from_node(View),
    [Path, Name] = binary:split(Key, <<"\n">>),
    {_, Found} = 'lustre@vdom@cache':handle(Cache, Path, Name, sample_event(Name)),
    case Found of
        {ok, _} -> true;
        {error, _} -> false
    end.

sample_event(<<"keydown">>) ->
    #{<<"key">> => <<"u">>, <<"shiftKey">> => false, <<"ctrlKey">> => false,
      <<"altKey">> => false, <<"metaKey">> => false, <<"repeat">> => false,
      <<"target">> => #{<<"tagName">> => <<"DIV">>}};
sample_event(<<"change">>) ->
    #{<<"target">> => #{<<"value">> => <<"all">>}};
sample_event(_) ->
    #{}.
