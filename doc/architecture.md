# Architecture

This document describes the architecture of `mongodb-erlang` v4 (Erlang/OTP 27–29, MongoDB 7.0 / 8.0+). For the original June 2011 design note, see [doc/archive/design-2011.md](archive/design-2011.md).

## Supervision Tree

Starting the `mongodb` OTP application (`mongo_app`) starts the top-level supervisor `mc_super_sup` (`one_for_one`), which manages three permanent children:

```text
mongo_app (application)
  └── mc_super_sup (supervisor, one_for_one)
        ├── mongo_id_server (gen_server + public ETS table `mongo_id_server`)
        ├── mc_pool_sup (supervisor, simple_one_for_one)
        │     └── poolboy pools (transient, one per discovered mongoc server)
        │           └── mc_worker (gen_server, started via mc_worker_api:connect/1)
        └── mc_worker_pid_info (gen_server + public ETS table `mc_worker_pid_info_tab`)
```

- **`mongo_app`** (`src/main/mongo_app.erl`): OTP application entry point starting `mc_super_sup:start_link/0`.
- **`mc_super_sup`** (`src/main/mc_super_sup.erl`): Top-level `one_for_one` supervisor (`{1000, 3600}`) supervising `mongo_id_server`, `mc_pool_sup`, and `mc_worker_pid_info`.
- **`mongo_id_server`** (`src/main/mongo_id_server.erl`): Owns the public ETS table `mongo_id_server` (with `read_concurrency` and `write_concurrency`). Generates monotonically increasing 32-bit wire request IDs (`request_id/0`, wrapping at `2147483647`) and BSON `ObjectId` values (`object_id/0`, combining Unix timestamp, hashed hostname + OS PID, and an atomic ETS counter).
- **`mc_worker_pid_info`** (`src/main/mc_worker_pid_info.erl`): Owns the public ETS table `mc_worker_pid_info_tab` (`read_concurrency`) mapping each `mc_worker` PID to its negotiated protocol metadata (`#{protocol_type => op_msg | legacy}`). Runs a periodic 30-minute cleanup timer to remove entries for terminated workers.
- **`mc_pool_sup`** (`src/mongoc/mc_pool_sup.erl`): `simple_one_for_one` supervisor that dynamically spawns `poolboy` worker pools for `mongoc` servers (`{worker_module, {mc_worker_api, connect}}`).

Processes started directly by callers live outside `mc_super_sup` and are linked to their caller (or application supervisor):

- Direct connections (`mc_worker_api:connect/1` or `mc_worker:start_link/1`).
- Topology managers (`mongoc:connect/3` -> `mc_topology`), which spawn per-host `mc_server` processes and linked `mc_monitor` heartbeat processes.
- Active query cursors (`mc_cursor`), linked to and monitoring the process that opened them.

## API Layers

The driver exposes two complementary API layers:

### 1. Direct Connection API (`mc_worker_api`)

`mc_worker_api` (`src/api/mc_worker_api.erl`) operates directly against a single `mc_worker` process (by PID or registered name):

- Connection management: `connect/0,1`, `disconnect/1`, `database/2`, `get_version/1`.
- CRUD and indexing: `insert`, `update`, `delete`, `delete_one`, `delete_limit`, `find`, `find_one`, `count`, `ensure_index`.
- Raw database commands: `command/2,3,4`.

Use `mc_worker_api` for standalone connections, connections through `mongos`, or when managing your own `poolboy` pool.

### 2. Topology-Aware Pooled API (`mongoc` and `mongo_api`)

`mongoc` (`src/api/mongoc.erl`) and `mongo_api` (`src/api/mongo_api.erl`) provide automatic topology discovery, server health monitoring, read-preference server selection, and per-host `poolboy` pooling:

- **`mongoc`**: Entry point for connecting to `single`, `rs` (replica set), `sharded`, or `unknown` (auto-discovered) seed lists (`mongoc:connect/3`), inspecting pool status (`mongoc:status/1`), and executing pooled operations (`mongoc:transaction/2,3,4`, `mongoc:transaction_query/2,3,4`).
- **`mongo_api`**: Convenience wrapper around `mongoc` transactions exposing `connect/4`, `insert/3`, `update/5`, `delete/3`, `find/4,6`, `find_one/4,5`, `count/4`, `ensure_index/3`, `command/3`, and `disconnect/1`.
- **`mc_topology`** (`src/mongoc/mc_topology.erl`) and **`mc_topology_logics`** (`src/mongoc/mc_topology_logics.erl`): Maintain discovered hosts in a per-topology ETS table (`mc_servers`), track smoothed round-trip times (EWMA), classify server types (`rsPrimary`, `rsSecondary`, `rsArbiter`, `rsOther`, `rsGhost`, `mongos`, `standalone`, `unknown`), and transition topology state (`unknown`, `standalone`, `sharded`, `replicaSetNoPrimary`, `replicaSetWithPrimary`) as members join, step down, or fail.
- **`mc_server`** (`src/mongoc/mc_server.erl`): Represents a single MongoDB host; links an `mc_monitor` process and lazily creates a `poolboy` pool under `mc_pool_sup` on first checkout.
- **`mc_monitor`** (`src/mongoc/mc_monitor.erl`): Periodically probes its host with `hello` (or `isMaster` under legacy protocol) at `heartbeatFrequencyMS` (default `10000` ms, retrying after `minHeartbeatFrequencyMS`, default `1000` ms) and reports topology metadata and RTT to `mc_topology`.
- **`mc_selecting_logics`** (`src/mongoc/mc_selecting_logics.erl`): Chooses a candidate server honoring read preference modes (`primary`, `primaryPreferred`, `secondary`, `secondaryPreferred`, `nearest`), replica set `tags`, and the `localThresholdMS` latency window.

## Wire Protocol and BSON

- **`mongo_protocol`** (`src/connection/mongo_protocol.erl`): Encodes and decodes MongoDB wire messages using [`bson-erlang`](https://github.com/comtihon/bson-erlang) (`bson` and `bson_binary`).
  - Supports the modern `OP_MSG` opcode (`2013`, section type `0`), appending `"$db"` to command and write payloads automatically.
  - Retains legacy opcodes (`OP_REPLY` `1`, `OP_UPDATE` `2001`, `OP_INSERT` `2002`, `OP_QUERY` `2004`, `OP_GET_MORE` `2005`, `OP_DELETE` `2006`, `OP_KILL_CURSORS` `2007`) for backwards compatibility with older servers.
  - Decodes server responses into Erlang maps via `bson_binary:get_map/1`.
- **`mc_connection_man`** (`src/connection/mc_connection_man.erl`) and **`mc_worker_logic`** (`src/connection/mc_worker_logic.erl`): Frame outgoing messages with 32-bit little-endian lengths and `mongo_id_server:request_id/0` IDs, dispatch TCP (`gen_tcp`) or TLS (`ssl`) traffic (including DNS SRV seed lookup via `mc_utils:get_srv_seeds/1`), normalize nested Erlang map/tuple command values for MongoDB 6.0+ compatibility, and map incoming `responseTo` IDs back to waiting callers.
- **Protocol Auto-Detection (`use_legacy_protocol`)**:
  - During `mc_worker:init/1`, `mc_worker_pid_info:install_mc_worker_info/4` resolves `use_legacy_protocol` from connection options or the `mongodb` application environment (default: `auto`).
  - With `auto`, the driver opens a short-lived probe socket and sends `{hello, 1}` over `OP_MSG`. A valid `OP_MSG` response records `op_msg` in `mc_worker_pid_info_tab`; otherwise it falls back to `legacy`.
  - Setting `{use_legacy_protocol, false}` skips the probe and forces `OP_MSG` directly (recommended for MongoDB 5.1+, where legacy opcodes were removed); `{use_legacy_protocol, true}` forces legacy opcodes.
  - Call paths query `mc_utils:use_legacy_protocol/1` to choose between `OP_MSG` and legacy framing.

## Authentication

Authentication is implemented in `mc_auth_logic` (`src/connection/mc_auth_logic.erl`) and triggered automatically by `mc_worker_api:connect/1` whenever both `login` and `password` are supplied:

- **Pre-Auth Mode Detection (MongoDB 8.1+ Compatibility)**: MongoDB 8.1+ restricts `buildInfo` before authentication. Instead of querying `buildInfo`, `mc_worker_api:connect/1` probes the server via its internal `auth_mode/1` helper using `hello` (or `isMaster` under legacy protocol) and inspects `maxWireVersion >= 3` to select `modern` (`SCRAM-SHA-1`) vs `legacy` (`MONGODB-CR`). External callers calling `mc_auth_logic:auth/5` directly with a numeric version remain supported.
- **`auth_source` Handling**: Defaults to `<<"admin">>` (atoms are converted to UTF-8 binaries). All authentication commands (`saslStart`, `saslContinue`) are routed to `auth_source` via `mc_connection_man:database_command/3`, ensuring the `OP_MSG` `"$db"` field targets the authentication database rather than the working database.
- **Native OTP `SCRAM-SHA-1`**: Uses OTP's built-in `crypto` primitives with no third-party PBKDF2 dependency:
  - Client nonces via `crypto:strong_rand_bytes/1` (`mc_utils:random_nonce/1`).
  - Salted password derivation via `crypto:pbkdf2_hmac(sha, Password, Salt, Iterations, 20)`.
  - Client proof and server signature verification via `crypto:mac(hmac, sha, Key, Data)` (`mc_utils:hmac/2`) and `crypto:hash(sha, ...)`.

## Cursor and Connection Lifecycle

### `mc_worker` Connection Process

`mc_worker` (`src/connection/mc_worker.erl`) is a `gen_server` (bootstrapped with `proc_lib:start_link/3` and `gen_server:enter_loop/3`) owning one `gen_tcp` or `ssl` socket in `{active, true}` raw binary mode:

- **In-flight multiplexing**: Requests are sent with unique request IDs and stored in `request_storage` (`#{RequestId => ReplyFun}`). Incoming TCP/SSL chunks are accumulated in `buffer`, decoded into complete wire frames by `mc_worker_logic:decode_responses/1`, and dispatched via `gen_server:reply/2`.
- **Pool optimization and hibernation**: Passing `{next_req_fun, Fun}` runs `Fun()` immediately after sending a request (useful for returning a worker to a FIFO `poolboy` pool while responses remain in flight). Packets `>= 64` bytes schedule automatic process hibernation after 1 second (or callers can invoke `mc_worker:hibernate/1`) to release refc binary memory.
- **Graceful TCP/SSL closure**: `mc_worker:disconnect/1` casts `halt` (`{stop, normal, State}`), and `terminate/2` closes the socket inside a guarded `try ... catch`. Remote server disconnects (`tcp_closed` / `ssl_closed`) stop the worker cleanly with `{shutdown, NetR}`, while transport errors (`tcp_error` / `ssl_error`) stop with the socket error reason.

### `mc_cursor` Query Cursor Process

`mc_cursor` (`src/connection/mc_cursor.erl`) is a `gen_server` spawned per non-empty `find` or cursor-returning command:

- **Ownership and monitoring**: Linked to the calling process with `trap_exit` enabled and an `erlang:monitor/2` on the owner so cursor processes terminate automatically if their owner exits.
- **Batching and iteration**: Buffers documents locally and requests subsequent batches on demand via `OP_MSG` `getMore` (or legacy `#getmore{}`). Exposes `next/1,2`, `next_batch/1,2`, `take/2,3`, `rest/1,2`, `foldl/4,5`, `map/3`, and `close/1`. Timeouts default to application env `cursor_timeout` (`infinity` if unset).
- **Cleanup**: Stops normally when `mc_cursor:next/1,2` encounters an exhausted cursor (empty local batch and server cursor ID `0`), when `mc_cursor:close/1` is called, or when the monitored owner exits. Because `mc_cursor:rest/1,2` returns a list and does not automatically terminate the cursor process, callers should always call `mc_cursor:close/1` explicitly (for example in an `after` block). If terminated while the server cursor ID is still non-zero, `terminate/2` sends `killCursors` (via `OP_MSG` or legacy `#killcursor{}`) to release server-side cursor resources.
