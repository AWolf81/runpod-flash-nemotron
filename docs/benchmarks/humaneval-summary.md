# HumanEval Benchmark Summary

Curated benchmark rows used for decisions.  
Raw per-run artifacts remain in `docs/benchmarks/humaneval-*.json`.

## Current (harness v2, 2026-12-29)

RunPod Hub image (llama.cpp `b13186`), RTX PRO 6000, `UD-Q4_K_XL`, ctx 131072, 1 slot, temperature 0.

### Nemotron 3.5 Super (template default)

| Timestamp (UTC) | Label | Model | Endpoint ID | Runtime | n | Passed | pass@1 | avg tok/s | avg latency | Failed tasks | JSON |
|---|---|---|---|---|---:|---:|---:|---:|---:|---|---|
| 2026-12-29T21:31:48.981126+00:00 | **hub-n35super-q4kxl-reasoning-off** ★ | `nemotron` | `2biapppietbh72` | p1/ctx131072 | **164** | **158** | **96.3%** | 78.9 | 2.21s | HumanEval/83, HumanEval/129, HumanEval/130, +3 | [humaneval-nemotron-2026-12-29-222538.json](docs/benchmarks/humaneval-nemotron-2026-12-29-222538.json) |
| 2026-12-29T22:05:30.126743+00:00 | **hub-n35super-q4kxl-reasoning-on-full** ★ | `nemotron` | `2biapppietbh72` | p1/ctx131072 | **164** | **161** | **98.2%** | 92.2 | 12.28s | HumanEval/129, HumanEval/132, HumanEval/145 | [humaneval-nemotron-2026-12-29-223149.json](docs/benchmarks/humaneval-nemotron-2026-12-29-223149.json) |

- **Reasoning off** (`max_tokens=1024`, same as 3 Super): 6 failures; see the JSON for which were cut off.
- **Reasoning on** (`max_tokens=8192`): **no wrong answers**: all 3 failures hit the token limit (HumanEval/129 cut off; /132 and /145 runaway reasoning, 22-26k characters, no code).

### Nemotron 3 Super

| Timestamp (UTC) | Label | Model | Endpoint ID | Runtime | n | Passed | pass@1 | avg tok/s | avg latency | Failed tasks | JSON |
|---|---|---|---|---|---:|---:|---:|---:|---:|---|---|
| 2026-12-29T18:18:16.037927+00:00 | **hub-q4kxl-reasoning-off** ★ | `nemotron` | `2biapppietbh72` | p1/ctx131072 | **164** | **155** | **94.5%** | 72.5 | 2.19s | HumanEval/83, HumanEval/91, HumanEval/115, +6 | [humaneval-nemotron-2026-12-29-191212.json](docs/benchmarks/humaneval-nemotron-2026-12-29-191212.json) |
| 2026-12-29T18:27:07.331897+00:00 | hub-q4kxl-reasoning-on | `nemotron` | `2biapppietbh72` | p1/ctx131072 | 40 | 40 | 100.0% | 84.2 | 6.06s | - | [humaneval-nemotron-2026-12-29-192303.json](docs/benchmarks/humaneval-nemotron-2026-12-29-192303.json) |
| 2026-12-29T19:18:41.191231+00:00 | **hub-q4kxl-reasoning-on-full** ★ | `nemotron` | `2biapppietbh72` | p1/ctx131072 | **164** | **159** | **97.0%** | 86.4 | 9.39s | HumanEval/76, HumanEval/116, HumanEval/134, +2 | [humaneval-nemotron-2026-12-29-195257.json](docs/benchmarks/humaneval-nemotron-2026-12-29-195257.json) |

- **Reasoning off** (`max_tokens=1024`): 7 wrong answers, 2 cut off at 1024 tokens (HumanEval/129, /130). The default is now 2048, so a rerun will likely score slightly higher.
- **Reasoning on** (`max_tokens=8192`): 3 wrong answers, 2 runaway reasoning traces (19-25k characters) that hit 8192 tokens without code (HumanEval/76, /145).

### Common notes
- `avg tok/s` here includes network and gateway time per request; llama.cpp's own timing shows ~92 tok/s generation.
- Harness v2 (`scripts/humaneval.py`): sends Nemotron's `enable_thinking` switch, keeps code inside fenced blocks, strips `<think>`, drops the prompt's own `def` when the model rewrites the whole function, and labels empty or cut-off answers separately.

## Earlier (harness v1, 2026-03-29) — not comparable

Flash deployment, `UD-IQ4_XS`. Harness v1 sent no reasoning switch and stopped at 512 tokens, so many answers were empty (reasoning used the whole budget) or cut off; v1 also deleted code inside fenced blocks. These numbers measure the harness more than the model.

| Timestamp (UTC) | Label | Model | Endpoint ID | Runtime | n | Passed | pass@1 | avg tok/s | avg latency | Failed tasks | JSON |
|---|---|---|---|---|---:|---:|---:|---:|---:|---|---|
| 2026-03-29T15:51:44.485234+00:00 | probe-p1-131072 | `nemotron-super-120b-iq4` | `c1fb77ul6l2dw2` | p1/ctx131072 | 1 | 1 | 100.0% | 26.2 | 14.08s | - | [humaneval-nemotron-super-120b-iq4-2026-03-29-175129.json](docs/benchmarks/humaneval-nemotron-super-120b-iq4-2026-03-29-175129.json) |
| 2026-03-29T17:56:14.165076+00:00 | p2-ctx100k-fixed | `nemotron-super-120b-iq4` | `c1fb77ul6l2dw2` | p2/ctx100000 | 20 | 16 | 80.0% | 77.7 | 4.30s | HumanEval/1, HumanEval/3, HumanEval/10, +1 | [humaneval-nemotron-super-120b-iq4-2026-03-29-195447.json](docs/benchmarks/humaneval-nemotron-super-120b-iq4-2026-03-29-195447.json) |
| 2026-03-29T19:44:08.333007+00:00 | p2-ctx100k-n32 | `nemotron-super-120b-iq4` | `c1fb77ul6l2dw2` | p2/ctx100000 | 32 | 28 | 87.5% | 56.4 | 5.50s | HumanEval/1, HumanEval/3, HumanEval/10, +1 | [humaneval-nemotron-super-120b-iq4-2026-03-29-214110.json](docs/benchmarks/humaneval-nemotron-super-120b-iq4-2026-03-29-214110.json) |
| 2026-03-29T18:13:51.070303+00:00 | p2-ctx100k-full | `nemotron-super-120b-iq4` | `c1fb77ul6l2dw2` | p2/ctx100000 | 164 | 95 | 57.9% | 78.9 | 4.93s | HumanEval/1, HumanEval/3, HumanEval/10, +66 | [humaneval-nemotron-super-120b-iq4-2026-03-29-200017.json](docs/benchmarks/humaneval-nemotron-super-120b-iq4-2026-03-29-200017.json) |

Open: `UD-IQ4_XS` with harness v2, to separate the quant's effect from the harness fix.

## Notes

- **Context-window viability check**: `probe-p1-131072` confirms requests run at `p1/ctx131072`.
- For context-limit and long-context degradation tracking, use `scripts/ctx_needle.py` and `docs/benchmarks/ctx-needle-summary.md` instead of HumanEval.
- New runs append a row at the end of this file; move it into the right table.
