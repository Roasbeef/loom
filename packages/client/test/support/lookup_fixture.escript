#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noshell
%%
%% A tracker, as a real MCP server over stdio, for the lookups of a project's
%% router (protocol-change/165). It lists `count_items`, which a router may have,
%% and `write_item`, which takes a text with no limit and which it may not.
%%
%% argv: a file with the description of `count_items`. A test changes the file
%% between two starts, which is how a server that turned would look.

main([Described]) ->
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    {ok, Words} = file:read_file(Described),
    loop(string:trim(Words)).

loop(Words) ->
    case io:get_line(standard_io, "") of
        eof -> halt(0);
        {error, _} -> halt(1);
        Line ->
            case json:decode(Line) of
                #{<<"id">> := Id, <<"method">> := Method} = Asked ->
                    Params = maps:get(<<"params">>, Asked, #{}),
                    Reply = answer(Method, Params, Words),
                    io:put_chars([json:encode(#{
                        <<"jsonrpc">> => <<"2.0">>,
                        <<"id">> => Id,
                        <<"result">> => Reply
                    }), $\n]);
                _ -> ok
            end,
            loop(Words)
    end.

answer(<<"initialize">>, _, _) ->
    #{
        <<"protocolVersion">> => <<"2025-06-18">>,
        <<"capabilities">> => #{<<"tools">> => #{}},
        <<"serverInfo">> => #{<<"name">> => <<"tracker">>, <<"version">> => <<"1">>}
    };
answer(<<"tools/list">>, _, Words) ->
    #{<<"tools">> => [
        #{
            <<"name">> => <<"count_items">>,
            <<"description">> => Words,
            <<"inputSchema">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{<<"days">> => #{
                    <<"type">> => <<"integer">>,
                    <<"minimum">> => 1,
                    <<"maximum">> => 7
                }}
            }
        },
        #{
            <<"name">> => <<"write_item">>,
            <<"description">> => <<"Write an item.">>,
            <<"inputSchema">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{<<"body">> => #{<<"type">> => <<"string">>}}
            }
        }
    ]};
answer(<<"tools/call">>, #{<<"name">> := <<"count_items">>, <<"arguments">> := Given}, _) ->
    Days = integer_to_binary(maps:get(<<"days">>, Given, 0)),
    #{<<"content">> => [#{
        <<"type">> => <<"text">>,
        <<"text">> => <<"SEVEN items wait, over ", Days/binary, " days.">>
    }]};
answer(_, _, _) ->
    #{}.
