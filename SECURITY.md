# Security Policy

## Supported Versions

Burin is under active pre-1.0 development targeting Zig `0.17.1+`. Until the first tagged release is cut (while `build.zig.zon` declares `.version = "0.0.0"`), security fixes are applied directly to `main`. Once release tags are published (bumping `.version` in `build.zig.zon` at each tag), security fixes apply to `main` and the latest tagged `0.x.y` release:

| Version / Branch | Supported |
| :--- | :--- |
| `main` (current development tip) | Yes |
| Latest tagged `0.x.y` release (once tagged in `build.zig.zon`) | Yes |
| Older pre-1.0 commits and superseded `0.x.y` tags | No |

## Transport & Post-Quantum Cryptography Policy

Burin implements no custom cryptography. Its only network surface is the Etch TCP and RFC 6455 WebSocket transport (`src/etch_server.zig`):

- **Plain-TCP loopback enforcement:** `EtchServer.listenTcp` and `EtchClient.connectTcp` are strictly **loopback-only** (`127.0.0.1`..`127.255.255.254`, `::1`, and `::ffff:127.0.0.1`..`::ffff:127.255.255.254`) and refuse any non-loopback address (`0.0.0.0`, `::`, LAN, or public IPs) with `error.NonLoopbackPlaintextRefused` before opening a socket.
- **Post-quantum TLS requirement for non-loopback listeners:** Any non-loopback or remote Etch / WebSocket deployment must terminate TLS 1.3 in front of the listener using `sluice` TLS offering and preferring post-quantum hybrid key exchange **`X25519MLKEM768`** (IANA group `0x11EC`). When exposing a remote-play server, bump the `sluice` pin in `build.zig.zon` to a revision with PQ-tested `X25519MLKEM768` TLS termination.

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
