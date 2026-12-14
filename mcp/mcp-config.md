# The MCP servers on this workstation

The workstation registers three Resolve servers side by side. They are
complementary — OpenCode routes between them per task, and having all three is
what makes the workflow feel like one operator with hands on every layer of
Resolve. Two optional non-Resolve companions sit at the end: `brave-search` —
the only leg that costs money and leaves the machine — and `mcp-for-blender`,
which drives the headless graphics leg. A last section covers the **LSP layer**:
not MCP, but it lives in the same config file and restores V1-style language
intelligence to OpenCode V2. Around all of it sits a security layer — Prismor
session hooks plus an MCP gateway fronting the one external leg — documented
separately in [`security-layer.md`](security-layer.md).

## 1. `davinci-resolve` — community server (Python)

- Repo: https://github.com/samuelgursky/davinci-resolve-mcp (MIT)
- Install (one-shot): `npx -y davinci-resolve-mcp@latest setup --clients opencode`
  → managed tree under `~/Library/Application Support/davinci-resolve-mcp`
  (own venv; marker file `.davinci-resolve-mcp-managed.json` holds the version).
- Current verified version on this workstation: **5.7.14** (clone tag `00c08cc`, checked out
  2026-12-03; `git describe` in the install dir is the authority — pin tag *and* commit, never
  a version string). The path from the previous entry here (5.3.4, synced 2026-11-18) ran
  through 5.4.3 → 5.5.3 → **5.6.0** (security release: GHSA-3rvw-8897-xq63 —
  setup could lower the safe-mode/confirm/log guards, log paths now confined;
  GHSA-c3m4-m58c-4pc7 — report/plan path confinement, clip-id/scene-name file injection
  refused) → 5.7.0 → 5.7.13 → **5.7.14** (ships our filed #415 fix: `timeline_markers.get_all`
  now states `frame_convention` and flags keys past the timeline end in `out_of_range` with
  `if_absolute_then_frame`; `add` returns `warnings` in dry and live runs — marker frames count
  FROM THE TIMELINE START, one convention, live-validated by us on Resolve 21.2.1 with UI
  screenshots; granular-server marker tools unchanged) (5.7.7 fixed our filed #408 — confirm tokens now bind to the
  timeline they were issued for, cross-timeline redemption refused `TIMELINE_CHANGED`;
  5.7.11 rewrote upstream git history ≥2025-03-27 to strip real source names — old tags
  rehashed, existing clones still bump with `git fetch --tags --force && git checkout -f`;
  5.7.12-13 are frame-capture hygiene — render-format restore guard, page-aware errors;
  Resolve 21.2.1 app note: raw scripting `ProjectManager.DeleteProject` returns False for every
  variant — the "not currently loaded" precondition is unsatisfiable from raw scripting — but
  the MCP wrapper `project_manager.delete {close_current: true}` succeeds, its close step
  satisfies the precondition). Bump procedure and transition evidence live in the benchmarks repo and
  `STACK-LOG.md`. (The 5.3.4-era note — executable delta over 5.3.3 verified by full-tree
  diff, not taken from release notes — stands as history.) The 4.19.x →
  5.x majors got the deliberate path (sync → reconnect both → rerun the
  benchmark suite), never a casual `sync`; the new-series wave records
  (2026-11-17h baseline, 21/21) were measured on 5.3.x.
- Surface: ~36 *compound, action-dispatch* tools (`timeline`, `timeline_item`,
  `render`, `media_pool`, `project_manager`, `fusion_comp`, `markers`, …) plus
  `media_analysis` and `resolve_control`.
- Why it's the workhorse:
  - **Safety rails**: dry-run defaults on destructive edits, confirm-token gates,
    automatic timeline versioning/archiving before mutations, read-back
    verification ("did the API lie?") on every mutation.
  - **`api_truth` knowledge base**: behaviorally-verified quirks of the Resolve
    scripting API per build — e.g. that `SetProperty` returns True but the render
    ignores it under Inspector keyframes. This is institutional memory, queried live.
  - **Guarded renders**: `prepare_render_job` + `verify_output` cross-check the
    actual file (ffprobe) against the job metadata, catching "Complete but empty"
    renders that the API reports as success.

## 2. `davinci-resolve-advanced` — same project, Node side

- Same installer; Node 20+ (`brew install node`).
- Offline/analysis tools that don't need Resolve running: read/write `Project.db`,
  `.drx` grade XML, DRT timelines, Fusion toolsets, conform (FCPXML/EDL/AAF),
  deliverable QC against ffprobe specs.
- Practical benefit: closed-project surgery (DB-level caption writes, speed ramps,
  media relink forensics) and QC of finished renders without touching the live app.

## 3. `DaVinci Resolve` — official Blackmagic ResolveMCP

- Ships **inside Resolve Studio 21.1+** at
  `/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Applications/ResolveMCP`
  — registered with `opencode mcp add --global "DaVinci Resolve" -- <path>`.
- 18 tools versioned with the Resolve app; canonical scripting surface, and the
  one Blackmagic supports as the app evolves.
- Note: external scripting is Studio-only (free edition reaches the in-app bridge).

## Optional companion: `brave-search` — official Brave Search MCP

Not a Resolve server — the research leg. It buys the agent the ability to
fact-check live things no model can know: whether a new Resolve build changed an
API behaviour the scripting docs don't mention, whether an upstream release is
installable yet (tag on GitHub ≠ wheels on PyPI — that gap is real and this repo
depends on both), what a vendor actually shipped in a version. WebFetch reads a
page once you have a URL; this is what finds the URL. Every "verified stack"
claim in the README was checked through a route like it.

> **2026-11-27 update — this route is now gateway-fronted.** On this workstation the
> direct registration below is kept `disabled: true` as the rollback path, and live
> searches go through the **Prismor MCP gateway** (`prismor-brave`): tool names are
> namespaced (`brave-search__brave_web_search`, `brave-search__brave_llm_context`, …),
> every result is scanned locally before the model sees it, and a withheld result
> arrives as a `[Prismor] response withheld:` note — treat it as a blocked lookup and
> report it, don't work around it. Key handling also changed: keys now live in
> **mode-600 files** under the user config dir (gateway references them via
> `BRAVE_API_KEY_FILE`), never inline in an MCP env entry — that supersedes the
> "key goes into the env entry" line below, which stands as history. Full operating
> detail: [`security-layer.md`](security-layer.md).

- Package: `@brave/brave-search-mcp-server` (MIT, by Brave) —
  https://github.com/brave/brave-search-mcp-server — run via npx, pinned like
  everything else here.
- Register (user scope; the key goes into the MCP env entry, not shell history):

  ```bash
  opencode mcp add --global brave-search -e BRAVE_API_KEY='<your-key>' \
    -- npx -y @brave/brave-search-mcp-server@2.2.0
  ```

- **Requirements — the paid part** (prices read from Brave's own pricing page,
  2026-11-07; verify before quoting them onward):
  - Sign up at https://api-dashboard.search.brave.com and subscribe to the
    **Search** plan. A card is required even for free use (Brave calls it
    anti-fraud); billing is **prepaid credits, not a subscription** — nothing is
    charged while you're drawing on the free credit.
  - **$5 per 1,000 requests**, 50 req/s capacity, and every plan carries **$5 of
    free credit applied automatically each month** — about 1,000 queries a month
    at no cost, which is plenty for an agent that searches deliberately rather
    than reflexively. (The old 2,000-queries/month free plan no longer exists.)
  - **Keys are bound to a plan, and Search vs Answers are separate
    subscriptions.** The MCP server calls the raw web/news/image/video endpoints,
    which need a *Search*-plan key. An *Answers*-plan key connects fine and
    answers with **empty** result envelopes. "Server works but every search
    returns nothing" = wrong plan's key. That one cost an afternoon here.
  - If you script against the API directly instead: Brave authenticates with the
    `X-Subscription-Token` header, not `Authorization: Bearer`.
- Privacy: this is the one server where queries leave the machine. Keep client
  names, reel names and footage metadata out of search strings for the same
  reason the pre-commit scan keeps them out of commit messages — describe
  properties, never quote identifiers.

## Optional companion: `mcp-for-blender` — community Blender MCP

- Package: `mcp-for-blender` on PyPI (MIT, by ahujasid; renamed from
  `blender-mcp`) — run via uvx. The MCP half runs on your machine; the acting
  half is an addon inside a running Blender, started from its 3D-viewport
  sidebar.
- Registered (global config, MCP env carries the policy):

  ```jsonc
  "blender": {
    "type": "local",
    "command": ["uvx", "mcp-for-blender@2.6.4"],
    "environment": { "BLENDER_MCP_SAFE_MODE": "1", "BLENDERMCP_NO_UPDATE_CHECK": "1", "DISABLE_TELEMETRY": "true" }
  }
  ```

- **Pin the server, and mean the pin.** Upstream ships roughly weekly, and an
  unpinned `uvx mcp-for-blender` silently swaps the SAFE_MODE policy tables
  under you (a wiped uv/npx cache pulls latest on next start, same thing). The
  server ships an addon updater — `uvx mcp-for-blender@<pinned> update`
  refreshes the addon copy in every `~/Library/Application Support/Blender/<ver>`
  with `.bak` backups and never clobbers locally edited copies. The one combo
  that actually breaks is a pinned server with a drifted addon.
- **Version truth:** the addon's `bl_info["version"]` has been stuck at (2, 0)
  across 2.2.x–2.3.x. The real signals are `ADDON_PROTOCOL_VERSION` in the
  installed addon file vs `EXPECTED_ADDON_PROTOCOL_VERSION` in the server's
  `addon_manager.py` — equal means compatible. `get_addon_status` reports both.
- **What `BLENDER_MCP_SAFE_MODE=1` is:** an AST allowlist validator in the MCP
  server — a script must clear it before bytes reach Blender. The threat model
  is prompt injection from third-party asset descriptions (stock sites' text
  ends up in context). Allowed: `bpy`/`bmesh`/`mathutils` + a pure-Python
  subset, rendering, saving, import/export operators. Blocked: `eval/exec`, the
  dunder ladder, `os`/`sys`/`subprocess`, persistence hooks (`bpy.app.handlers`,
  drivers, `register_class`), external `.blend` loading, `bpy.data.texts`.
  **`import numpy` is deliberately rejected** even though Blender bundles it —
  `numpy.load` of a hostile `.npy` is arbitrary deserialization. Rejections
  come back with the offending line number. Honest limit, stated in the
  package itself: it guards the MCP path only — the addon's socket takes
  unauthenticated `execute_code` from any local process, so keep
  `BLENDER_HOST` on localhost.
- `generate_gaussian_world` (World Labs Marble splats) requires Blender 5.3+.
- The headless side of the graphics workflow (no addon, no MCP — Blender's own
  Python) is the `blender/` directory of this repo.

## Registering / verifying

```bash
opencode mcp list                    # expect the three Resolve names (+ brave-search, + blender if opted in)
# After any update, restart the OpenCode session — MCP servers spawn with it.
```

Gotcha learned the hard way: after an update, the **version field can report the
on-disk version while the connected process still runs old code**. Proof of a real
reconnect is the tool count/shape changing, not the version string.

## Updating

```bash
npx -y davinci-resolve-mcp@latest sync     # refreshes Python + Node servers in place
# then: restart the OpenCode session to respawn BOTH davinci-resolve and davinci-resolve-advanced
```

Ask the server whether it's behind before syncing — no Resolve connection needed, and it
reads the same release feed the installer uses:
`resolve_control(action='mcp_update_status', params={force_check: true})`.

Don't shortcut the sync by upgrading that venv's dependencies by hand. It carries the
server's own pins — at time of writing it runs the `mcp` SDK at 1.30.0 while SDK 2.x is
current upstream, alongside its torch/transformers stack — and a blanket `pip install -U`
in there is the fastest way to break a server that was working. If the sync path fails,
fix the sync.

## Permissions

The community server deliberately defaults destructive actions to dry-run and
gates the rest behind confirm tokens, so auto-approving its tools is reasonable.
`~/.config/opencode/opencode.json` (V2 policy entries — install.sh merges these in):

```jsonc
{
  "permissions": [
    { "action": "davinci-resolve*", "resource": "*", "effect": "allow" },
    { "action": "DaVinci Resolve*", "resource": "*", "effect": "allow" }
  ]
}
```

Adjust to taste; keeping plan/dry-run calls visible before executing mutations is
the practice that keeps an autonomous session trustworthy.
