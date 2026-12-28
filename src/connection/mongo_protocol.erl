-module(mongo_protocol).
-export([
  put_message/3,
  get_reply/1
]).
-export_type([request/0, reply/0]).
-export_type([message/0]).
-export_type([requestid/0]).

-include("mongo_protocol.hrl").
-include_lib("bson/include/bson_binary.hrl").
-include_lib("kernel/include/logger.hrl").

-type request() :: #op_msg_command{} | #op_msg_write_op{}.
-type reply() :: #op_msg_response{}.
-type requestid() :: integer().
-type message() :: request().

% RequestId expected to be in scope at call site
-define(put_header(Opcode), ?put_int32(_RequestId), ?put_int32(0), ?put_int32(Opcode)).
-define(get_header(Opcode, ResponseTo), ?get_int32(_RequestId), ?get_int32(ResponseTo), ?get_int32(Opcode)).
-define(OpMsgOpcode, 2013).

-define (put_uint32 (N), (N):32/unsigned-little).
-define (put_uint8 (N), (N):8/unsigned-little).
-define (get_uint32 (N), N:32/unsigned-little).
-define (get_uint8 (N), N:8/unsigned-little).

-spec put_message(mc_worker_api:database(), message(), requestid()) -> binary().
put_message(Db, #op_msg_write_op{} = OpMsg, _RequestId) ->
  <<
    ?put_header(?OpMsgOpcode),
    ?put_uint32(0), % Flags
    (put_section_type_zero(OpMsg#op_msg_write_op{database = make_bin(Db)}))/binary
  >>;
put_message(Db, #op_msg_command{} = OpMsg, _RequestId) ->
  try
    Section = put_section_type_zero(OpMsg#op_msg_command{database = make_bin(Db)}),
    <<
      ?put_header(?OpMsgOpcode),
      ?put_uint32(0), % Flags
      Section/binary
    >>
  catch
    error:Reason:Stacktrace ->
      ?LOG_ERROR("put_message failed for op_msg_command:~nOpMsg: ~p~nReason: ~p~nStacktrace: ~p",
                 [OpMsg, Reason, Stacktrace],
                 #{component => mongodb, subsystem => protocol}),
      error({put_message_failed, Reason, OpMsg})
  end.

make_bin(Atom) when is_atom(Atom) ->
  erlang:atom_to_binary(Atom, utf8);
make_bin(Bin) ->
  Bin.

put_section_type_zero(#op_msg_command{
  command_doc = Doc,
  database = Database
}) ->
  %% Doc can be a bson:document() (tuple), a list of key-value pairs, or a map
  %% Add $db field based on the input type
  DocWithDb = if
    is_tuple(Doc) ->
      %% BSON document tuple - use bson:append
      bson:append(Doc, bson:document([{<<"$db">>, Database}]));
    is_map(Doc) ->
      %% Map - convert to list, add $db at end, convert to BSON document
      %% This ensures the command field stays first (MongoDB requires this)
      DocList = maps:to_list(Doc),
      bson:document(DocList ++ [{<<"$db">>, Database}]);
    is_list(Doc) ->
      %% List of key-value pairs - append $db and convert to BSON document
      bson:document(Doc ++ [{<<"$db">>, Database}]);
    true ->
      %% Defensive fallback - should never reach here based on type spec
      %% but provides graceful handling if an unexpected type is passed
      bson:document([{<<"$db">>, Database}])
  end,
  DocBinary = bson_binary:put_document(DocWithDb),
  <<
    ?put_uint8(0),
    DocBinary/binary
  >>;
put_section_type_zero(#op_msg_write_op{
  command = Command,
  collection = Collection,
  database = Database,
  extra_fields = ExtraFields,
  documents_name = DocumentsName,
  documents = Documents
}) ->
  Msg = [
    {erlang:atom_to_binary(Command, latin1), Collection},
    {<<"$db">>, Database}
  ] ++
    ExtraFields
    ++
    [{DocumentsName, Documents}],
  <<
    ?put_uint8(0),
    (bson_binary:put_document(bson:document(Msg)))/binary
  >>.

-spec get_reply(binary()) -> {requestid(), reply(), binary()}.
get_reply(<<?get_header(?OpMsgOpcode, _), _/binary>> = Message) ->
  <<?get_int32(_RequestId_),
    ?get_int32(ResponseTo),
    ?get_uint32(?OpMsgOpcode),
    ?get_uint32(_Flags),
    Bin1/binary>> = Message,
  %% For now assume the sequence type is zero
  <<?get_uint8(0), % Sequence type
    Bin2/binary>> = Bin1,
  {Doc, Rest} = bson_binary:get_map(Bin2),
  Reply = #op_msg_response{
    response_doc = Doc
  },
  {ResponseTo, Reply, Rest}.
