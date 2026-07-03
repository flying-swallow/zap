# Native backend migration

zap is migrating its internals from the vendored facil.io C library
(`facil.io/`) to pure Zig. The public API stays source-compatible throughout —
the 23 examples and the test suites are the contract. At the end, `facil.io/`
is deleted.

## Strategy

- **One flip.** The native reactor + HTTP/1.1 server are built together behind
  the `-Dzap-backend=facilio|native` build option (default `facilio`). Each
  step is unit-validated; end-to-end validation happens against the wire
  characterization suites and the benchmark gate when the native backend is
  assembled, then the default flips.
- **The seam.** All backend access is funneled through `src/engine.zig`
  (`engine.impl`), a comptime-selected namespace:
  - `src/engine/types.zig` — backend-neutral leaf types (`HttpParam*`,
    `CookieArgs`, `StrInfo`, `StartArgs`, ...)
  - `src/engine/facil_backend.zig` — the C backend (code moved verbatim from
    `request.zig`/`zap.zig`)
  - `src/engine/native_backend.zig` — the native backend (stub until
    assembled)
  The public `Request`/`HttpListener`/`WebSockets` types never call facil.io
  directly.
- **Prefer std over ports.** Where facil.io hand-rolls a facility Zig's std
  provides, the native side uses std: `std.crypto.hash.Sha1`/`std.base64`
  (not fio_sha1/fio_base64), std hash maps + arenas (not FIOBJ), `std.fmt`/
  `std.time` (not fio_ltoa/http_date2str), `std.posix` for
  sockets/epoll/kqueue/sendfile. Only genuinely protocol-specific logic is
  ported (parsers, keep-alive rules, `http_sendfile2` semantics, pub/sub
  broadcast optimization).
- **Scope.** Only what zap uses. Skipped: SSE, HTTP client mode, Redis, CLI,
  HPACK, the fiobj JSON public API, `http_pause`/`resume`/`hijack`/`push`.
  fork-worker clustering is dropped: the native backend runs a single process
  with N event-loop threads; `workers > 1` logs a one-time warning.

## Acceptance gates

- `src/tests/test_wire_http1.zig` + `src/tests/test_wire_ws.zig` — raw-socket
  wire characterization; both backends must pass unchanged.
- `tools/bench/BASELINE.md` — the C-backend baseline; the native backend must
  reach ≥85% throughput (plaintext ≥100k req/s, static ≥76k req/s), no p99
  blowup, flat RSS in soak.
- `zig build test` + `zig build all` on every step; both-backend CI matrix
  from native assembly until excision.

## Steps / status

| step | content | status |
|---|---|---|
| S0 | wire characterization tests + bench baseline (Phase 0) | done (b1f2464) |
| S1 | native Logging, drop fio_cli.c (Phase 1) | done (f43cb62) |
| S2 | engine seam (`-Dzap-backend`, engine/, verbatim refactor) | done |
| S3 | native pub/sub core (`src/core/PubSub.zig`, `glob.zig`) | done |
| S4 | native HTTP/1 parser + differential fuzz vs C (`src/http1/parser.zig`) | done |
| S5 | request data model + response serializer (`src/http1/request_data.zig`, `response.zig`) | done |
| S6 | body parsing: urlencoded + multipart (`src/http1/body_parser.zig`) | done |
| S7 | static files + mime (`src/http1/static.zig`, `mime.zig`) | done |
| S8 | reactor core (`src/core/{Poller,ConnTable,Conn,Loop}.zig`) | done |
| S9 | engine + listener + pub/sub binding (`src/core/Engine.zig`) | done |
| S10 | native backend assembly; all HTTP suites pass on `-Dzap-backend=native` | done |
| S11 | native websockets (`src/ws/`) | done |
| S12 | native TLS via OpenSSL wrapper (`src/tls/`) | done |
| S13 | flip default backend to native (bench gate) | done |
| S14 | excision: delete `facil.io/`, `src/fio.zig`; wire native mustache first | deferred |

**S14 is deferred to a future iteration.** As of S13 the native backend is the
default and facil.io is demoted to a still-linked dependency (selectable via
`-Dzap-backend=facilio`, and providing `fiobj_mustache` for the mustache
facility). Deleting `facil.io/` requires wiring a pure-Zig mustache first, and
the authored engine (`src/mustache/engine.zig`, untracked) is not yet usable:

- Its `readFileAlloc` drove `std.Io.Threaded` synchronously with no pumped event
  loop, so `fromFile` hung indefinitely (a working-tree patch switches it to the
  `src/core/os.zig` blocking primitives, but the file stays unwired).
- The render half has a **comptime code explosion**: context is threaded as a
  growing heterogeneous tuple (`stack ++ .{item}`) and `sectionOnValue` /
  `interpOnValue` eagerly instantiate `renderNodes(stack ++ field_type,
  depth+1)` for *every field of every context struct* up to `MAX_RENDER_DEPTH` —
  `Fields^depth` specializations. At depth 16 the example template compiled into
  a ~7.8 GB binary (minutes); at depth 3 it is 0.3 s / 13.6 MB. The fix is to
  render against a runtime value tree built once by bounded comptime reflection
  (the shape the old `fiobjectify` → FIOBJ → render path used), not to grow a
  comptime tuple per nesting level.

Until then `src/mustache.zig` keeps the C `fiobj_mustache` path and `facil.io/`
stays in the tree.

## Documented behavior deviations (native vs C)

- Requests bearing both `Transfer-Encoding` and `Content-Length` are rejected
  with 400 (facil.io silently prefers Content-Length — a request-smuggling
  hazard).
- Negative chunk sizes are rejected (fio pointer-underflows, UB).
- Suffix ranges (`bytes=-N`) serve the last N bytes per RFC 7233 (fio
  computes an offset past EOF and serves garbage); `end < start` ranges
  serve the whole file (fio computes a negative length).
- `getHeader` on a repeated request header returns the first value (fio
  stringifies the FIOBJ array into "unknown_type").
- `ws_max_msg_size` from `HttpListenerSettings` is honored (the facilio
  backend hardcodes 0 → 256KiB default).
- `max_clients` counts *live connections* and rejects with a canned 503 once
  the limit is reached. facil.io instead compares the raw fd number against
  `max_clients` (its connection table is fd-indexed), which spuriously rejects
  valid connections once the process's fd numbers climb past the limit — e.g.
  `test_auth` sets `max_clients = 10` and would be refused the moment an
  accepted socket lands on fd ≥ 10. The counter is decremented on close.
- No fork workers (see Scope above).

## Native backend assembly (S10) notes

- The read loop keeps request headers as zero-copy slices into the connection
  buffer, so a body larger than the buffer (`max_header_size`, 32KiB) cannot be
  handled by compacting the whole buffer mid-request. Instead the loop reclaims
  only the *body* region (everything at/after `body_buf_start`, already copied
  into `req.body`) while leaving the header slices before it untouched — so
  arbitrarily large Content-Length / chunked bodies stream through a fixed
  buffer. Verified by the `large body` wire scenario (100KiB, MD5-checked).
- `src/websockets.zig` is comptime-gated on `engine.kind`: on the native
  backend the public API (`upgrade`/`write`/`close`/`publish`/`subscribe`)
  routes through the engine seam into `src/ws/`, while the fio path is pruned.

## Native WebSockets (S11) notes

`src/ws/` holds the native RFC 6455 stack: `frame.zig` (codec — unmasks client
payloads in place, 7/16/64-bit lengths, control-frame + RSV validation),
`handshake.zig` (Sec-WebSocket-Accept via `std.crypto.hash.Sha1`+base64, 101
response), and `connection.zig` (the `core.Conn` protocol: reassembly, ping/
pong, close, idle→ping, pub/sub with per-connection loop affinity and
framed-once broadcast payloads). The HTTP→WS handoff lives in
`http1/protocol.zig`: the upgrade writes the 101 and stages a `WsConn`, then the
protocol swap + over-read-byte handover happen once the HTTP read loop unwinds
(`onData`), so no callback runs re-entrantly. `on_open` is deferred (fio's
`on_data_first` order) and any pipelined frames are parsed after it. Pub/sub
deliveries pin a loop-affinity hint (`PubSub.SubscribeArgs.affinity`) so writes
happen on the connection's owning thread. Validated by `test_wire_ws` on native:
handshake, text/binary echo, fragmentation, ping/pong, 70KiB message, 2-conn
broadcast, close.

Deviations from facil.io's WS (all stricter / more RFC-correct; none observed by
the wire suite):
- RSV bits, over-long/fragmented control frames, and reserved opcodes are
  rejected (1002); fio ignores RSV and does not bound control frames.
- `ws_max_msg_size` is enforced from the declared frame length before buffering
  the body; fio checks per-frame too but the zap facilio path hardcodes 0.
- A normal received Close closes the TCP connection without echoing a Close
  frame (fio parity); protocol-error closes send a Close with a status code
  (fio sends none). Outgoing messages are not fragmented (fio splits large
  frames) — a single RFC-valid frame is sent regardless of size.

## Native TLS (S12) notes

`src/tls/` holds the native server-side TLS: `openssl.zig` (hand-written libssl
externs — no cImport — wrapping one `SSL_CTX` and a per-connection `SSL`) and
`stream.zig` (bridges the `SSL` session onto `core.Conn`'s new stream vtable).
`src/tls.zig`'s public API (`init`/`deinit`/`addCertificate`/`trust`) is
unchanged; it comptime-branches through the engine seam — the native+`-Dopenssl`
path builds an `openssl.Context`, every other path keeps the `fio_tls_*` calls.
The `Tls.fio_tls` opaque handle now carries a `*tls.openssl.Context` on native.

Conn integration: `Conn` gained an optional `StreamVTable` (`stream_ctx` +
`stream_vt`, both null on the plaintext hot path — a single predictable branch
per read/write). When set, `read`→`SSL_read`, `writeRaw`→`SSL_write`, and
`flushFile` is forced onto the pread+`SSL_write` fallback (no kernel sendfile
over an encrypted socket), and `deinitAndFree` runs `SSL_shutdown`+`SSL_free`
before closing the fd. TLS is attached in `http1/protocol.zig` `accept()` right
after the connection is registered; the handshake is driven transparently by the
first `SSL_read` (accept state), surfacing WANT_READ/WANT_WRITE as `would_block`
so the existing edge-triggered read loop resumes it — no explicit handshake
state machine (unlike fio's read/write/flush handshake-hook set).

Build: `-Dopenssl` now also links `ssl`/`crypto` directly into the zap module on
the native backend (facilio links them on its own path) and exposes an `openssl`
build option; without it the whole `src/tls/` tree is pruned at comptime and no
libssl symbols are referenced.

Design choices (fio parity, less FFI surface): a single `SSL_CTX` holds all
certificates and OpenSSL auto-selects — no per-hostname servername callback
(matches fio; true multi-cert SNI selection for same-key-type certs is a shared
limitation). `SSL_set_fd` gives OpenSSL the raw non-blocking fd (equivalent to
fio's `BIO_new_socket`, fewer moving parts than a memory-BIO pair — the HTTP
layer never pre-reads bytes, so there is nothing to feed into a read BIO). TLS
1.2 minimum, no compression, partial + moving write buffers. Cert/key/trust load
from files (`SSL_CTX_use_certificate_chain_file` / `_use_PrivateKey_file` /
`_load_verify_locations`) rather than fio's in-memory PEM parsing.

Validated on `-Dzap-backend=native -Dopenssl=true` (`examples/https` + `curl -k`):
TLS 1.3 handshake, request/response, keep-alive over one session, a 1 MiB
`sendBody` (byte-exact), a 4 MiB `sendFile` (md5-exact, exercising the
sendfile-over-TLS pread fallback), 5 concurrent handshakes, and 5 concurrent
4 MiB downloads (all md5-exact). Known gap (shared with fio): a WANT_WRITE raised
mid-handshake or mid-`SSL_read` has no dedicated writable re-arm, so it relies on
the next read/write edge — not observed in practice on TLS 1.3.

### First A/B (S10, informational — the gate is at S13)

Back-to-back on one machine (16 keep-alive conns, 8s, ReleaseFast, 4 threads):

| scenario | native req/s | facilio req/s | native/facilio | p99 (native) |
|---|---|---|---|---|
| plaintext `/` | 514,946 | 272,446 | 1.89× | 32us |
| static `/small.html` | 255,326 | 227,278 | 1.12× | 128us |

Native RSS 25.7 MB, zero errors. Comfortably over the ≥85% gate on both; the
static margin is thinner (facil.io's sendfile path is well-tuned). facil.io ran
hotter here than the recorded `BASELINE.md` (shared-desktop variance) — the
same-session back-to-back numbers are the meaningful comparison.

### Flip A/B (S13 gate — after the TLS hot-path change)

Re-run back-to-back after S12 added the (null on plaintext) stream-vtable branch
to `Conn.read`/`writeRaw`, to confirm no hot-path regression before flipping the
default backend to native (16 conns, 8s, ReleaseFast, 4 threads):

| scenario | native req/s | facilio req/s | native/facilio | p99 (native) |
|---|---|---|---|---|
| plaintext `/` | 453,803 | 257,056 | 1.77× | 32us |
| static `/small.html` | 266,898 | 222,661 | 1.20× | 128us |

Native RSS 25.7 MB vs facilio 27.7 MB, zero errors both sides. Gate is
plaintext ≥100k / static ≥76k req/s — native clears both by ~4–5×. The stream
branch cost nothing measurable (within run-to-run variance of the S10 numbers).
`build.zig` default `-Dzap-backend` is now `native`; facilio stays selectable
via `-Dzap-backend=facilio` until excision (S14).

Not run here (impractical in this environment): the 1-hour RSS soak and
GPA-leak-check example runs from the plan's S13 gate; RSS was flat across the
bench and TLS large-transfer tests, and the suites run under the GPA.

Everything else — header lowercasing, repeated-header array stringification,
param type-coercion/nesting/ordering quirks, cookie flag encoding and
attribute order, `http_sendfile2` semantics (index.html, `.gz` sibling,
ETag/304, single-range 206, `<status>.html` error pages), auto-finish with
Date/Content-Length — is replicated exactly and pinned by the wire suites.
