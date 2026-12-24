# TailClip Wire Protocol Specification (`PROTOCOL.md`)

**Status:** Frozen (Authoritative Contract)  
**Identity:** `TailClip` (`com.mugunth13labs.tailclip` / `com.mugunth13labs.tailclip.full`)  
**Repository:** [`https://github.com/mugunth13labs/TailClip`](https://github.com/mugunth13labs/TailClip)  
**Transport:** Single-port HTTP/1.1 + RFC 6455 WebSocket over Tailscale (WireGuard / MagicDNS)

---

## 1. Network Binding, Ports & Environment Overrides

### 1.1 Default Port & Tailscale Interface Binding
- **Default Port:** `9913`
- **Default Interface Binding:** The macOS server binds strictly to the host's active Tailscale IPv4 address in the CGNAT range `100.64.0.0/10`, i.e.:
  ```text
  (ipv4HostOrder & 0xFFC00000) == 0x64400000
  ```
  - Detected via `getifaddrs` (`AF_INET` interface enumeration) and monitored dynamically via `NWPathMonitor`.
  - If no `100.64.0.0/10` interface is active at startup (and `TAILCLIP_BIND` is unset), the daemon remains alive (serving local `control.sock` and menu bar `"Waiting for Tailscale"`) and automatically binds the TCP listener once a `100.64.0.0/10` interface appears.
  - Reuses the host's existing Tailscale connection directly (no duplicate `tsnet` node, no external device registry file).

### 1.2 Environment Variable Overrides
All runtime paths and network bindings MUST support injection via environment variables for isolated testing and custom deployments:

| Variable | Purpose | Default |
|---|---|---|
| `TAILCLIP_HOME` | Directory for `token` (`0600`), `config.json`, `control.sock` (`0600`), and `daemon.log` | `~/Library/Application Support/tailclip` |
| `TAILCLIP_DOWNLOADS` | Directory for received files and `.tmp-<uuid>` partial staging files | `~/Downloads` |
| `TAILCLIP_BIND` | Explicit IPv4 bind address override (e.g. `127.0.0.1` for isolated loopback testing) | Auto-detected `100.64.0.0/10` Tailscale IPv4 |
| `TAILCLIP_PORT` | TCP listen port (`0` = OS-assigned ephemeral port) | `9913` |

---

## 2. Single-Port HTTP/1.1 + RFC 6455 Demultiplexing

A single TCP listener (`NWListener`) accepts all client connections on `<bind>:<port>` and inspects the initial HTTP/1.1 request line and headers up to the `\r\n\r\n` terminator:

1. **Case-Insensitive Header Parsing:** All HTTP header field names MUST be matched case-insensitively (e.g., `Authorization`, `authorization`, `Upgrade`, `upgrade`, `Content-Length`, `content-length`, `X-Filename`, `x-filename`, `X-Device-Name`, `x-device-name`, `Expect`, `expect`).
2. **Routing Table:**
   - `GET /ws` with `Upgrade: websocket` (and `Connection` containing `Upgrade`, case-insensitive) → **RFC 6455 WebSocket upgrade**
   - `GET /health` → **HTTP/1.1 JSON status**
   - `GET /transfer/<id>` → **HTTP/1.1 streaming download**
   - `POST /clip` → **HTTP/1.1 streaming upload (with optional `Expect: 100-continue`)**
   - Any other method/path → `404 Not Found` (`{"error":"not_found"}`)
3. **Mandatory Framing & Flush on Non-Upgraded Responses:**
   - Every non-upgraded HTTP/1.1 response (`200`, `401`, `404`, `411`, `507`) MUST include explicit:
     - `Content-Length: <exact-byte-length>`
     - `Connection: close`
   - The server MUST wait for the underlying socket write completion callback (`.contentProcessed`) before closing/cancelling the connection so clients (especially OkHttp) reliably receive full error bodies such as `HTTP 507 Insufficient Storage` JSON.

---

## 3. Authentication & Token Storage

### 3.1 Token Format & Storage
- **Token Entropy:** 256-bit cryptographically random secret encoded as **64 lowercase hexadecimal characters** (`^[0-9a-f]{64}$`).
- **macOS Storage:** `<TAILCLIP_HOME>/token` with POSIX file permissions `0600` (inside `TAILCLIP_HOME` created with `0700`).
- **Android Storage:** Encrypted via Android Keystore `Cipher` (`AES/GCM/NoPadding`, alias `tailclip_token_key`) and persisted in Jetpack `DataStore<Preferences>` (`tailclip_config`).

### 3.2 Request Authentication
Every HTTP and WebSocket endpoint (`GET /health`, `GET /ws`, `GET /transfer/<id>`, `POST /clip`) requires authentication via either:
1. Header: `Authorization: Bearer <64-hex-token>` (scheme `Bearer` matched case-insensitively), **or**
2. Query parameter: `?token=<64-hex-token>` (supported on `/ws` upgrade and accepted on HTTP URL parsing).

### 3.3 Verification & Rejection
- Server compares the presented token against the active token using **constant-time byte comparison** (validating length equality without short-circuit timing leaks).
- Missing or invalid credentials MUST return:
  ```http
  HTTP/1.1 401 Unauthorized
  Content-Type: application/json; charset=utf-8
  Content-Length: 24
  Connection: close

  {"error":"unauthorized"}
  ```
  followed by flushing and closing the TCP connection.

---

## 4. Pairing URI (`tailclip://pair`)

QR codes and manual pairing links use the custom URI scheme:

```text
tailclip://pair?host=<magicdns-or-ip>&port=9913&token=<64-hex>&name=<url-encoded-mac-name>
```

### 4.1 Parameters & Encoding Rules
| Query Key | Required | Format & Encoding |
|---|---|---|
| `host` | Yes | MagicDNS hostname (e.g., `macbook-pro.tail1234.ts.net`) or Tailscale IPv4 (`100.x.y.z`), URL-encoded |
| `port` | Optional (default `9913`) | Decimal integer in `1..65535` |
| `token` | Yes | 64-character hex Bearer token (`^[0-9a-fA-F]{64}$`, normalized lowercase) |
| `name` | Optional | Mac display name, UTF-8 percent-encoded (`URLComponents` on Swift, `android.net.Uri` on Android) |

### 4.2 Client Validation Rules
Before accepting a pairing URI, the Android client MUST verify:
1. `scheme == "tailclip"`
2. `host == "pair"` (URI authority)
3. Query parameter `host` is non-empty after decoding
4. Query parameter `port` (if present) parses as integer in `1..65535` (defaults to `9913` if omitted)
5. Query parameter `token` matches 64 hex characters (`[0-9a-fA-F]{64}`)

---

## 5. `GET /health`

Authenticated health probe.

- **Request:** `GET /health HTTP/1.1` with valid Bearer token (`Authorization` header or `?token=`).
- **Response (`200 OK`):**
  ```http
  HTTP/1.1 200 OK
  Content-Type: application/json; charset=utf-8
  Content-Length: <bytes>
  Connection: close

  {"app":"tailclip","host":"MacBook-Pro","paused":false,"clients":1}
  ```
- **JSON Schema:**
  - `app` (`string`): Always `"tailclip"`
  - `host` (`string`): Configured Mac hostname
  - `paused` (`boolean`): Current Mac clipboard-sync pause state
  - `clients` (`integer`): Count of currently connected WebSocket sessions

---

## 6. `GET /ws` (RFC 6455 WebSocket Control & Text Channel)

### 6.1 Handshake
- **Client Upgrade Request Headers:**
  - `Upgrade: websocket`
  - `Connection: Upgrade`
  - `Sec-WebSocket-Key: <base64-16-byte-nonce>`
  - `Sec-WebSocket-Version: 13`
  - Authentication via `Authorization: Bearer <64-hex>` or `?token=<64-hex>`
  - `X-Device-Name: <percent-encoded-utf8-name>`
    - Client UTF-8 percent-encodes non-ASCII or header-unsafe characters so OkHttp header validation never fails.
    - Server percent-decodes `X-Device-Name` and defaults to `"Android"` if missing or blank after trimming.
- **Server Upgrade Response (`101 Switching Protocols`):**
  ```http
  HTTP/1.1 101 Switching Protocols
  Upgrade: websocket
  Connection: Upgrade
  Sec-WebSocket-Accept: <base64(SHA1(Sec-WebSocket-Key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))>
  ```

### 6.2 Frame Opcodes & Keepalive Rules
- **Text Frames (`OPCODE 0x1`):**
  - ALL JSON control messages and plain-text clipboard payloads MUST be sent as **UTF-8 Text Frames (`OPCODE 0x1`, `FIN=1`)**.
  - Client → Server frames MUST be masked per RFC 6455.
  - Server → Client frames MUST be unmasked per RFC 6455.
  - Both sides MUST support 7-bit (`<= 125`), 16-bit (`126`), and 64-bit (`127`) extended payload length encodings.
- **Binary Frames (`OPCODE 0x2`):**
  - Binary WebSocket frames are **not used** by TailClip (all binary payloads transfer over HTTP via `GET /transfer/<id>` and `POST /clip`).
  - If the server receives a binary frame (`OPCODE 0x2`), it MUST reject it by sending a Close frame (`OPCODE 0x8`) with status code **`1003` (Unsupported Data)** and closing the session.
- **Keepalive (`OPCODE 0x9` Ping / `OPCODE 0xA` Pong):**
  - Server sends WebSocket Ping (`OPCODE 0x9`) every **30 seconds** per active session.
  - Client (`OkHttpClient`) configures `pingInterval(30, TimeUnit.SECONDS)`.
  - Both sides MUST reply to incoming Pings (`0x9`) with Pong (`0xA`) echoing the Ping payload.
  - Server closes stale sessions if no Pong or frame activity is observed within **75 seconds**.
- **Close Frames (`OPCODE 0x8`):** Echo close handshake and tear down session cleanly, removing the session from active client tracking.

### 6.3 WebSocket JSON Schemas

#### Android → Mac

1. **`device_info`** (sent immediately after WS connect and after each completed or rejected transfer; `free_bytes` computed via Android `StatFs.availableBytes` on public Downloads/storage volume):
   ```json
   {"type":"device_info","free_bytes":12345678900}
   ```

2. **`transfer_rejected`** (sent when Android preflight fails or a transfer offer is rejected):
   ```json
   {
     "type": "transfer_rejected",
     "id": "<offer-uuid>",
     "reason": "insufficient_space",
     "available_bytes": 1000000,
     "required_bytes": 60000000
   }
   ```

#### Mac → Android

1. **`text`** (instant plain-text clipboard push when UTF-8 byte length `< 262144` bytes / `< 256 KB`; if `>= 262144` bytes, Mac stages it as `clipboard.txt` via a `file` offer):
   ```json
   {"type":"text","text":"hello from mac","sha256":"<64-hex-sha256-of-utf8-text>"}
   ```

2. **`image`** (staged image offer; client fetches bytes via `GET /transfer/<id>`):
   ```json
   {
     "type": "image",
     "id": "<offer-uuid>",
     "filename": "screenshot.png",
     "mime": "image/png",
     "size": 412800
   }
   ```

3. **`file`** (staged file offer; client fetches bytes via `GET /transfer/<id>`):
   ```json
   {
     "type": "file",
     "id": "<offer-uuid>",
     "filename": "report.pdf",
     "mime": "application/pdf",
     "size": 5242880
   }
   ```

---

## 7. `GET /transfer/<id>` (Mac → Android Streaming Download)

### 7.1 Android Storage Preflight
Before opening `GET /transfer/<id>`, Android MUST check available device storage via `StatFs`:
```text
required_bytes = offer.size + 52_428_800   (offer.size + 50 MB headroom)
```
If `StatFs.availableBytes < required_bytes`:
- Android MUST NOT issue `GET /transfer/<id>`.
- Android MUST send `transfer_rejected` over `/ws` with `"id": "<offer-uuid>"`, `"reason": "insufficient_space"`, `"available_bytes"`, and `"required_bytes"`.

### 7.2 HTTP Request & Response Framing
- **Request:** `GET /transfer/<offer-uuid> HTTP/1.1` with valid Bearer auth (`Authorization: Bearer <token>` or `?token=<token>`).
- **Success Response (`200 OK`):**
  ```http
  HTTP/1.1 200 OK
  Content-Type: <mime>
  Content-Length: <exact-byte-size>
  Content-Disposition: attachment; filename="<sanitized-filename>"; filename*=UTF-8''<percent-encoded-utf8>
  Connection: close

  <raw binary bytes streamed in 64 KB chunks>
  ```
  - `Content-Length` is **mandatory** (never omitted; never unframed EOF) so OkHttp knows exact completion boundaries and progress totals without hanging.
  - Payload streams in **64 KB (`65_536` bytes)** chunks, respecting `NWConnection` backpressure, with no arbitrary file-size cap.
- **Not Found / Expired (`404 Not Found`):**
  ```http
  HTTP/1.1 404 Not Found
  Content-Type: application/json; charset=utf-8
  Content-Length: 21
  Connection: close

  {"error":"not_found"}
  ```

### 7.3 Multi-Device `All (N)` Staging Retention Semantics
When the Mac sends an `image` or `file` to `N >= 1` target sessions (`pendingSessionIDs: Set<UUID>`):

1. **Per-Target Offer IDs:** `TransferStaging` mints a **unique per-target `offerID` (UUID string)** for each target session, all referencing the same shared `StagedPayload` and an `activeDownloads: Int` reference counter within a single `StagedBatch` (`batchID: UUID`).
2. **Targeted Dispatch:** Each target WS session receives its own `image` or `file` JSON frame containing its unique `offerID`.
3. **Target Completion Rules:** A `sessionID` is removed from `pendingSessionIDs` when any of the following occurs:
   - Its `GET /transfer/<offerID>` download completes (or aborts/disconnects), OR
   - It sends WS `transfer_rejected` referencing `"id": "<offerID>"`, OR
   - Its WS session disconnects.
4. **Download Pinning Invariant (`activeDownloads`):**
   - Starting `GET /transfer/<offerID>` increments `activeDownloads` by `1`.
   - Finishing, cancelling, or erroring `GET /transfer/<offerID>` decrements `activeDownloads` by `1`.
   - Even if the first device completes in `All (N)` mode or a device's WS session drops mid-HTTP download, the staged payload and any temporary backing file remain pinned while `activeDownloads > 0` or `!pendingSessionIDs.isEmpty`.
5. **Cleanup & 120s Idle TTL:**
   - The staged payload and any temporary backing file (`deleteAfterCompletion == true`) are cleaned up ONLY when:
     - `pendingSessionIDs.isEmpty && activeDownloads == 0`, **OR**
     - The **120-second idle TTL** expires while `activeDownloads == 0`.
6. **Partial Rejection Invariant:**
   - In `All (N)` mode, a `transfer_rejected` from one target removes only that target's `sessionID` and surfaces a per-target warning/error without cancelling active or pending transfers for the remaining targets.

---

## 8. `POST /clip` (Android → Mac Upload)

### 8.1 Request Headers
- `Authorization: Bearer <64-hex-token>` (or `?token=<64-hex-token>`)
- `Content-Type: <mime>` (`text/plain; charset=utf-8`, `image/*`, `application/octet-stream`, or arbitrary MIME)
- `Content-Length: <exact-bytes>` (**required**)
  - Missing or unparseable `Content-Length` returns `411 Length Required`.
  - If an Android `content://` URI does not report a positive `OpenableColumns.SIZE`, the Android client MUST stream the URI to a local cache temp file first to measure exact `Content-Length`, then stream from that temp file and delete it in `finally`.
- `X-Filename: <percent-encoded-utf8-filename>` (optional; client UTF-8 percent-encodes non-ASCII/unsafe chars; server percent-decodes before filename sanitization)
- `X-Device-Name: <percent-encoded-utf8-device-name>` (optional; client UTF-8 percent-encodes; server percent-decodes and defaults to `"Android"`)
- `Expect: 100-continue` (optional; supported by Mac server before accepting large request bodies)

### 8.2 Storage Preflight & `100 Continue` Handshake
Before sending `100 Continue` or buffering/writing body bytes:
1. Mac checks `TAILCLIP_DOWNLOADS` available capacity via `volumeAvailableCapacityForImportantUsageKey` (fallback `volumeAvailableCapacityKey`).
2. Required space:
   ```text
   required_bytes = content_length + 52_428_800   (Content-Length + 50 MB headroom)
   ```
3. If `available_bytes < required_bytes`:
   - Mac MUST NOT send `100 Continue`.
   - Mac immediately sends `HTTP/1.1 507 Insufficient Storage`, flushes, and closes the socket:
     ```http
     HTTP/1.1 507 Insufficient Storage
     Content-Type: application/json; charset=utf-8
     Content-Length: <bytes>
     Connection: close

     {"error":"insufficient_space","available_bytes":<avail>,"required_bytes":<req>}
     ```
4. If space is sufficient and `Expect: 100-continue` is present (case-insensitive):
   - Mac writes `HTTP/1.1 100 Continue\r\n\r\n` before reading the request body.

### 8.3 Streaming, Partial Cleanup & Destination Routing
- Body is streamed in **64 KB (`65_536` bytes)** chunks directly to `<TAILCLIP_DOWNLOADS>/.tmp-<uuid>` (never buffered unboundedly in RAM for arbitrary files).
- **Incomplete / Cancelled Upload:** If the client disconnects before `Content-Length` bytes are received or the transfer is cancelled by the user:
  - Delete `<TAILCLIP_DOWNLOADS>/.tmp-<uuid>` immediately.
  - Close the socket.
  - Do NOT modify the macOS clipboard or place any partial file in `<TAILCLIP_DOWNLOADS>`.
- **Completed Upload (`200 OK`):**
  - Destination handling:
    - `text/plain` (without `X-Filename` and `size <= 1_048_576` bytes): read UTF-8 text, delete `.tmp-<uuid>`, set Mac clipboard text (`InboundClip.text`).
    - `image/*`: read image bytes, delete `.tmp-<uuid>`, set Mac clipboard image (`InboundClip.image`; UI may fall back to saving a file if clipboard image construction fails).
    - All other MIME types / `text/plain` with `X-Filename` / `text/plain > 1_048_576` bytes: atomically move `.tmp-<uuid>` to `<TAILCLIP_DOWNLOADS>/<sanitized-unique-name>` and place its file URL on the Mac clipboard (`InboundClip.file`).
  - Response:
    ```http
    HTTP/1.1 200 OK
    Content-Type: application/json; charset=utf-8
    Content-Length: <bytes>
    Connection: close

    {"status":"ok","bytes":<received_bytes>}
    ```

---

## 9. HTTP Error Response Reference

All error responses include `Content-Type: application/json; charset=utf-8`, exact `Content-Length: <bytes>`, and `Connection: close`.

| HTTP Status | Condition | JSON Body Schema |
|---|---|---|
| `401 Unauthorized` | Missing or invalid Bearer token | `{"error":"unauthorized"}` |
| `404 Not Found` | Unknown route or unknown/expired `/transfer/<id>` | `{"error":"not_found"}` |
| `411 Length Required` | `POST /clip` missing or invalid `Content-Length` | `{"error":"length_required"}` |
| `507 Insufficient Storage` | `POST /clip` preflight `available < Content-Length + 52428800` | `{"error":"insufficient_space","available_bytes":<uint64>,"required_bytes":<uint64>}` |

---

## 10. Local CLI IPC (`control.sock`)

Local CLI (`tailclip`) communicates with the running daemon over a Unix domain stream socket at `<TAILCLIP_HOME>/control.sock` (POSIX mode `0600`).

- **Framing:** Single newline-delimited (`\n`) UTF-8 JSON object per request/response.
- **Request (`ControlRequest`):**
  ```json
  {"command":"status","rotate":false}
  ```
  Supported `command` values: `"status"`, `"pair"`, `"pause"`, `"resume"`, `"toggle"`, `"down"`.  
  `rotate` (`boolean`, optional, default `false`): rotates the 256-bit Bearer token when `command == "pair"`.
- **Response (`ControlResponse`):**
  ```json
  {
    "ok": true,
    "paused": false,
    "host": "MacBook-Pro",
    "bind": "100.64.0.1",
    "port": 9913,
    "pairing_uri": "tailclip://pair?host=100.64.0.1&port=9913&token=...&name=MacBook-Pro",
    "clients": [
      {
        "id": "550e8400-e29b-41d4-a716-446655440000",
        "name": "Pixel 9",
        "free_bytes": 12345678900,
        "connected_at": "2026-12-12T11:00:00Z"
      }
    ],
    "error": null
  }
  ```

---

## 11. Capabilities & File Explorer Protocol (`fs-explorer`, v2)

### 11.1 Backwards-Compatible `device_info` Extension
Android clients MAY include optional `capabilities` and `fs_server` fields in `device_info` WebSocket frames (sent on WS connect and whenever enabled shares or permissions change). Legacy clients omitting these fields remain 100% compatible.

```json
{
  "type": "device_info",
  "free_bytes": 12345678900,
  "capabilities": ["clipboard", "fs-explorer"],
  "fs_server": {
    "host": "100.64.0.42",
    "port": 49152,
    "shares": [
      {"id": "tailclip", "name": "TailClip", "mode": "rw"},
      {"id": "dcim", "name": "DCIM", "mode": "ro"},
      {"id": "documents", "name": "Documents", "mode": "ro"}
    ]
  }
}
```

- `capabilities` (`string[]`, optional): Advertised client capabilities. `"fs-explorer"` is included only when at least one share is enabled and `FileExplorerServer` is listening.
- `fs_server` (`object | null`, optional): Present when `"fs-explorer"` is active; `null` or omitted when disabled.
  - `host` (`string`): Android device's active Tailscale IPv4 address (`100.64.0.0/10`).
  - `port` (`integer`): Ephemeral TCP port bound strictly to `host`.
  - `shares` (`array`): Curated allowlisted roots exposed to macOS Finder:
    - `id` (`string`): Stable URL-safe identifier (`^[a-z0-9_-]+$`, e.g., `"tailclip"`, `"dcim"`, `"documents"`, `"custom_<id>"`).
    - `name` (`string`): Display folder name in Finder's virtual root (e.g., `"TailClip"`, `"DCIM"`).
    - `mode` (`string`): Explicit permission mode: `"ro"` (read-only) or `"rw"` (read-write). **Only `id == "tailclip"` may advertise `"rw"`; all other shares are strictly `"ro"`.**

### 11.2 Android `FileExplorerServer` HTTP/1.1 Endpoints
All endpoints bind strictly to Android's Tailscale IPv4 (`100.64.0.0/10`) and require the **same 256-bit Bearer token** (`Authorization: Bearer <64-hex>`) using constant-time comparison (`401 Unauthorized` on failure).

**Path Containment Invariant:** Every `path`, `from`, and `to` query parameter is a relative POSIX path inside the target share (`""` means share root). Servers MUST reject any path containing `..` segments, leading `/` (absolute paths), `//`, backslashes `\`, NUL bytes, or symlink escapes outside the share root with `400 Bad Request` (`{"error":"invalid_path"}`).

**Permission & Non-Destructive Invariants:**
- Only share `id == "tailclip"` (when enabled as `"rw"`) permits mutating requests. Any mutating request (`PUT /fs/write`, `POST /fs/mkdir`, `DELETE /fs/delete`, `POST /fs/rename`) targeting any other share or a read-only share MUST be rejected with `403 Forbidden` (`{"error":"read_only"}`).
- The hidden trash folder `.tailclip-trash` is omitted from `GET /fs/list` and returns `404 Not Found` (`{"error":"not_found"}`) on direct HTTP access. There is no HTTP endpoint to empty trash; emptying trash is only possible interactively inside the Android app with confirmation.

| Method & Path | Query Params | Response / Semantics |
|---|---|---|
| `GET /fs/shares` | *(none)* | `200 OK` JSON: `{"shares":[{"id":"tailclip","name":"TailClip","mode":"rw"},{"id":"dcim","name":"DCIM","mode":"ro"}]}` |
| `GET /fs/list` | `share`, `path` (default `""`) | `200 OK` JSON: `{"entries":[{"name":"IMG_001.jpg","is_dir":false,"size":2451200,"mtime_ms":1734300000000}]}` (`.tailclip-trash` omitted) |
| `GET /fs/stat` | `share`, `path` | `200 OK` JSON: `{"name":"IMG_001.jpg","is_dir":false,"size":2451200,"mtime_ms":1734300000000}` (`404` if missing or `.tailclip-trash`) |
| `GET /fs/read` | `share`, `path` | Supports `Range: bytes=<start>-<end>` → `206 Partial Content` with `Content-Range: bytes <start>-<end>/<total>`, `Accept-Ranges: bytes`, `Content-Length`. Without `Range` → `200 OK` with exact `Content-Length`. |
| `PUT /fs/write` | `share`, `path` | Creates or overwrites file (or writes at optional `X-Write-Offset: <uint64>` + optional `X-Truncate: true`). When overwriting an existing file, the previous version is backed up to `.tailclip-trash/<timestamp>/...` first. Requires `Content-Length`. Returns `200 OK` `{"ok":true,"size":<bytes>}`. `403` if not writable. |
| `POST /fs/mkdir` | `share`, `path` | Creates directory. Returns `200 OK` `{"ok":true}`. `403` if not writable. |
| `DELETE /fs/delete` | `share`, `path` | **Soft delete:** moves the file or whole directory (no recursive child deletion) into `.tailclip-trash/<timestamp>/...`. Returns `200 OK` `{"ok":true,"trashed_to":".tailclip-trash/<timestamp>/..."}`. `403` if not writable. |
| `POST /fs/rename` | `share`, `from`, `to` | Renames/moves within the same share without clobbering. Returns `200 OK` `{"ok":true}`, `409 Conflict` (`{"error":"already_exists"}`) if destination already exists, or `403` if not writable. |

---

## 12. Local Plugin IPC (`plugins.sock`) & GitHub Registry Schema (v2)

### 12.1 Plugin Directory & Manifest
Installed plugins live under `<TAILCLIP_HOME>/plugins/<plugin-id>/` (POSIX `0700`) with:
- `manifest.json`:
  ```json
  {
    "id": "file-explorer",
    "name": "File Explorer",
    "version": "0.1.0",
    "executable": "tailclip-plugin-fs",
    "capabilities": ["fs-explorer"],
    "menu_actions": [
      {"id": "browse_device", "title": "Browse in Finder", "scope": "per_device"},
      {"id": "unmount_device", "title": "Unmount", "scope": "per_device"},
      {"id": "unmount_all", "title": "Unmount All Devices", "scope": "global"}
    ]
  }
  ```
- `install.json`: Written by `PluginInstaller`, recording `id`, `version`, `channel`, `installed_at`, `asset_url`, and `binary_sha256` (verified before every spawn).

### 12.2 Local Plugin IPC (`<TAILCLIP_HOME>/plugins.sock`, POSIX `0600`)
Bidirectional newline-delimited (`\n`) UTF-8 JSON frames over a Unix domain stream socket. Spawned plugins receive environment variables: `TAILCLIP_PLUGIN_SOCK`, `TAILCLIP_HOME`, `TAILCLIP_TOKEN_PATH`.

- **Plugin → Core:**
  - `{"type":"register","plugin_id":"file-explorer","version":"0.1.0"}`
  - `{"type":"status_update","plugin_id":"file-explorer","device_id":"<uuid>","device_name":"Pixel 9","mounted":true,"mount_path":"/Users/me/TailClip/Pixel 9"}`
  - `{"type":"action_result","request_id":"<uuid>","ok":true,"error":null}`
- **Core → Plugin:**
  - `{"type":"device_connected","device":{"id":"<uuid>","name":"Pixel 9","free_bytes":123456,"capabilities":["clipboard","fs-explorer"],"fs_server":{"host":"100.64.0.42","port":49152,"shares":[...]}}}`
  - `{"type":"device_updated","device":{...}}`
  - `{"type":"device_disconnected","device_id":"<uuid>"}`
  - `{"type":"invoke_action","request_id":"<uuid>","action_id":"browse_device","device_id":"<uuid>"}`
  - `{"type":"shutdown"}`

### 12.3 GitHub-Only Plugin Registry (`plugins-registry.json`)
TailClip installs and updates plugins **exclusively** from `https://github.com/mugunth13labs/TailClip/releases/`:
- `stable` channel: `https://github.com/mugunth13labs/TailClip/releases/latest/download/plugins-registry.json`
- `dev` channel: latest release/pre-release via `https://api.github.com/repos/mugunth13labs/TailClip/releases?per_page=10`
- Every `asset_url` MUST start with `https://github.com/mugunth13labs/TailClip/releases/download/`, redirects MUST stay on GitHub-owned HTTPS hosts, and `sha256` MUST match before extraction.

---

## 13. Photo Explorer Protocol (`photo-explorer`)

### 13.1 Backwards-Compatible `device_info` Extension
When advertising capabilities, Android devices supporting Photo Explorer include `"photo-explorer"` in `capabilities` and populate `photo_server`:
```json
{
  "type": "device_info",
  "free_bytes": 12345678900,
  "capabilities": ["clipboard", "fs-explorer", "photo-explorer"],
  "photo_server": {
    "host": "100.64.0.42",
    "port": 51234,
    "access_mode": "full"
  }
}
```
- `photo_server` (`object | null`, optional): Present when `"photo-explorer"` is active; `null` or omitted when disabled.
  - `host` (`string`): Android device's active Tailscale IPv4 address (`100.64.0.0/10`).
  - `port` (`integer`): Ephemeral TCP port bound strictly to `host`.
  - `access_mode` (`string`, optional): `"full"` or `"partial"`.

### 13.2 Strict Read-Only Invariant
The Photo Explorer HTTP server is **strictly read-only**:
- Only `GET` requests and the read-only batch query `POST /photos/thumbs` are permitted.
- Any mutating HTTP verb (`POST` excluding `/photos/thumbs`, `PUT`, `DELETE`, `PATCH`) MUST be rejected with `405 Method Not Allowed` (`{"error":"method_not_allowed"}`).

### 13.3 Android `PhotoExplorerServer` HTTP/1.1 Endpoints
All endpoints bind strictly to Android's Tailscale IPv4 (`100.64.0.0/10`) and require the **same 256-bit Bearer token** (`Authorization: Bearer <64-hex>`) using constant-time comparison (`401 Unauthorized` on failure).

| Method & Path | Query Params / Body | Response / Semantics |
|---|---|---|
| `GET /photos/albums` | *(none)* | `200 OK` JSON: `{"albums":[{"id":1,"title":"Camera","count":42,"cover_media_id":1001}]}` |
| `GET /photos/index` | `album_id` (optional), `cursor` (optional keyset cursor integer/string), `since_modified_ms` (optional int64), `limit` (optional int, default 200, max 1000) | `200 OK` JSON: `{"items":[{"media_id":1001,"album_id":1,"filename":"IMG_001.jpg","mime_type":"image/jpeg","size":2451200,"width":4000,"height":3000,"date_taken_ms":1734300000000,"modified_ms":1734300000000,"duration_ms":null}],"next_cursor":1042}` |
| `POST /photos/thumbs` | `Content-Type: application/vnd.tailclip.thumbs-v1`<br>Binary request body: sequence of 8-byte big-endian `media_id` int64 values. | `200 OK` with binary response `application/vnd.tailclip.thumbs-v1`: sequence of records: `[media_id: int64 BE][status: uint8 (0=ok, 1=not_found)][jpeg_len: uint32 BE][jpeg_bytes...]`. |
| `GET /photos/thumb` | `media_id` (int64), `size` (optional: `"thumb"` or `"preview"`, default `"thumb"`) | `200 OK` `image/jpeg` with thumbnail bytes (`404` if not found). |
| `GET /photos/media` | `media_id` (int64) | Supports `Range: bytes=<start>-<end>` → `206 Partial Content` with `Content-Range: bytes <start>-<end>/<total>`, `Accept-Ranges: bytes`, `Content-Length`, `image/jpeg` or video MIME type. Without `Range` → `200 OK` full media bytes. |

### 13.4 Plugin Manifest & Disk Cache
- **Plugin Manifest (`manifest.json`):**
  ```json
  {
    "id": "photo-explorer",
    "name": "Photo Explorer",
    "version": "0.1.0",
    "executable": "tailclip-plugin-photos",
    "capabilities": ["photo-explorer"],
    "menu_actions": [
      {"id": "open_photos", "title": "Browse Photos", "scope": "per_device"},
      {"id": "open_window", "title": "Open Photo Explorer", "scope": "global"},
      {"id": "clear_cache", "title": "Clear Photo Cache", "scope": "global"}
    ]
  }
  ```
- **Local Disk Cache:**
  - Directory: `<TAILCLIP_HOME>/cache/photo-explorer` (POSIX `0700`).
  - Cap: 500 MB LRU cache limit.
  - Lifecycle: Wiped on plugin uninstall (`uninstallPlugin(id: "photo-explorer")`) and when the user clicks `"Clear Photo Cache"` in the menu bar.


