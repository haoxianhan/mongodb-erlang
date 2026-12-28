-module(mc_saslprep).
-export([prepare/1]).

-include("mc_stringprep.hrl").

%% RFC 4013 stored strings. Reject unassigned input before OTP's newer
%% normalization tables can turn it into an assigned character.
-spec prepare(unicode:chardata()) -> binary().
prepare(Password) ->
  case unicode:characters_to_list(Password, utf8) of
    Chars when is_list(Chars) ->
      validate(not lists:any(fun unassigned/1, Chars)),
      Mapped = [map_char(C) || C <- Chars, not mapped_to_nothing(C)],
      Normal = unicode:characters_to_nfkc_list(Mapped),
      validate(not lists:any(fun prohibited/1, Normal)),
      validate(valid_direction(Normal)),
      unicode:characters_to_binary(Normal);
    _ -> error(invalid_saslprep)
  end.

%% Unicode normalization corrections introduced after Unicode 3.2.
map_char(16#2F868) -> 16#2136A;
map_char(16#2F874) -> 16#5F33;
map_char(16#2F91F) -> 16#43AB;
map_char(16#2F95F) -> 16#7AAE;
map_char(16#2F9BF) -> 16#4D57;
map_char(C) ->
  case space(C) of
    true -> 32;
    false -> C
  end.

valid_direction(Chars) ->
  not lists:any(fun randal/1, Chars) orelse
    (randal(hd(Chars)) andalso randal(lists:last(Chars)) andalso
      not lists:any(fun left_to_right/1, Chars)).

validate(true) -> ok;
validate(false) -> error(invalid_saslprep).
