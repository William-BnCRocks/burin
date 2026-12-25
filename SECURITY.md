# Security Policy

## Supported Versions

Burin is under active pre-1.0 development targeting Zig `0.17.1+`. Until the first tagged release is cut (while `build.zig.zon` declares `.version = "0.0.0"`), security fixes are applied directly to `main`. Once release tags are published (bumping `.version` in `build.zig.zon` at each tag), security fixes apply to `main` and the latest tagged `0.x.y` release:

| Version / Branch | Supported |
| :--- | :--- |
| `main` (current development tip) | Yes |
| Latest tagged `0.x.y` release (once tagged in `build.zig.zon`) | Yes |
| Older pre-1.0 commits and superseded `0.x.y` tags | No |

## Transport & Post-Quantum Cryptography Policy

Burin ships no cryptography or TLS implementation of its own (`build.zig` compiles `sluice` with the sans-IO `.core` profile importing only `core_io` and `realtime`). Its built-in network surface in `src/etch_server.zig` splits into loopback-enforced socket entry points and caller-managed sans-IO byte/frame processors:

- **Loopback-enforced socket entry points (`error.NonLoopbackPlaintextRefused`):**
  - `EtchServer.listenTcp`, `EtchServer.listenLoopback`, `EtchServer.acceptOne`, and `EtchServer.serveStream`
  - `EtchPumpServer.bindListener`, `EtchPumpServer.bindLoopbackListener`, and `EtchPumpServer.stepPoll`
  - `EtchClient.connectTcp` and `EtchClient.connectLoopback`
  Every socket entry point above validates `EtchServer.isLoopbackAddress` (or `EtchPumpServer.isLoopbackListener`) and refuses any non-loopback address (`0.0.0.0`, `::`, `127.0.0.0`, `127.255.255.255`, LAN/WAN IPs, IPv4-mapped non-loopback, or interface-scoped `::1`) with `error.NonLoopbackPlaintextRefused`.
- **Caller-managed sans-IO processors:** `EtchPumpServer.pump.openConn` / `feedBytes` / `drainBytes`, `EtchWsBridge.handleClientWsFrame` / `drainClientWsFrame`, and `transport.EtchSession` / `EtchHub` operate on caller-supplied byte buffers without owning OS sockets.
- **Post-quantum TLS requirement for non-loopback exposure:** Because Burin does not terminate TLS in-process, any deployment exposing Etch or WebSocket traffic beyond host loopback MUST place an external TLS 1.3 frontend or reverse proxy (such as `sluice` TLS) in front of the loopback listener (or tunnel the sans-IO `EtchWsBridge` / `EtchPumpServer` byte streams over an external TLS 1.3 transport), offering and preferring post-quantum hybrid key exchange **`X25519MLKEM768`** (IANA group `0x11EC`).

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues, pull requests, or discussions.

Instead, report vulnerabilities privately using **[GitHub Private Vulnerability Reporting](https://github.com/William-BnCRocks/burin/security/advisories/new)**.

When submitting a report, please include:

1. Affected module(s) (for example: `src/protocol.zig`, `src/etch.zig`, `src/etch_server.zig`, `src/ttf.zig`, `src/c_api.zig`, or `hosts/windows/burin_win32_host.c`).
2. A minimal reproduction (such as a 128-byte Etch wire frame, `.ttf` slice, or Zig unit test).
3. Impact assessment (out-of-bounds memory access, integer overflow, assertion panic on untrusted wire/font input, or resource exhaustion).

## Response Expectations

- **Initial acknowledgment:** within 48 hours.
- **Triage & remediation plan:** within 7 days.
- **Fix & advisory publication:** coordinated with the reporter once a patch and regression test are verified via `zig build audit`.
