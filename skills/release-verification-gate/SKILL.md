---
name: release-verification-gate
description: Comprehensive post-development verification gate (G1-G6) for any software project before declaring a feature, bug fix, or refactor done. Use whenever completing code changes, before reporting delivery or packaging, when asked to verify, audit, or double-check stability, or when the user says "按 G1-G6 交付", "全面验证", "确保零冲突", "verify before shipping", or wants to prevent regressions and missed edge cases.
---
# Release Verification Gate

A unified, project-agnostic verification workflow (G1-G6) that turns code review into binary Pass/Fail gates backed by mandatory runtime evidence. Every gate catches a real failure mode that isolated unit tests and compilation checks routinely miss.

## When to Use

- After implementing any feature, bug fix, or refactor before reporting it complete
- Before packaging, deploying, or handing off builds for manual testing
- When the user asks for a full audit, zero-conflict check, or says "按 G1-G6 交付"
- Whenever prior fixes kept surfacing missed entry points, stale data, or silent bypasses

## Hard Enforcement Rule (Anti-Shortcut)

Never claim "all passed" or "fixed and verified" from compilation checks or hand-crafted unit tests alone. Every applicable seam in the **Mandatory Evidence Matrix** below MUST carry an actual command/test output; if any row lacks concrete evidence, mark that row **`UNVERIFIED`** (never `PASS`) and block declaring the release clean.

Where a project has a build, packaging, or CI script, wire its single seam-verification entrypoint (e.g., `verify:seams` or `scripts/verify_seams.py`) ahead of packaging so failures physically `exit 1` instead of relying on agent discipline alone.

## Steps

### Batch-First Fix Loop

On every verification pass, complete the entire phase scan first to collect all detectable issues before editing. Batch-fix them together, then re-run the full verification pass once (never fix-one -> re-verify -> find-next -> repeat).

### G1: Impact Enumeration & Cross-Feature Interaction (Data Lineage)

Before declaring scope closed, list every read, write, sync, backup, import/export, and UI refresh path touched by the change, not just the file where the symptom appeared.

- Trace upstream inputs (which tables, configs, or APIs this flow reads) and downstream outputs (what it writes or caches).
- For every downstream consumer of modified data, decide and verify the exact behavior: auto-refresh, dirty-flag warning, archive/isolate stale records, or intentionally leave untouched.
- Verify how related features interact together end-to-end (do not treat each small control as an isolated unit that strands downstream steps or creates contradictory states).
- Record any bypassed sibling endpoint or caller that writes the same table or state.

### G2: Single Shared Gate & Design Rationality Check

Ensure every path enforces the same invariants through shared helpers rather than scattered ad-hoc checks, and critically review whether the design itself makes sense.

- **Write protection and consent**: Locks, permissions, and paid/external actions (e.g., web search or destructive overwrites) require explicit enforcement on every write endpoint. Missing or null flags must default to the safe/off state.
- **Snapshots and non-destructive updates (with escape hatches)**: Major overwrites create a rollback point first; upstream changes do not silently rewrite downstream finalized work. However, always pair protections with clear, controllable user actions (edit, delete, clear unlocked items, explicit overwrite-unlocked) so users never hit a dead end when revising upstream work.
- **Design rationality critique**: Do not only check whether a feature works as coded — ask whether the interaction flow actually makes sense for real users (e.g., sticky user choices vs. annoying resets, dead-end blocks, misleading toast messages). Flag questionable designs upfront before shipping.
- **UI state refresh**: Route post-action reloads through one shared state-merge helper so no callback accidentally drops list items, locks, dirty flags, or metadata.
- **Sync, backup, and schema parity**: Verify newly added columns or fields survive serialization, sync, export, and restore intact.

### G3: Offline Serial End-to-End Test (Real Payloads + Real Data Samples)

Test the real user journey sequentially on an isolated temporary database or fixture copy with mocked external services (zero real API cost, never mutating live user data).

- **Real UI payload contract tests (no hand-filled ideal params)**: Extract the exact JSON payload emitted by each real UI button/action (save, clear, delete, overwrite, batch action) and send it verbatim against the isolated backend handler/router. Assert HTTP status and persisted state match intent (e.g., explicit clear buttons do not hit guard rejections like `409`).
- **Read-only legacy/real data parsing coverage**: Run every structured parser or renderer against real existing records (copied read-only, including older formats, non-standard headings, and edge cases). Assert non-empty section coverage, zero silently dropped sections, and zero leaked raw formatting separators.
- **Forward + reverse/re-do flows**: Run both happy path (create -> populate -> downstream) and reverse/re-do flows (modify/regenerate upstream -> replace or clear unlocked downstream -> edit/delete single items -> lock/unlock).
- **Hard invariants & visible errors**: Assert stale/archived records never leak back into active flows, locked items remain untouched, regenerated items clear their own stale flag, returned counts match persisted storage, and errors surface visibly instead of being swallowed or showing misleading "completed" messages.

### G4: External and AI Contract Static Lint

Whenever the change touches LLM prompts, outbound API payloads, or third-party integrations, render the final outbound request offline and inspect it programmatically.

- Check for hard-coded domain examples or bias anchors leaking across unrelated contexts.
- Check for duplicated rule blocks or contradictory instructions/limits (e.g., conflicting counts, lengths, or mandatory vs. optional phrasing).
- Verify dynamic per-request variables stay out of static cached prefixes (such as static system prompts).
- Verify unsupported provider flags degrade gracefully without breaking unrelated parameters, and verify no secrets or tokens leak into logs or responses.

### G5: Cross-Platform, Theme Contrast, Multi-State UI & Build Regression Gates

Run all relevant offline checks across every platform in the repository.

- Run backend syntax/compile checks and full relevant test suites (clearly separating any pre-existing unrelated failures).
- Run frontend typechecks/linting and verify styling rules **including custom CSS variables, semantic/inverted theme tokens, and invalid opacity typos** (e.g., catch dead classes that compute to transparent `rgba(0,0,0,0)`).
- When a headless browser or renderer is available, verify **multi-state views** (not only a single isolated modal): open combined states (e.g., multiple active warnings/banners, hover states, light and dark themes) and confirm legible contrast (`>= 4.5:1` for text) and zero duplicated or clipped bars.
- Run mobile/secondary-client analysis and tests when shared contracts or files change.
- Verify shared configs, schemas, or rule files stay byte-for-byte identical across all targets.
- Remove temporary scripts, scratch copies, and test artifacts before finishing.

### G6: Tiered Transparent Delivery Report (With Mandatory Evidence Matrix)

Never report a task loosely as "all done" or "good to go". Close with exactly four explicit sections **plus** concrete seam evidence:

1. **Automated Gates Passed (with Evidence Matrix)**: Specific commands, test counts, and explicit `PASS` / `UNVERIFIED` rows for:
   - Real UI payload -> backend contract checks (exact button/action + HTTP/DB result)
   - Read-only real/legacy data parsing & coverage checks (exact sample + section/field counts)
   - Real rendered multi-state UI & contrast checks (exact theme/state + computed contrast / transparent-class result)
   - Platform builds, test suites, and shared config checksums
2. **Unverified Layers**: Anything not run in this cycle (e.g., not re-packaged, no live UI clicking, no live LLM or external API calls, subjective quality/taste review).
3. **Known Residual Risks**: Deferred items, partial platform parity, or edge cases intentionally left out.
4. **Live Data and Backup Safety**: Confirmation that live databases/files were untouched (or verified intact with backup and integrity checks after packaging).

If any applicable gate from G1-G5 fails or lacks evidence, mark it explicitly as `UNVERIFIED` or under Known Residual Risks instead of implying full completion.

## Gotchas

- **Local unit tests hide cross-layer bugs**: A green unit test on one endpoint cannot catch a sibling endpoint bypassing a lock, a frontend button omitting a required override flag, a callback dropping a field, or a sync service missing a column. Always run real UI payloads end-to-end in G3.
- **Synthetic fixtures hide parser drift**: Testing parsers only against idealized sample inputs misses real legacy records using different headings or row labels, silently dropping entire sections in production. Always verify against read-only real data samples in G3.
- **Compilation ignores theme token inversion, dead opacity classes, and contrast**: `tsc`, `vite build`, and banning `dark:` will NOT catch inverted CSS palettes, double-opacity typos, or duplicate stacked banners. Always audit computed styles and multi-state layouts in G5.
- **Safeguards without escape hatches become dead ends**: Protections that block overwrites without exposing clear delete/edit/clear/overwrite-unlocked actions trap users when they revise upstream work. Always test reverse/re-do journeys in G3 and critique UX rationality in G2.
- **Prose rules degrade under long tasks; executable gates do not**: Add a single `verify_seams` command per project and wire it into packaging/CI scripts with hard `exit 1` enforcement.
- **Unrendered prompt strings rot silently**: When avoiding live LLM token spend, still render the final `system` and `user` strings offline in G4. Most drift, duplication, and cache-breaking bugs are visible without calling the model.
- **Check live data isolation twice**: Always copy real databases into temp storage for tests and verify checksums or integrity after any packaging step that overwrites output directories.
