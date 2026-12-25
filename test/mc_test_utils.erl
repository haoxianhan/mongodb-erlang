%%%-------------------------------------------------------------------
%%% @author tihon
%%% @copyright (C) 2016, <COMPANY>
%%% @doc
%%%
%%% @end
%%% Created : 12. Dec 2016 20:42
%%%-------------------------------------------------------------------
-module(mc_test_utils).
-author("tihon").

%% API
-export([
  collection/2,
  mongo_host/0,
  mongo_port/0,
  mongo_seed/0,
  mongo_connect_opts/1,
  mongo_auth_host/0,
  mongo_auth_port/0,
  mongo_auth_connect_opts/1
]).

collection(Mod, Case) ->
  Now = now_to_seconds(os:timestamp()),
  <<(atom_to_binary(?MODULE, utf8))/binary, $-,
    (atom_to_binary(Mod, utf8))/binary, $-,
    (atom_to_binary(Case, utf8))/binary, $-,
    (list_to_binary(integer_to_list(Now)))/binary>>.

mongo_host() ->
  os:getenv("MONGO_HOST", "localhost").

mongo_port() ->
  list_to_integer(os:getenv("MONGO_PORT", "27017")).

mongo_seed() ->
  mongo_host() ++ ":" ++ integer_to_list(mongo_port()).

mongo_connect_opts(Opts) ->
  add_default_opt(host, mongo_host(), add_default_opt(port, mongo_port(), Opts)).

mongo_auth_host() ->
  os:getenv("MONGO_AUTH_HOST", "localhost").

mongo_auth_port() ->
  list_to_integer(os:getenv("MONGO_AUTH_PORT", "27021")).

mongo_auth_connect_opts(Opts) ->
  add_default_opt(host, mongo_auth_host(), add_default_opt(port, mongo_auth_port(), Opts)).

%% @private
add_default_opt(Key, Value, Opts) ->
  case lists:keymember(Key, 1, Opts) of
    true -> Opts;
    false -> [{Key, Value} | Opts]
  end.

%% @private
now_to_seconds({Mega, Sec, _}) ->
  (Mega * 1000000) + Sec.
