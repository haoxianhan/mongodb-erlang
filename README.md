# mongodb-erlang

MongoDB driver for Erlang/OTP.

[![Run tests](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/test.yml/badge.svg)](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/test.yml)
[![Runs Dialyzer](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/dialyzer.yml/badge.svg)](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/dialyzer.yml)
[![Lint & Static Analysis](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/lint.yml/badge.svg)](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/lint.yml)
[![Docs](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/docs.yml/badge.svg)](https://github.com/haoxianhan/mongodb-erlang/actions/workflows/docs.yml)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

## Supported Versions

| Component | Supported Versions | Notes |
| :--- | :--- | :--- |
| **Erlang/OTP** | **27, 28, 29** | `minimum_otp_vsn` is `"27.0"`. Users on OTP 24–26 should stay on `3.6.x`. |
| **MongoDB** | **7.0, 8.0** | Tested in CI against MongoDB 7.0 & 8.0, plus MongoDB 8.2+ pre-auth `buildInfo` / `OP_MSG` `authSource` regression checks. |

## Installation

Add `mongodb` to your `rebar.config` dependencies:

```erlang
{deps, [
  {mongodb, {git, "https://github.com/haoxianhan/mongodb-erlang.git", {branch, "v4"}}}
]}.
```

Or pin a release tag:

```erlang
{deps, [
  {mongodb, {git, "https://github.com/haoxianhan/mongodb-erlang.git", {tag, "<tag>"}}}
]}.
```

For `erlang.mk`:

```makefile
DEPS = mongodb
dep_mongodb = git https://github.com/haoxianhan/mongodb-erlang.git <tag>
```

To clone and compile locally (requires Erlang/OTP 27+, `rebar3`, and `make`):

```bash
git clone https://github.com/haoxianhan/mongodb-erlang.git
cd mongodb-erlang
make
```

## Quick Start

Start the `mongodb` application and its dependencies:

```erlang
{ok, _} = application:ensure_all_started(mongodb).
```

The driver provides two API layers:

- **`mc_worker_api`** — operates directly on a single connection process (`mc_worker`). Ideal for standalone servers, `mongos` routers, or custom `poolboy` pools.
- **`mongo_api` / `mongoc`** — topology-aware client with automatic server discovery, heartbeat monitoring, read preference selection, and per-host `poolboy` connection pooling for standalone, replica set, and sharded deployments.

## Wire Protocol (`OP_MSG`)

MongoDB 3.6 introduced `OP_MSG`, and MongoDB 5.1+ removed the legacy opcodes (`OP_QUERY`, `OP_INSERT`, etc.).

By default, `use_legacy_protocol` is set to `auto`: on connection startup, the driver probes the server with `hello` over `OP_MSG` and selects `OP_MSG` automatically for all modern MongoDB servers.

You can override this globally via application configuration:

```erlang
application:set_env(mongodb, use_legacy_protocol, false).
```

Or per connection in `mc_worker_api:connect/1` / `mc_worker:start_link/1` options:

```erlang
{ok, Connection} = mc_worker_api:connect([
  {database, <<"test">>},
  {use_legacy_protocol, false}
]).
```

## `mc_worker_api` — Direct Connection Client

### Connecting and Authentication

Connect to `127.0.0.1:27017` (defaults) or specify connection, TLS, SRV, and authentication options:

```erlang
{ok, Conn} = mc_worker_api:connect([
  {host, "127.0.0.1"},
  {port, 27017},
  {database, <<"test">>},
  {auth_source, <<"admin">>},
  {login, <<"admin">>},
  {password, <<"secret">>}
]).
```

Common connection options:

| Option | Default | Description |
| :--- | :--- | :--- |
| `{host, string()}` | `"127.0.0.1"` | Server hostname or IP address. |
| `{port, integer()}` | `27017` | Server port. |
| `{srv, string() \| binary()}` | `undefined` | DNS SRV seed hostname (`_mongodb._tcp.<host>`). |
| `{database, binary()}` | `<<"test">>` | Default working database. |
| `{login, binary()}` | `undefined` | Username for authentication (`SCRAM-SHA-1`). |
| `{password, binary()}` | `undefined` | Password for authentication. |
| `{auth_source, binary() \| atom()}` | `<<"admin">>` | Authentication database for SASL commands. |
| `{ssl, boolean()}` | `false` | Enable TLS via `ssl`. |
| `{ssl_opts, proplists:proplist()}` | `[]` | Options passed to `ssl:connect/4`. |
| `{timeout, timeout()}` | `infinity` | TCP/TLS connect timeout. |
| `{use_legacy_protocol, auto \| false \| true}` | `auto` | Wire protocol selection (`OP_MSG` vs legacy). |
| `{register, atom() \| fun((pid()) -> any())}` | `undefined` | Register worker under a local name or callback. |
| `{next_req_fun, fun(() -> any())}` | `fun() -> ok end` | Hook invoked immediately after sending each request (for example early `poolboy:checkin/2` with `{strategy, fifo}`). |

To close a connection cleanly:

```erlang
ok = mc_worker_api:disconnect(Conn).
```

To run `mc_worker` under your own supervisor or `poolboy` pool, use `mc_worker:start_link/1` (or `{worker_module, {mc_worker_api, connect}}` when authenticating on startup).

### Inserting Documents

Documents can be Erlang maps or BSON tuples. Missing `_id` fields are generated automatically:

```erlang
Collection = <<"teams">>,
{{true, _}, Inserted} = mc_worker_api:insert(Conn, Collection, [
  #{<<"name">> => <<"Yankees">>,
    <<"home">> => #{<<"city">> => <<"New York">>, <<"state">> => <<"NY">>},
    <<"league">> => <<"American">>},
  #{<<"name">> => <<"Mets">>,
    <<"home">> => #{<<"city">> => <<"New York">>, <<"state">> => <<"NY">>},
    <<"league">> => <<"National">>}
]).
```

Map-based command form is also supported:

```erlang
mc_worker_api:insert(#{
  connection => Conn,
  collection => Collection,
  doc => #{<<"name">> => <<"Red Sox">>, <<"league">> => <<"American">>},
  write_concern => {<<"w">>, 1}
}).
```

### Finding Documents and Cursors

Use `find_one` to fetch a single matching document (or `undefined`), and `find` to open an `mc_cursor` process:

```erlang
%% Single document with projection and read preference
Doc = mc_worker_api:find_one(
  Conn,
  Collection,
  #{<<"league">> => <<"American">>},
  #{
    projector => #{<<"name">> => true},
    readopts => #{<<"mode">> => <<"primary">>}
  }
),

%% Streaming results with mc_cursor
{ok, Cursor} = mc_worker_api:find(Conn, Collection, #{<<"league">> => <<"National">>}),
{FirstDoc} = mc_cursor:next(Cursor),
ok = mc_cursor:close(Cursor).
```

Always close cursors explicitly with `mc_cursor:close/1` (for example in a `try ... after` block), including after draining results with `mc_cursor:rest/1`:

```erlang
{ok, Cursor} = mc_worker_api:find(Conn, Collection, #{}),
AllDocs = try
  mc_cursor:rest(Cursor)
after
  mc_cursor:close(Cursor)
end.
```

`mc_cursor` also provides `next_batch/1,2`, `take/2,3`, `foldl/4,5`, and `map/3`.

### Updating Documents

Use `mc_worker_api:update` with MongoDB update operators such as `$set`:

```erlang
Command = #{<<"$set">> => #{
  <<"home.city">> => <<"Bronx">>,
  <<"active">> => true
}},
{true, _} = mc_worker_api:update(Conn, Collection, #{<<"name">> => <<"Yankees">>}, Command).
```

For upsert, multi-document updates, or custom write concern, pass the map form:

```erlang
mc_worker_api:update(#{
  connection => Conn,
  collection => Collection,
  selector => #{<<"league">> => <<"American">>},
  doc => #{<<"$set">> => #{<<"conference">> => <<"AL">>}},
  upsert => false,
  multi => true
}).
```

### Deleting Documents

```erlang
%% Delete all matching documents (pass #{} to delete all documents in the collection)
{true, _} = mc_worker_api:delete(Conn, Collection, #{<<"league">> => <<"National">>}),

%% Delete at most one matching document
{true, _} = mc_worker_api:delete_one(Conn, Collection, #{<<"name">> => <<"Yankees">>}).
```

### Creating Indexes

Use `mc_worker_api:ensure_index/3` (sends `createIndexes` under `OP_MSG`):

```erlang
ok = mc_worker_api:ensure_index(Conn, Collection, #{
  <<"key">> => #{<<"name">> => 1},
  <<"name">> => <<"name_1">>,
  <<"unique">> => true
}).
```

### Running Raw Commands

Run any MongoDB database command with `mc_worker_api:command/2` or `mc_worker_api:command/3` (for a specific database):

```erlang
{true, #{<<"ok">> := 1.0}} = mc_worker_api:command(Conn, {<<"ping">>, 1}),
{true, Info} = mc_worker_api:command(<<"admin">>, Conn, {<<"hello">>, 1}).
```

Refer to the [MongoDB Database Commands documentation](https://www.mongodb.com/docs/manual/reference/command/) for available commands.

### Timeouts

- **Worker calls**: Default timeout is `infinity`. Set `mc_worker_call_timeout` in application environment to override.
- **Cursor operations**: Pass an explicit timeout to `mc_cursor:next/2`, `mc_cursor:next_batch/2`, `mc_cursor:take/3`, `mc_cursor:rest/2`, or `mc_cursor:foldl/5`, or configure `{mongodb, [{cursor_timeout, Ms}]}` (default: `infinity`).

## `mongo_api` / `mongoc` — Topology Discovery and Pooling

Use `mongoc` (or the `mongo_api` convenience wrapper) for pooled connections with automatic topology discovery, heartbeat monitoring, and read preference routing.

### Seed Formats

```erlang
%% Single server
SingleSeed = {single, "127.0.0.1:27017"},

%% Replica set
ReplicaSeed = {rs, <<"rs0">>, ["localhost:27018", "localhost:27019", "localhost:27020"]},

%% Sharded cluster (mongos routers)
ShardedSeed = {sharded, ["mongos1:27017", "mongos2:27017"]},

%% Auto-discovered topology
AutoSeed = {unknown, ["localhost:27018", "localhost:27019"]}.
```

### Connecting and Running Operations

```erlang
TopologyOpts = [
  {register, my_mongo_topology},
  {pool_size, 5},
  {max_overflow, 10},
  {overflow_ttl, 1000},
  {overflow_check_period, 1000},
  {localThresholdMS, 200},
  {connectTimeoutMS, 20000},
  {socketTimeoutMS, 100},
  {serverSelectionTimeoutMS, 30000},
  {heartbeatFrequencyMS, 10000},
  {minHeartbeatFrequencyMS, 1000},
  {rp_mode, primary},
  {tags, []}
],
WorkerOpts = [
  {database, <<"test">>},
  {auth_source, <<"admin">>},
  {login, <<"admin">>},
  {password, <<"secret">>}
],

{ok, Topology} = mongoc:connect(ReplicaSeed, TopologyOpts, WorkerOpts),

%% Use mongo_api convenience helpers
{{true, _}, _} = mongo_api:insert(Topology, <<"teams">>, #{<<"name">> => <<"Yankees">>}),
Doc = mongo_api:find_one(Topology, <<"teams">>, #{<<"name">> => <<"Yankees">>}, #{}),

%% Or execute a custom transaction directly against a checked-out worker
Result = mongoc:transaction(Topology, fun(#{pool := Worker}) ->
  mc_worker_api:command(Worker, {<<"ping">>, 1})
end),

ok = mongo_api:disconnect(Topology).
```

Supported `rp_mode` values: `primary`, `primaryPreferred`, `secondary`, `secondaryPreferred`, and `nearest`.

## Local Development & Testing

### Unit Tests & Static Analysis (No MongoDB Required)

```bash
make test-unit   # Runs EUnit and Common Test unit suites (test/unit.spec)
make check       # Runs compile, xref, dialyzer, and Elvis lint
make docs        # Generates HTML documentation with rebar3_ex_doc into _build/ex_doc/
```

### Integration Tests with Docker Compose

Start local MongoDB 8.0 standalone + auth containers (or include the 3-node `rs0` replica set profile):

```bash
make compose-up         # Starts standalone (27017) and auth (27021) MongoDB containers
make test-integration   # Runs Common Test integration suites (test/integration.spec)
```

For replica set testing:

```bash
make compose-up-rs      # Starts standalone, auth, and 3-node rs0 replica set (27018-27020)
make test-integration
make compose-down       # Stops and removes all containers and volumes
```

To test against another MongoDB image, override `MONGO_IMAGE` (for example `MONGO_IMAGE=mongo:7.0 make compose-up`).

## Documentation

- [API Documentation (GitHub Pages)](https://haoxianhan.github.io/mongodb-erlang/)
- [Architecture Overview](doc/architecture.md)
- [Original 2011 Design Note (Archived)](doc/archive/design-2011.md)

## License

Apache License 2.0 — see [LICENSE](LICENSE).
