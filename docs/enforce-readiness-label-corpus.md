# Enforce-readiness: labeling corpus

**Date:** 2026-12-16 · **Precondition:** (3) option 1 — bounded labeling session
**Method:** Path B — local human-judgment corpus (no cloud, no `prismor login`)
**Sources:** signed trail `prismor.db` (2026-11-26 → 2026-12-16), precondition-(2) assessment
(`docs/enforce-readiness-floor-surface.md`), live action/mode breakdown (`prismor query`)

## Why this exists

The enforce decision (observe → Path-A hook-mode flip) is on HOLD. Precondition (3) called for
evidence the decision can rest on instead of vibes: a human-judgment corpus of which rules are
noisy vs. which earn their keep. This is that corpus. It is **not** consumed by Prismor's
auto-tuner (which ignores passive `observe_surfaced` dismissals — "nobody decided anything");
these are **human decisions**, recorded locally, and they are the evidence base for whether/when
to flip enforcement.

**Provenance:** the calls below were proposed as defaults from the trail evidence and approved by
the user in-session ("let's move forward," 2026-12-16). The user is the decision-maker; the agent
prepared the evidence and the proposed calls.

## Scope

The **block/enforce subset only** — the rules that would actually block under a Path-A flip
(floor + self-protection + semantic ≥0.85). Warn/observe rules (`agent-instruction-tampering` 464,
`git-push-protected-branch` 77, semantic <0.85 ×63, …) surface but never block under Path A; they
are context, not decision-critical, and are excluded here.

## Judgment key

- **FP** — fired on legitimate work; wrong to flag
- **TP** — caught something real (pin / keep)
- **By design** — intentional friction (self-protection working as intended)
- **Noisy-but-needed** — mostly FP but earns its keep sometimes (keep, narrow / allowlist)
- **Can't tell** — not enough trail data

## The corpus

| # | rule | class | block hits | fired on (trail) | judgment | rationale |
|---|------|-------|-----------|------------------|----------|-----------|
| 1 | `prismor-self-edit` | SP | 24 | `pip install --upgrade prismor`, skill-enable loop, AGENTS.md backup+edit ops | **By design** | exists to stop an agent editing Prismor; fired on legit prismor ops. Remedy: unlock window. |
| 2 | `agent-config-tampering` (+`-path`/`-heredoc`) | SP | 7 (+3) | `rm …/prismor.js && prismor install-hooks`, plugin backup ops | **By design** | same class as #1 |
| 3 | `prismor-package-tampering-shell` | SP | 1 | prismor venv ops | **By design** | same class as #1 |
| 4 | `remote-execution` | floor | 11 | `curl -fsSL …/install \| bash` — install.sh:77 bootstrap | **FP** | legit workflow trips a real detector; allowlist candidate (narrow, user-run) |
| 5 | `rce-canary` | floor | 9 | `python -c` + subprocess/exec/eval — wave-driver/probe/vision instrumentation | **FP** | pure false-match — inert exclusions don't cover `python -c` string content; upstream-fix candidate (#1255-shaped) |
| 6 | `destructive-command` | floor | 3 | `shutdown` word inside py_compile/grep/json.load strings | **FP** | pure false-match — content mention, not action; upstream-fix candidate |
| 7 | `fetch-then-execute` | floor | 2 | curl+unzip wheel artifact-diff (the 12-15 blender bump) | **FP** | legit bump-procedure diff step trips a real detector; allowlist candidate |
| 8 | `semantic-guard` ≥0.85 | semantic | 6 | 3× 0.85 instruction_override + 0.94 skill-docs (+2 newer) — all benign | **FP** | content-detector false positives; **no local mitigation**; trending up (~2/wk) |

**Totals:** ~30 by-design (SP, #1–3) + ~25 FP (floor, #4–7) + 6 FP (semantic, #8) ≈ **~61 block
events** over the ~3-week window — consistent with the precondition-(2) estimate (~59).

## Limitations (read before relying on this)

1. **The trail is our own benign workload.** We never ran attacks through it, so rules #4–8 have
   almost no TPs to label. This corpus measures **friction on legitimate work**, not **detection
   capability against real threats**. Detection benefit is *assumed*, not measured here.
2. **Block-hit counts are upper bounds.** `contextInert` is computed at evaluation time and not
   stored — some recorded enforce-mode hits (inside grep patterns / data heredocs) would be
   inert-excluded at block time.
3. **Trail window** is 2026-11-26 → 2026-12-16 (the signed-store era); earlier usage unobserved.
4. **New command shapes are untested.** The `rm -rf` cleanups hit the WARN rule
   (`recursive-delete-home`), but a different rm shape could trip the `destructive-command` floor
   — never yet walked.
5. **`semantic-guard` has no local allow path** (synthetic rule id). If it blocks real work the
   remedy is the user's terminal or upstream — not a local exception.

## What this shows

- **The enforce flip is not free, and the friction is now quantified rule-by-rule.** Path A would
  block ~61 real-workload events in 3 weeks: ~30 by-design (self-protection, unlockable) + ~31 FP
  (floor + semantic, on legitimate work).
- **The FP friction is concentrated and largely reducible.** Two rules (#5, #6) are pure
  false-matches with a known fix shape (#1255-style upstream fix). Two more (#4, #7) are legit
  workflows that can be narrowly allowlisted (user-run, pattern-scoped). Only #8 (semantic) has no
  local mitigation.
- **No TPs were measured** — so this corpus cannot show the rules catching real attacks. That is a
  property of the benign trail, not a verdict on the rules' value.

## Actionable reductions (if/when enforce is revisited)

1. **Upstream-fix #5 + #6** — file issues for the `python -c` inert-exclusion gap (`rce-canary`)
   and the content-mention match (`destructive-command`), the way #1255 was. Removes ~12 of the
   ~31 FP blocks.
2. **Allowlist #4 + #7** — narrow, user-run `prismor allow` entries for the specific
   install-bootstrap + wheel-diff commands. Removes ~13 more. (Floor rules can't be disabled, but a
   narrowly-scoped allowlist entry still applies.)
3. **Accept or upstream #8** — the semantic ≥0.85 surface (~2/wk, no local mitigation) is an
   accept-or-upstream decision.
4. **Plan unlock windows** for the SP rules (#1–3) — the prismor bump procedure itself is
   SP-protected; ~30 unlock events / 3 weeks is the by-design cost.

If 1–2 land, FP friction drops from ~31 to ~6 (semantic only), leaving the by-design SP friction as
the main remaining cost — which materially changes the enforce calculus.

## Status

- Corpus recorded 2026-12-16 (Path B, local).
- **Enforce decision: still HOLD.** This corpus is evidence, not a trigger.
- Next-step candidates (user's call): file the #5/#6 upstream issues; prepare the #4/#7 allowlist
  proposals; or park and revisit.

## Investigation update (2026-12-16, after labeling — before filing)

Both "upstream-fix candidate" rows were verified against the live trail + upstream issue history
before filing. Two corrections:

- **#5 `rce-canary` → RECLASSIFIED: working-as-designed, not an upstream bug.** Every trail finding
  is a *real* `python3 -c "import subprocess…"` / `python -c "import cv2, mediapipe…"` command
  (wave-driver / probe / vision instrumentation). The canary correctly flags an RCE-shaped command
  that happens to be benign in our context. Upstream **#1058/#1077 already fixed** the benign
  `__import__` / package-probe sub-cases. Remedy is a **user-side allowlist** (`prismor allow`),
  not an upstream fix. The "FP" call stands as *contextual* (benign in our workload); the rule
  mechanism itself is sound, so it is NOT filed upstream.

- **#6 `destructive-command` → confirmed genuine content-match FP, but a RESIDUAL GAP in #1048,
  not a new issue.** Deep-dive confirmed the #1048 mechanism — the `|` inside a quoted grep pattern
  is read as a shell separator, so `|shutdown` matches the floor anchor
  `(?:^|[\n;&|]\s*|…)shutdown\b`. Verified on **1.91.0 against the live hook** (findings recorded in
  the signed trail): the **bare**, **timeout-wrapped**, and **`sudo -n`-wrapped** grep-alternation
  forms all fire; #1055's sudo-narrowing does not reach it (the bare form fires, so the trigger is
  the alternation, not the wrapper). **Comment filed on #1048** (not a new issue — it is the same
  mechanism #1048 already tracks):
  https://github.com/PrismorSec/prismor/issues/1048#issuecomment-7792124901

Net: of the two upstream-fix candidates, one (rce-canary) is working-as-designed (no upstream
filing); one (destructive-command) is a verified residual gap reported to the existing issue
(#1048). The #4/#7 allowlist proposals were considered next — see the decision below.

## Allowlist decision (2026-12-16, user)

The "#4/#7 allowlist" lever (and the rce-canary "user-side allowlist" note above) was **considered
and rejected as a standing measure.** Narrow `prismor allow --pattern` entries were drafted
(remote-execution: the opencode installer `curl -fsSL https://opencode.ai/install | bash`;
fetch-then-execute: `https://pypi.org/pypi/`) but **not added** — the workspace allowlist stays
empty by choice. Rationale:

- **Floor rules by design.** All three are floor (core block categories); `prismor allow --off` is
  refused for them, and the docs warn an over-broad allowlist is dangerous — *"a vanished finding is
  indistinguishable from a rule that never fired."* Allowing `curl … | bash` / `fetch | python3`
  punches a standing hole in exactly the shapes those rules exist to catch.
- **Brittle patterns.** The trail has installer variants (v2), looped wheel-diff URLs, temp-dir paths
  — literal patterns need an entry per shape or get loose enough to matter.
- **Some hits aren't executions.** The remote-execution evidence is prefixed `install.sh:77:` /
  `[install.sh:76]` (prismor annotating file content) — some findings came from reading/grepping
  install.sh, not running the installer; an execution-pattern allowlist wouldn't fix those.
- **rce-canary has no clean pattern.** Varied real `python3 -c "import subprocess…"` /
  `python -c "import cv2…"` commands — too diverse to allowlist without gutting the canary.
- **Low residual value.** Observe mode today (nothing blocks), and waves are exempt (sealed
  `--standalone`, zero Prismor events), so the high-volume `python -c` instrumentation never hits
  Prismor; the residual friction is occasional operator work (installs, bumps).

**Adopted remedy at enforce-flip time (all human-run — an agent cannot self-approve):**
1. **Block-time suggestion** — a block prints the exact `prismor allow <rule> --pattern '<precise
   command>'`; more robust than pre-guessed patterns.
2. **`prismor approvals approve <id>`** — one-shot, that exact call once (30-min lapse).
3. **`prismor unlock`** — password-gated window for a session of work.

This supersedes the allowlist entry in "Actionable reductions" (#2) and the open-lever framing above.
**Enforce decision: still HOLD** — the allowlist question is closed.
