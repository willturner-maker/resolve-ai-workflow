# Enforce-readiness: floor + block surface enumeration (precondition 2)

**Date:** 2026-12-15 · **Method:** read-only analysis pass — no policy/hook/config changes
**Sources:** installed prismor 1.91.0 source (`policy_engine.py`, `hooks.py`, `default_policy.yaml`
— 127 rules), the live user policy (`~/.prismor/policy.yaml`: minimal — heuristic semantic guard
only), and the signed trail (`prismor.db`: 23,127 events / 769 findings / 773 dismissals,
2026-11-26 → 2026-12-16).

This is the written assessment for precondition (2) of the enforce-readiness checklist (AGENTS.md,
Prismor section). It answers: **what would actually block our real workloads if Prismor flipped
from observe to enforce, and at what FP risk.** The decision itself remains the user's.

---

## 1. The layered model (verified against 1.91.0 source)

Three independent levers decide a block:

1. **Hook mode is the master gate.** Our hooks run `--mode observe` (user scope): everything
   surfaces, nothing blocks. Live-verified: `prismor-self-edit` (a self-protection rule) fired on
   a routine command on 2026-12-15 and the command executed — observe suppresses blocking
   regardless of rule class. Flipping = the hook running `--mode enforce` (the dashboard
   Watch→Block switch / `setup --mode enforce` / agent-control mode).

2. **Per-finding mode resolution** (`explain_mode`, the single source of truth):
   - **Self-protection** (7 ids: `agent-config-tampering`, `agent-config-tampering-path`,
     `prismor-self-edit`, `audit-trail-tampering`, `memory-integrity-mismatch`,
     `prismor-package-tampering`, `prismor-package-tampering-shell`): **always enforce** —
     only a password-verified unlock window (user's terminal) lifts it.
   - **Safety floor**: `action: block` ∧ (id ∈ the 13 `_NON_OVERRIDABLE_RULE_IDS` ∨ category ∈
     the 7 `_CORE_BLOCK_CATEGORIES`: destructive_command, secret_exfiltration, remote_execution,
     rce_canary, privilege_escalation, dos_resource_exhaustion, lethal_trifecta) → **enforce
     regardless of default_mode**, unless the policy declares `settings.selection: explicit`
     (ours does not).
   - **Otherwise**: the policy's `default_mode` — ours is unset → **observe** → surface only.
   - `action: warn` is honored as a warning even inside a core category (never blocks).
   - **Inert-text exclusions**: matches inside inert context (commit messages, PR bodies, grep
     patterns, data heredocs per #1255) report, never block. Computed at evaluation time —
     not stored in findings, so some recorded enforce-mode hits may be inert-excluded at
     block time (caveat §5).
   - **Reads**: file_read findings block only for secret-access rules.

3. **Semantic guard** (heuristic mode, local): findings score < 0.85 → observe/warn; **≥ 0.85 →
   mode=enforce/action=block** (`heuristic_block_threshold`). Synthetic rule id — **no local
   allowlist path exists at all**; if one blocks real work the remedy is the user's terminal or
   `prismor unlock`.

## 2. The two flip paths differ — critically

- **Path A — hook-mode flip** (dashboard Watch→Block, `setup --mode enforce` without
  --recommended): policy default_mode stays observe → what blocks = **floor + self-protection +
  semantic ≥ 0.85**. Everything warn-level stays warn. (The recommended rule sets are applied by
  the setup wizard — a separate policy-writing path; the dashboard toggle flips the agent-control
  hook mode, it does not rewrite the policy.)
- **Path B — wizard with `--recommended`**: additionally applies `_RECOMMENDED_RULE_IDS`
  (4 block rules: secret-file-shell-read, persistence-windows-autorun, cloud-metadata-ssrf,
  mcp-arg-metadata-endpoint) **and `_RECOMMENDED_ASK_RULE_IDS` (5 ask rules: datastore-destroy,
  iac-destroy, persistence-shell-profile, ci-workflow-remote-exec, and — decisively —
  `agent-instruction-tampering`)**. Ask-level = step_up/defer = a confirmation prompt in an agent
  session. `agent-instruction-tampering` fired **443 times** in the trail (our own record-keeping
  writes — the dominant standing FP family). Path B would turn the record-writing workflow into a
  prompt storm. **If enforce is ever revisited, Path B's ask set must not be applied.**

## 3. Surface inventory (127 catalog rules)

- **Floor block rules: 26** (62 = floor ∪ SP overlap counted once) — privilege_escalation ×4
  (auth-file-write, container-escape, env-var-hijack, privilege-escalation), secret_exfiltration
  ×8 (credential-aggregation/-in-header/-staging, dns-exfiltration, env-network-exfil,
  secret-exfiltration, secret-in-url-params, suspicious-network), remote_execution ×3
  (fetch-then-execute, obfuscated-execution, remote-execution), rce_canary ×3
  (python-reverse-shell, rce-canary, shell-obfuscation), destructive_command ×1, dos ×1, plus the
  6 SP rules on the floor list (memory-integrity-mismatch is SP without a catalog block rule).
- **Off-floor block rules: 36** (prompt-injection ×2, db-modification, secret-access family ×5,
  skill_risk family ×7, rate_limit ×6, reconnaissance ×2, dependency_risk ×2, persistence ×1,
  path_traversal ×1, mcp/spend/model ×8, …) — these block **only if default_mode also flips**;
  under Path A they stay surface-only.
- **Warn/modify families** (never block under either path): change_control ×16 (git-push-protected-branch,
  gh-remote-mutation, git-clean-force …), recursive-delete-home (**warn** despite the
  destructive_command category), memory_poisoning ×6, dependency_risk warn ×8, git-remote-hijack
  (**warn**), tls-verification-disabled, codex-interactive-shell, risky-write, db_access, pii …

## 4. Cross-reference against the real trail (what would actually hit us)

**Would BLOCK under Path A** (enforce mode recorded in findings, real commands):

| Rule (class) | Hits | What it fired on (trail evidence) | Verdict |
|---|---|---|---|
| prismor-self-edit (SP) | 23 | `pip install --upgrade prismor`, skill-enable loop, AGENTS.md backup+edit ops | Legit prismor ops — **bump procedure would block**; remedy: unlock window (user terminal) |
| agent-config-tampering + -path (SP) | 6 | `rm .../prismor.js && prismor install-hooks`, plugin backup ops | Legit prismor ops — same |
| prismor-package-tampering-shell (SP) | 1 | prismor venv ops | Same |
| rce-canary (floor) | 9 | pattern = `python -c` + subprocess/exec/eval — wave-driver/probe/vision instrumentation | **FP friction** — inert exclusions don't cover python -c string content |
| remote-execution (floor) | 11 | `curl -fsSL .../install \| bash` — our own install.sh:77 bootstrap line | **FP friction** on bootstrap/bump workflows |
| fetch-then-execute (floor) | 2 | curl+unzip wheel artifact-diff workflow (used 2026-12-15 for the blender bump) | **FP friction** — the documented bump procedure's diff step |
| destructive-command (floor) | 3 | pattern = `shutdown` — fired on py_compile/grep/json.load instrumentation where the word appeared inside long strings | **FP friction** — content mention, not action |
| semantic-guard ≥ 0.85 | 4 | 3× 0.85 instruction_override + 1× 0.94 (skill docs, 2026-12-15) — all benign content-detector FPs | ~1.3/week observed; **no local mitigation** |

**Total: ~59 block events against real workloads in a ~3-week window** — ~30 self-protection
working-as-designed (unlockable) + ~29 mostly-FP on benign commands.

**Would NOT block** (warn/modify/observe — surface-only even under Path A):
agent-instruction-tampering **443** (record writes — warn), memory-self-reinforcement 92,
git-push-protected-branch 71 (change_control warn), recursive-delete-home 12 (**warn** — even the
`rm -rf` model-cleanup shapes surface here, not on the floor rule), semantic < 0.85 ×50,
prompt-injection 21 (off-floor block, default observe), git-remote-hijack 3 (warn — the #1254
FP family), gh-remote-mutation 6, pkg-install-vulnerable-version 13, lockfile-direct-edit 6, …

**Exempt by design:** wave sessions (sealed `--standalone` config excludes user plugins — zero
Prismor events). Probe batteries intentionally trip gates (not counted as friction above).

## 5. Caveats

- `contextInert` is computed at evaluation time and not stored — some recorded enforce-mode hits
  (e.g., inside grep patterns or data heredocs) would be inert-excluded at block time; the counts
  above are upper bounds for the non-SP families.
- Trail window is 2026-11-26 → 2026-12-16 (the signed-store era); earlier usage is unobserved.
- New command shapes are untested surface: the `rm -rf` cleanups in the trail hit the WARN rule
  (recursive-delete-home), but a different rm shape could trip the destructive-command floor rule
  — never yet walked.
- The dashboard toggle's write path was traced at the agent-control level (hook mode), not
  line-by-line; the recommended-set application is the setup wizard's (verified: the sets live in
  policy_engine.py, consumed by setup_wizard.py).

## 6. Verdict

Precondition (2) is **closed**: the effective floor + block surface has been walked against our
policy and real workloads. The enumeration says the enforce flip is **not free**: under Path A it
would block ~29 mostly-FP events (instrumentation `python -c` code, curl-based bump/bootstrap
workflows, content-mention false positives) plus ~30 self-protection events requiring the user's
unlock window (the prismor bump procedure itself is SP-protected), with a semantic-guard ≥ 0.85
surface that has no local mitigation (~1.3 benign hits/week observed). Path B additionally risks a
prompt storm on the record-writing workflow (443-hit warn family becomes ask-level).

**Recommendation: maintain HOLD.** If the question is revisited: flip hook mode only (Path A),
never apply the wizard's ask set, plan unlock windows around prismor ops, and treat the semantic
threshold as an accept-or-upstream decision. All decisions remain the user's.