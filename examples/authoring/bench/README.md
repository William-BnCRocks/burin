# Signal Bloom paired trials, version 1

Give both arms the same task brief and minimal Zig API instructions. Record
the exact prompts, assistance available to each arm, project revision,
toolchain, model settings, seeds, viewport heights, keyboard inset and
budgets before the run. Use fresh sessions, match settings within pairs and
randomize which arm goes first. Keep the planned pair list so you can detect
an entire pair missing from the log.

Use the same machine checks for each submission. Require a successful build,
the exact poster copy, no JavaScript and an unobstructed, usable action at
widths 320, 768 and 1440 and again at 320 with the keyboard open. Stop on
success or budget exhaustion. Keep failures and timeouts with their costs.

For visual quality, shuffle anonymous renders and hide the arm, source and
metrics. Have reviewers judge hierarchy, readability and fit to the event.
Record judgments and unavailable renders separately, then reveal the mapping.
Human preferences never enter the machine score.

## Input

Use one JSON object per line, in any order. This pair is **synthetic** and
illustrates the format only.

```jsonl
{"version":1,"pair":0,"arm":"baseline","tokens":11,"elapsed_ms":23,"repairs":2,"accepted":false}
{"version":1,"pair":0,"arm":"assisted","tokens":3,"elapsed_ms":7,"repairs":0,"accepted":true}
```

All seven fields are required exactly once. Numbers are unquoted unsigned
decimal integers up to 4294967295, without fractions or exponents.

| Field | Meaning |
| --- | --- |
| `version` | Must be 1. |
| `pair` | Matched trial ID from 0 through 255. |
| `arm` | Exactly one `"baseline"` and one `"assisted"` record per ID. |
| `tokens` | Total input and output tokens across the initial attempt and all repairs. |
| `elapsed_ms` | Wall time in milliseconds from the initial request through the final check or timeout, including repairs. |
| `repairs` | Number of follow-up attempts after the initial submission. |
| `accepted` | JSON boolean indicating that all machine checks passed within budget. |

The limit is 262656 bytes, with at most 512 bytes per line excluding LF.
Blank lines are ignored. Empty data, malformed or extra fields, unsupported
versions, duplicate arms, incomplete pairs and exceeded limits fail before
any summary is written.

## Output

One JSON object has `version` 1 and `pairs` equal to the number of matched
IDs. Each of `baseline` and `assisted` contains the counts `first_pass`
(accepted with zero repairs) and `accepted`, plus sums of `tokens`,
`elapsed_ms` and `repairs`. Divide each by `pairs` for rates or means
including failures. The top-level `first_pass` and `accepted` objects each
split the pairs into four counts, `both`, `baseline_only`, `assisted_only`
and `neither`. Each split sums to `pairs`.
