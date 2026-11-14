#!/bin/bash
# Cross-agent verification gate for Chorus.
# Runs fast deterministic Chorus checks first, then invokes an external coding agent
# (Codex by default, or Claude Code) in strict read-only P0/P1 adversarial review mode.
#
# Exit codes:
#   0 — All checks passed and no P0/P1 issues reported
#   1 — Deterministic check failed, invalid arguments, or reviewer CLI error
#   2 — AI reviewer reported VERDICT: FAIL (P0/P1 findings require attention)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

REVIEWER="codex"
SCOPE="uncommitted"
SCOPE_SET=0
COMMIT_SHA=""
BASE_REF=""
CHECKS_ONLY=0
WITH_TESTS=0
MODEL=""

usage() {
    cat <<'EOF'
Usage: ./scripts/cross-review.sh [options]

Options:
  --checks-only         Run deterministic Chorus checks only (JS syntax + UI font + git hygiene)
  --with-tests          Also run `swift test` before AI review
  --reviewer <agent>    External reviewer CLI: codex (default) | claude
  --uncommitted         Review uncommitted working-tree changes (default)
  --commit <sha>        Review changes introduced by a specific commit
  --base <ref>          Review branch changes against <ref> (`git diff <ref>...HEAD`)
  --model <name>        Optional model override passed to codex / claude
  -h, --help            Show this help message

Examples:
  ./scripts/cross-review.sh --checks-only
  ./scripts/cross-review.sh
  ./scripts/cross-review.sh --reviewer claude --commit HEAD
  ./scripts/cross-review.sh --with-tests --base public/main
EOF
}

set_scope() {
    if [ "$SCOPE_SET" -eq 1 ]; then
        echo "ERROR: Specify at most one of --uncommitted, --commit, or --base." >&2
        exit 1
    fi
    SCOPE="$1"
    SCOPE_SET=1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --checks-only)
            CHECKS_ONLY=1
            shift
            ;;
        --with-tests)
            WITH_TESTS=1
            shift
            ;;
        --reviewer)
            [ $# -ge 2 ] || { echo "ERROR: --reviewer requires an argument (codex|claude)" >&2; exit 1; }
            REVIEWER="$2"
            shift 2
            ;;
        --uncommitted)
            set_scope "uncommitted"
            shift
            ;;
        --commit)
            [ $# -ge 2 ] || { echo "ERROR: --commit requires a commit SHA/ref" >&2; exit 1; }
            set_scope "commit"
            COMMIT_SHA="$2"
            shift 2
            ;;
        --base)
            [ $# -ge 2 ] || { echo "ERROR: --base requires a branch/ref" >&2; exit 1; }
            set_scope "base"
            BASE_REF="$2"
            shift 2
            ;;
        --model)
            [ $# -ge 2 ] || { echo "ERROR: --model requires a model name" >&2; exit 1; }
            MODEL="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [ "$REVIEWER" != "codex" ] && [ "$REVIEWER" != "claude" ]; then
    echo "ERROR: Unsupported --reviewer '$REVIEWER' (expected 'codex' or 'claude')." >&2
    exit 1
fi

echo "==> [1/3] Checking Broadcaster JS payloads (scripts/check-js.sh)..."
"$ROOT/scripts/check-js.sh"

echo "==> [2/3] Checking subsetted Chinese UI font coverage (ChorusRound.chars.txt)..."
python3 - "$ROOT" <<'PYEOF'
import glob, os, re, sys

root = sys.argv[1]
chars_file = os.path.join(root, "scripts/fonts/ChorusRound.chars.txt")
have = set(open(chars_file, encoding="utf-8").read().strip())
used = {}
for path in sorted(glob.glob(os.path.join(root, "Sources/Chorus/*.swift"))):
    src = open(path, encoding="utf-8").read()
    for lit in re.findall(r'"((?:[^"\\\n]|\\.)*)"', src):
        for c in lit:
            if "\u3000" <= c <= "\u9fff" or "\uff00" <= c <= "\uffef":
                used.setdefault(c, os.path.basename(path))

missing = sorted(set(used.keys()) - have)
if missing:
    detail = ", ".join(f"{c} ({used[c]})" for c in missing)
    print(f"❌ UI font lacks {len(missing)} character(s): {detail}")
    print("   Fix: run `python3 scripts/build-ui-font.py` or Unicode-escape non-UI characters (e.g. \\u{FF3B}).")
    sys.exit(1)
print("✅ All CJK/fullwidth UI string characters covered by ChorusRound")
PYEOF

echo "==> [3/3] Checking staged git artifact hygiene..."
STAGED_BAD="$(git -c core.quotepath=false diff --cached --name-only | grep -E '^(releases/old_updates/|build/)|(^|/)(\.DS_Store)$|\.(dmg|delta)$' || true)"
if [ -n "$STAGED_BAD" ]; then
    echo "❌ Binary/build artifacts are staged in git index:"
    echo "$STAGED_BAD" | sed 's/^/   - /'
    echo '   Unstage them before committing (git reset HEAD <file>).'
    exit 1
fi
echo "✅ No release binaries or build artifacts staged"

if [ "$WITH_TESTS" -eq 1 ]; then
    echo "==> [+tests] Running swift test..."
    swift test
fi

if [ "$CHECKS_ONLY" -eq 1 ]; then
    echo ""
    echo "✅ Deterministic Chorus checks passed."
    exit 0
fi

# Validate scope & construct diff instructions for the external reviewer.
SCOPE_DESC=""
case "$SCOPE" in
    uncommitted)
        TRACKED_STAT="$(git -c core.quotepath=false diff HEAD --stat)"
        UNTRACKED_SRC="$(git -c core.quotepath=false ls-files --others --exclude-standard | grep -Ev '^(releases/old_updates/|build/)|(^|/)(\.DS_Store)$|\.(dmg|delta)$' || true)"
        if [ -z "$TRACKED_STAT" ] && [ -z "$UNTRACKED_SRC" ]; then
            echo ""
            echo "ℹ️  No uncommitted source changes to review (deterministic checks passed)."
            echo '   Tip: use --commit HEAD or --base public/main to review committed changes.'
            exit 0
        fi
        SCOPE_DESC="Review all uncommitted changes in the working tree:
- Inspect tracked staged + unstaged changes via \`git diff HEAD\`.
- Ignore untracked binary release archives under \`releases/old_updates/\`."
        if [ -n "$UNTRACKED_SRC" ]; then
            UNTRACKED_LIST="$(printf '%s\n' "$UNTRACKED_SRC" | sed 's/^/  - /')"
            SCOPE_DESC="${SCOPE_DESC}
- Also inspect these untracked files:
${UNTRACKED_LIST}"
        fi
        ;;
    commit)
        git rev-parse --verify "${COMMIT_SHA}^{commit}" >/dev/null 2>&1 || {
            echo "ERROR: Commit '$COMMIT_SHA' not found." >&2
            exit 1
        }
        RESOLVED_SHA="$(git rev-parse --short "${COMMIT_SHA}^{commit}")"
        SCOPE_DESC="Review the changes introduced by commit \`${RESOLVED_SHA}\` (\`git show ${COMMIT_SHA}\`)."
        ;;
    base)
        git rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1 || {
            echo "ERROR: Base ref '$BASE_REF' not found." >&2
            exit 1
        }
        BASE_STAT="$(git -c core.quotepath=false diff "${BASE_REF}...HEAD" --stat)"
        if [ -z "$BASE_STAT" ]; then
            echo ""
            echo "ℹ️  No changes between '${BASE_REF}' and HEAD (deterministic checks passed)."
            exit 0
        fi
        SCOPE_DESC="Review all branch changes against \`${BASE_REF}\` (\`git diff ${BASE_REF}...HEAD\`)."
        ;;
esac

PROMPT="$(cat <<EOF
You are performing an adversarial, strictly READ-ONLY cross-agent verification review for Chorus (macOS Swift/WebKit app).
Read \`AGENTS.md\` first for Chorus architecture invariants and the Review Guidelines.

Target Scope:
${SCOPE_DESC}

Instructions:
1. Do NOT modify, create, delete, or stage any files. Do NOT run builds that install or kill Chorus.
2. Inspect both the diff AND surrounding callers/callees in \`Sources/Chorus/\` to catch cross-file regressions.
3. Report ONLY concrete P0 or P1 defects:
   - P0: Crashes / force-unwraps / integer traps, credential/security exposure, unintended paid API billing (e.g. AgentBridge triggering APIChatStore), session/vote data loss, broken JS injection syntax, broken build/tests.
   - P1: @MainActor / async race conditions or re-entrancy bugs, stale or cross-contaminated AI answers, broken WKWebView identity/host lookup, resource leaks, UI text contradicting actual runtime behavior, caller regressions, broken verification gates.
4. Ignore subjective style, naming, formatting, or speculative refactoring of untouched code.
5. For each P0/P1 finding, provide:
   - \`[P0]\` or \`[P1]\` + concise title
   - \`File:Line\`
   - Concrete failure scenario
   - Minimal fix
6. Your VERY LAST LINE must be exact (standalone line, no markdown bold/backticks):
VERDICT: PASS
or
VERDICT: FAIL
EOF
)"

TMP_DIR="$(mktemp -d)"
VERDICT_FILE="$TMP_DIR/verdict.txt"
TRACE_LOG="$TMP_DIR/trace.log"
trap 'rm -rf "$TMP_DIR"' EXIT

echo ""
echo "==> Running read-only cross-review via '${REVIEWER}' (scope: ${SCOPE})..."

if [ "$REVIEWER" = "codex" ]; then
    command -v codex >/dev/null 2>&1 || { echo "ERROR: 'codex' CLI not found in PATH." >&2; exit 1; }
    MODEL_ARGS=()
    if [ -n "$MODEL" ]; then
        MODEL_ARGS=(-m "$MODEL")
    fi
    if ! printf '%s\n' "$PROMPT" | codex exec \
        --sandbox read-only \
        --ephemeral \
        -c 'mcp_servers={}' \
        -o "$VERDICT_FILE" \
        ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} \
        - >"$TRACE_LOG" 2>&1; then
        cat "$TRACE_LOG" >&2
        echo "❌ Codex review execution failed." >&2
        exit 1
    fi
    cat "$VERDICT_FILE"
elif [ "$REVIEWER" = "claude" ]; then
    command -v claude >/dev/null 2>&1 || { echo "ERROR: 'claude' CLI not found in PATH." >&2; exit 1; }
    MODEL_ARGS=()
    if [ -n "$MODEL" ]; then
        MODEL_ARGS=(--model "$MODEL")
    fi
    if ! printf '%s\n' "$PROMPT" | claude -p \
        --no-session-persistence \
        --strict-mcp-config \
        --tools "Read,Grep,Glob,Bash" \
        --allowedTools "Read,Grep,Glob,Bash(git diff*),Bash(git status*),Bash(git log*),Bash(git show*)" \
        --permission-prompts none \
        ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} >"$VERDICT_FILE" 2>"$TRACE_LOG"; then
        cat "$VERDICT_FILE" "$TRACE_LOG" >&2
        echo "❌ Claude review execution failed." >&2
        exit 1
    fi
    cat "$VERDICT_FILE"
fi

LAST_LINE="$(awk 'NF { sub(/\r$/, "", $0); line = $0 } END { gsub(/^[[:space:]]+|[[:space:]]+$/, "", line); print line }' "$VERDICT_FILE")"

echo ""
case "$LAST_LINE" in
    "VERDICT: PASS")
        echo "✅ Cross-review passed (VERDICT: PASS)."
        exit 0
        ;;
    "VERDICT: FAIL")
        echo "❌ Cross-review reported P0/P1 blocker(s) (VERDICT: FAIL)." >&2
        exit 2
        ;;
    *)
        echo "❌ Cross-review output missing valid final verdict line (got: '${LAST_LINE:-<empty>}'). Failing closed." >&2
        exit 1
        ;;
esac
