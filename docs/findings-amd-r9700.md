# Findings — the `hrvl` endpoint (AMD Radeon AI PRO R9700, 32 GB, Vulkan)

Measured December 2026 – January 2027 on the LAN inference box behind the `hrvl` endpoint: an AMD R9700
(RDNA4, gfx1201, 32 GB) driven by llama.cpp's **Vulkan** backend, plus a GTX 1050 that only drives the display.
Everything here was measured on that card, not copied from model cards. The companion file
[`findings.md`](findings.md) covers the RTX 5080 box.

**Outcome:** since 2027-01-01 `hrvl` serves the **Ora-compressed Muse Glimmer 1.5 2.5bpw GGUF** with Meta's
DFlash-2 drafter at **draft length 4**, a **1M-token KV pool shared by 3 slots**. It replaced Qwen4-35B-A3B.

## Summary table

Same three real delegation tasks (past failures replayed through `oc-run.sh --check --review`), run **three at
once** so all slots are busy. Seconds per task; lower is better.

| Setup | inv feature | thumb_yield | parse_turns | Checks | Reviews with a verdict | VRAM (3 × 128K) |
|---|---:|---:|---:|---|---|---:|
| Qwen4-35B-A3B Q4_K_XL (previous default) | 1725 | 2358 | 1860 | 3/3 | 3/3 | 31.7 GB |
| Muse Glimmer 1.5 Q4_K (Meta GGUF), no drafter | 1053 | 1398 | 1542 | 3/3 | 3/3 | 18.8 GB |
| Nemotron-Labs-Cascade-3-30B-A3B Q4_K_M | 1488 | 2586 | 1700 | 3/3 | **1/3** | 26.7 GB |
| Muse Glimmer 1.5 via Meta `muse-inference` (ROCm) | 1731 | 1861 | 1885 | 3/3 | n/a¹ | 21.7 GB |
| Ora Glimmer 3.1bpw GGUF + drafter (n=4) | 969 | 1104 | 1505 | 3/3 | 3/3 | 15.7 GB |
| **Ora Glimmer 2.5bpw GGUF + drafter (n=4)** | **869** | **1044** | **1144** | 3/3 | 3/3 | **13.9 GB** |

¹ Two of the three reviews could not reach the server (a LAN name-resolution outage), so they are not counted.

## 1. Muse Glimmer 1.5 on llama.cpp Vulkan

- Needs llama.cpp **b13489 or newer** (1.5 support landed in #35153). An older build (b12992) cannot load it.
- 30B dense with 13 global-attention layers and 39 sliding-window layers, so the KV cache is small:
  3 × 128K at `q8_0` costs ~3 GB on top of the weights, and a 1M-token pool fits on 32 GB.
- **`enable_thinking: false` is ignored.** Glimmer only honours `reasoning_effort` (`low`, `medium`, `high`, `xhigh`;
  default `xhigh`). Measured on "Is 391 prime?": default 216 output tokens, `enable_thinking: false` **420**,
  `reasoning_effort: low` 67. Consequences and fixes:
  - Tools that cap output small (a 80-token file summary, a 256-token dedup judgement) get only thinking and an
    empty `content`. Send `reasoning_effort: low` **and** add headroom (~+1024) to `max_tokens`.
  - Qwen models answer **HTTP 500** to `reasoning_effort`, so send it only when the served model is Glimmer:
    read `/v1/models` and check the id for `glimmer`.
- Schema-constrained JSON (`response_format` / GBNF) works as usual through llama-server.

## 2. The Vulkan device index is not stable — select the GPU by name

The box had `GGML_VK_VISIBLE_DEVICES=1` because the GTX 1050 enumerated first. On 2027-01-01 an unattended NVIDIA
update replaced the userspace libraries but not the kernel module ("Driver/library version mismatch"). The NVIDIA
Vulkan ICD then failed, the GTX 1050 disappeared from the list, the R9700 became device 0 — and index 1 became
**llvmpipe**. Every server restarted after that ran on the CPU:

- `/health` says ok, but VRAM stays at ~0.5 GB while the process RSS is ~20 GB;
- generation is extremely slow, and DFlash aborts with `pre-allocated tensor … in a buffer (Vulkan0) that cannot
  run the operation (SET_ROWS)`.

Fix: resolve the index from the device name at start-up instead of hard-coding it.

```bash
# vk-index.sh — print the Vulkan index of the LLM card (fallback 0)
BIN=${VK_LIST_BIN:-/path/to/llama-server}
i=$(env -u GGML_VK_VISIBLE_DEVICES "$BIN" --list-devices 2>/dev/null \
    | sed -n 's/^ *Vulkan\([0-9][0-9]*\): AMD Radeon AI PRO R9700.*/\1/p' | head -1)
echo "${i:-0}"
```

In a bash-sourced config: `export GGML_VK_VISIBLE_DEVICES=$("$HOME/local_llm/vk-index.sh")`. In a systemd unit,
wrap `ExecStart` in `/bin/bash -c "GGML_VK_VISIBLE_DEVICES=$$(…/vk-index.sh) exec …"`. After any restart, check
that VRAM grew by the model size.

## 3. DFlash-2 drafter: the draft length decides everything

| Setting (Glimmer Q4_K, one request) | Generation |
|---|---:|
| no drafter | 33.6 tok/s |
| drafter, `--spec-draft-n-max 15` | 29.9 tok/s (acceptance 14–19 %) |
| Ora 3.1bpw, no drafter (under background load) | 13–20 tok/s |
| Ora 3.1bpw, drafter, **`--spec-draft-n-max 4`** (same load) | prose 30.8, **code 43.2, JSON 53.8** tok/s |
| Ora 2.5bpw, drafter, `--spec-draft-n-max 4` (same load) | prose 31.1, **code 44.4, JSON 56.5** tok/s |

A long draft (15) made decoding slower on this card; a short one (4, Ora's recommendation) gave the biggest gain of
anything we tried. Flags: `-md dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf --spec-type draft-dflash
--spec-draft-n-max 4 -ngld 999`. The drafter is the same 1.9 GB file for Meta's and Ora's GGUFs.

## 4. Ora-compressed Glimmer: `ora-vllm` is CUDA-only, the GGUF release is not

- The headline 1.9bpw / 6.6 GB model needs **`ora-vllm`**, a vLLM plugin with EXL3/GGUF *CUDA* kernels, supported
  only on NVIDIA SM80/86/89/90/120/121. It does **not** run on AMD (no ROCm port of its kernels).
- The same vendor ships plain **llama.cpp GGUFs** (`oracomputing/Muse-Glimmer-1.5-30B-Ora-GGUF`): 3.1bpw (10.7 GB,
  "99.5 %" of benchmark accuracy) and 2.5bpw (8.9 GB, "98.9 %"). They load on stock llama.cpp b13537 Vulkan with
  no changes.
- Speed per byte: the files are 1.5–1.8× smaller than Meta's Q4_K, but without a drafter they decode only ~10 %
  faster (llama-bench tg128 under the same load: 2.5bpw 27.7, 3.1bpw 27.2, Q4_K 24.9 tok/s). Their IQ-family
  blocks are expensive to decode on Vulkan, which eats most of the bandwidth saving. The real win is VRAM.
- Quality on our tasks matched or beat every other setup (table above); vendor accuracy numbers are unverified.

### 1M context (Ora 2.5bpw + drafter, 3 slots sharing one pool, `--kv-unified`)

| Context | Prefill | Generation | Needle |
|---|---:|---:|---|
| 90K | 902 tok/s (100 s) | 25 tok/s | found |
| 378K | 577 tok/s (11 min) | 14 tok/s | found |
| 970K | 351 tok/s (46 min) | 20 tok/s | found |

VRAM 19.3 GB idle, 21.4 GB with the pool full (Meta's Q4_K needs 26.3 GB for the same). A follow-up turn after a
cached prefix costs ~1 s, so 1M is for long sessions that accumulate context, not for pasting a repo at once.
`--kv-unified` matters: with one plain 1M slot, every background request (e.g. a memory extractor) would evict
the long session's cache, and re-reading 1M tokens takes ~46 min.

### Production config

```bash
MODEL=".../Muse-Glimmer-1.5-30B-Ora-2.5bpw.gguf"
SERVER_BIN=".../llama.cpp-b13537/build-vulkan/bin/llama-server"
NP=3
CTX=1048576
EXTRA_ARGS="-ngl 999 -fa on -ctk q8_0 -ctv q8_0 --kv-unified --jinja --metrics \
  --mmproj .../mmproj-Muse-Glimmer-1.5-30B-INT4.gguf \
  -md .../dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf --spec-type draft-dflash --spec-draft-n-max 4 -ngld 999"
export GGML_VK_VISIBLE_DEVICES=$("$HOME/local_llm/vk-index.sh")
```

Meta's INT4 `mmproj` works with the Ora GGUF (image input verified). `oc-run.sh` reads the slot size from `/slots`
and sets opencode's context limit to ~1.03M automatically.

## 5. Meta `muse-inference` on ROCm — fast alone, not ready for a shared server

- Installs without root on gfx1201 (listed as "untested GPU code"): a venv with AMD's ROCm 10.0.0 wheels
  (`rocm-sdk-core`, `rocm-sdk-libraries`, `rocm-sdk-device-gfx1201`) and the `+rocm10.0` wheel from GitHub Releases;
  `muse-inference pull glimmer` fetches a 19.8 GB native-INT4 export. Pass `--native-device gpu` so a missing runtime
  fails loudly instead of silently running on the CPU.
- Alone it was the fastest coder: with `--dflash-n-draft 15` a solo task finished in 56 s (inv) and 194 s
  (thumb_yield); the default draft width (7) was *slower* than no drafter (22 vs 31 tok/s).
- On a shared server it needed four workarounds, and three slots at once were slower than llama.cpp:
  1. the model name is checked strictly (anything but `glimmer_1_5` → 404) — a proxy rewrote it;
  2. `response_format` is rejected (400) — the proxy turned the schema into an instruction (8/8 valid JSON);
  3. requests past `--concurrency` are rejected, not queued — the proxy gated upstream requests;
  4. sessions pinned by `x-session-affinity` are never released (`Session capacity exhausted`) — idle-session
     eviction exists in the code but is not exposed on `serve`; a wrapper turned it on.
- With three sessions each at 131K, a 75K-token prompt failed to grow its KV cache (needed 5.8 GB, 3.3 GB free).

## 6. Nemotron-Labs-Cascade-3-30B-A3B — strong coder, unreliable reviewer

- Hybrid Mamba/MoE (3B active) runs on stock llama.cpp Vulkan; `enable_thinking` works like Qwen, so no tooling
  changes were needed. Generation 97–117 tok/s, and the best long-context prefill of all (1M tokens in 22 min).
- But in the `--review` pass 2 of 3 reviews ended with **no verdict**: tool calls were fine, yet the final step
  thought for 60K+ characters and hit the 16,384-token output cap with an empty answer. Disabling thinking for the
  reviewer made it loop on the same `bash` call; a 32K cap still overflowed; `--reasoning-budget 8192` fixed one
  review but not the two complex ones. Kept on disk, not promoted.

## 7. Dory2.0 4B (looped model) — not a replacement here

NVIDIA's looped 4B (shared block run 1–4 times per token) reports SWE-bench Verified 47.1 → 65.5 from one to four
loops, below Qwen3.6-35B-A3B's 69.9, but a very high IFBench (76.0). llama.cpp support is still a fork
(PR #32766) with Metal/CUDA build instructions only, and the loop count is fixed per server. A possible small
memory-extraction model later; not a coding default.

## Takeaways

1. On AMD Vulkan, **the drafter's draft length** mattered more than the quantization: n=4 roughly doubled code and
   JSON decoding, n=15 slowed it down.
2. A smaller quant is not automatically faster on Vulkan — IQ blocks cost compute. Measure; expect VRAM savings first.
3. **Never hard-code a Vulkan device index** on a mixed-GPU box; a driver update can renumber the devices.
4. Models that ignore `enable_thinking` break every caller with a small `max_tokens`. Branch on the served model
   and add output headroom.
5. Judge an agent model on the **review** step too, not only on passing checks.
