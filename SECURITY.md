# Security Policy

## Supported Versions

Burin is under active development targeting Zig `0.17.1+`. Security fixes are applied to the `main` branch and active staging branches:

| Version / Branch | Supported |
| :--- | :--- |
| `main` | Yes |
| `0.1.x` / active `feat/*` staging branches | Yes |
| Older commits | No |

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues, pull requests, or discussions.

Instead, report vulnerabilities privately using **[GitHub Private Vulnerability Reporting](https://github.com/William-BnCRocks/burin/security/advisories/new)**.

When submitting a report, please include:

1. Affected module(s) (for example: `src/protocol.zig`, `src/etch.zig`, `src/ttf.zig`, `src/c_api.zig`, or `hosts/windows/burin_win32.c`).
2. A minimal reproduction (such as a 128-byte Etch wire frame, `.ttf` slice, or Zig unit test).
3. Impact assessment (out-of-bounds memory access, integer overflow, assertion panic on untrusted wire/font input, or resource exhaustion).

## Response Expectations

- **Initial acknowledgment:** within 48 hours.
- **Triage & remediation plan:** within 7 days.
- **Fix & advisory publication:** coordinated with the reporter once a patch and regression test are verified via `zig build audit`.
