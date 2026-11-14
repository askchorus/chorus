# AGENTS.md — Chorus (macOS)

Shared engineering & multi-agent collaboration contract for **Codex**, **Claude Code**, **Antigravity**, and human contributors working in this repository.

## 1. Project Snapshot & Hotspot Map

**Chorus** is a native macOS 13+ app (`Swift 5.9`, SwiftUI + AppKit + WebKit, single SPM dependency `Sparkle`) that broadcasts prompts across live web AI sessions (`WKWebView`), direct SSE API panels, and a localhost MCP bridge.

- **`Sources/Chorus/ContentView.swift`** (~2.4k lines, **high collision hotspot**): Hosts both `@MainActor final class WebViewStore` (panel cache, broadcast orchestration, streaming state, session URLs, MCP answer harvesting) and SwiftUI `ContentView`.
- **`Sources/Chorus/WebPanel.swift`** (~2.1k lines, **high collision hotspot**): Hosts `WebPanel`, `PanelContainerView`, `CompletionScriptHandler`, `LinkRoutingDelegate`, `WebViewFactory`, and `enum Broadcaster` (raw JavaScript generators injected into third-party AI web apps).
- **`Sources/Chorus/ChorusApp.swift`**: `AppDelegate`, window/fullscreen/split management, menu bar status item, Sparkle updater, termination hooks.
- **`Sources/Chorus/APIProvider.swift`, `APIChatStore.swift`, `APIPanelView.swift`, `SSEClient.swift`, `KeychainHelper.swift`**: Native API chat panels (OpenAI / Anthropic / Gemini / OpenAI-compatible) and `KeyStore` credential storage.
- **`Sources/Chorus/AgentBridge.swift` & `mcp/server.mjs`**: Local HTTP bridge (`127.0.0.1`) + stdio MCP server (`ask_other_ais`).
- **`Sources/Chorus/Localization.swift` & `Theme.swift`**: Bilingual (`zh` / `en`) string table (`L(...)`) and subsetted `ChorusRound` UI font helpers.
- **`Sources/Chorus/VoteStore.swift`, `ArenaStatsView.swift`, `DiscussSheet.swift`, `SummarySheet.swift`**: Arena voting (Bradley-Terry / Elo), cross-AI discussion, and synthesis sheets.

---

## 2. Non-Obvious Invariants & Mandatory Verification Gates

1. **`Broadcaster` JavaScript Syntax (`Sources/Chorus/WebPanel.swift`)**
   - `Broadcaster` constructs raw JS strings evaluated inside `WKWebView` at runtime; `swift build` **cannot** catch JS syntax or escaping bugs.
   - **Gate**: After *any* edit to `Broadcaster` or JS templates in `WebPanel.swift`, run:
     ```bash
     ./scripts/check-js.sh
     ```
2. **Subsetted Chinese UI Font (`ChorusRound`)**
   - `scripts/fonts/ChorusRound-{Medium,Bold}.ttf` only contain glyphs listed in `scripts/fonts/ChorusRound.chars.txt`.
   - Any CJK (`U+3000..U+9FFF`) or fullwidth (`U+FF00..U+FFEF`) character inside a double-quoted string literal in `Sources/Chorus/*.swift` missing from `ChorusRound.chars.txt` will silently fall back to PingFang mid-word.
   - **Gate**: After adding/changing Chinese strings in `Sources/Chorus/*.swift`, run `./scripts/cross-review.sh --checks-only`. If characters are missing, either rebuild the subset (`python3 scripts/build-ui-font.py`) or Unicode-escape non-UI literals (e.g. `\u{FF3B}`).
3. **Bilingual Copy Accuracy (`Sources/Chorus/Localization.swift`)**
   - Keep `zh` and `en` entries in `Localization.swift` synchronized and faithful to actual runtime behavior (especially around security, storage, billing, and notifications).
4. **Web Panels vs. Paid API Panels Separation**
   - Web panels (`WebViewStore.cache`, user's logged-in browser sessions) and API panels (`APIChatStore`, paid per-token SSE requests) share the grid.
   - Features targeting "all active panels" (broadcast, new chat, streaming indicators, batch cleanup) must explicitly account for both—**except `AgentBridge` (`source: .agent`), which must NEVER silently trigger paid `APIChatStore` API calls**.
5. **Test Suite**
   - Run `swift test` (~85s) after behavioral Swift changes (`InkSnapshotTests` skips 5 visual snapshot tests by default unless regenerating fixtures).

---

## 3. Multi-Agent Workspace Safety Rules

Multiple coding agents often operate on this checkout concurrently or back-to-back. Follow these rules strictly:

- **Inspect before touching**: Always run `git status -sb` and `git diff` before editing or staging files. Never overwrite, revert, or stage another agent's uncommitted changes without asking the user.
- **Stage explicit paths only**: Never run `git add .` or `git add -A` (`releases/old_updates/` may contain untracked `.dmg`/`.delta` binaries). Always `git add <explicit-files>`.
- **No destructive git commands** (`git checkout --`, `git restore`, `git reset --hard`, `git clean`) without explicit user permission.
- **Avoid `.build/` lock fights**: SwiftPM locks `.build/` during `swift build` / `swift test`. If another build is active, wait rather than deleting `.build/`.
- **Dangerous scripts — NEVER run with install/release side effects unless explicitly asked**:
  - `./scripts/build-app.sh -i` or `-r` kills the user's running Chorus app (`pkill -x "Chorus"`), overwrites `/Applications/Chorus.app`, and restarts `Dock`. (Plain `./scripts/build-app.sh` without flags only builds `./build/Chorus.app`.)
  - `./scripts/release.sh` mutates `scripts/Info.plist`, signs via login Keychain, rewrites `releases/appcast.xml`, creates a git commit + force-tag `vX.Y.Z`, and copies artifacts into `../个人网页/public/chorus/`.
- **Dual Git remotes**:
  - `public` → `https://github.com/askchorus/chorus.git` (open-source repo)
  - `origin` → `https://github.com/smieltalker/chorus-mac.git` (personal repo)
  - Never `git push` without confirming the target remote(s) with the user.

---

## 4. Review Guidelines

Use cross-agent verification (`./scripts/cross-review.sh`) after non-trivial changes to `WebPanel.swift`, `ContentView.swift`, `AgentBridge.swift`, `APIChatStore.swift` / `SSEClient.swift` / `KeychainHelper.swift`, persistence (`VoteStore`, session URLs), or build/release scripts. Skip AI review for trivial copy/doc tweaks (`./scripts/cross-review.sh --checks-only` is sufficient).

### Reviewer Rubric (Adversarial, Read-Only, P0/P1 Only)

1. **Read-only guarantee**: Reviewers must NEVER modify files, stage changes, or run destructive commands.
2. **Report ONLY concrete P0 / P1 issues**:
   - **P0 (Blocker)**: Crashes / integer overflow / force-unwrap traps, credential/security leaks, unintended paid API token consumption, session/vote data loss, JS `SyntaxError`, or broken build/tests.
   - **P1 (High)**: `@MainActor` / async race conditions or re-entrancy bugs, stale or cross-contaminated AI responses, broken `WKWebView` identity/host routing, resource leaks, UI promises contradicting code behavior, or regressions in existing callers.
3. **Zero bikeshedding**: Do **not** flag subjective naming, formatting, comment style, hypothetical refactors of untouched legacy code, or speculative abstractions.
4. **Required evidence**: Every finding must cite `File:Line`, a concrete trigger scenario, and the minimal fix.
5. **Max 1 bounce round**: Run at most **one** `fix -> cross-review` loop per task. If the implementing agent disagrees with a reviewer finding, stop and summarize the trade-off for the user rather than over-engineering.
6. **Verdict footer**: End every review with a standalone final line:
   - `VERDICT: PASS` (when zero P0/P1 issues exist)
   - `VERDICT: FAIL` (when one or more P0/P1 issues exist)
