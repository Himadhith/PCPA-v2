#!/usr/bin/env bash
# ============================================================
#  bob-autocommit  — Full Git automation powered by Bob AI
#  Pipeline: detect changes → stage → commit → push → PR
# ============================================================
set -euo pipefail

# ── Colours ─────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${BLUE}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; exit 1; }
step()    { echo -e "\n${BOLD}${CYAN}▶ $*${RESET}"; }

# ── Load user config ─────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/.bob-autocommit.config"

# Defaults (overridden by config file)
BASE_BRANCH="main"
REMOTE="origin"
PR_DRAFT="false"
COMMIT_STYLE="conventional"   # conventional | simple | detailed
AUTO_STAGE="true"             # stage all unstaged tracked+untracked files
PUSH_AFTER_COMMIT="true"
OPEN_PR="true"
DRY_RUN="false"

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
  info "Loaded config from $CONFIG_FILE"
fi

# ── CLI argument overrides ───────────────────────────────────
for arg in "$@"; do
  case "$arg" in
    --dry-run)        DRY_RUN="true"   ;;
    --no-pr)          OPEN_PR="false"  ;;
    --no-push)        PUSH_AFTER_COMMIT="false"; OPEN_PR="false" ;;
    --draft)          PR_DRAFT="true"  ;;
    --base=*)         BASE_BRANCH="${arg#--base=}" ;;
    --remote=*)       REMOTE="${arg#--remote=}" ;;
    --style=*)        COMMIT_STYLE="${arg#--style=}" ;;
    --help|-h)
      echo -e "${BOLD}Usage:${RESET} bob-autocommit [options]"
      echo ""
      echo "Options:"
      echo "  --dry-run          Show what would happen without making changes"
      echo "  --no-pr            Commit and push only, skip PR creation"
      echo "  --no-push          Commit only, skip push and PR"
      echo "  --draft            Open PR as draft"
      echo "  --base=BRANCH      Base branch for the PR (default: main)"
      echo "  --remote=NAME      Git remote name (default: origin)"
      echo "  --style=STYLE      Commit style: conventional | simple | detailed"
      echo "  --help             Show this help message"
      exit 0
      ;;
    *) warn "Unknown argument: $arg (ignored)" ;;
  esac
done

# ── Preflight checks ─────────────────────────────────────────
step "Preflight checks"

command -v git  >/dev/null 2>&1 || error "git is not installed"
command -v curl >/dev/null 2>&1 || error "curl is not installed"
command -v jq   >/dev/null 2>&1 || error "jq is not installed (brew install jq)"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || error "Not inside a git repository"

CURRENT_BRANCH=$(git branch --show-current)
[[ -z "$CURRENT_BRANCH" ]] && error "HEAD is detached. Checkout a branch first."
[[ "$CURRENT_BRANCH" == "$BASE_BRANCH" ]] && \
  error "You are on '$BASE_BRANCH'. Switch to a feature branch before running this."

success "Branch: ${BOLD}$CURRENT_BRANCH${RESET} → will PR into ${BOLD}$BASE_BRANCH${RESET}"

# ── Step 1: Stage changes ────────────────────────────────────
step "Step 1 — Stage changes"

if [[ "$AUTO_STAGE" == "true" ]]; then
  UNSTAGED=$(git status --porcelain | grep -v '^??' | wc -l | tr -d ' ')
  UNTRACKED=$(git status --porcelain | grep '^??' | wc -l | tr -d ' ')
  info "Unstaged modifications: $UNSTAGED  |  Untracked files: $UNTRACKED"

  if [[ "$UNSTAGED" -gt 0 || "$UNTRACKED" -gt 0 ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      warn "[DRY-RUN] Would run: git add -A"
    else
      git add -A
      success "All changes staged (git add -A)"
    fi
  else
    info "Nothing new to stage"
  fi
else
  info "AUTO_STAGE=false — using whatever is already staged"
fi

# ── Check there is something to commit ───────────────────────
STAGED_COUNT=$(git diff --cached --name-only | wc -l | tr -d ' ')
if [[ "$STAGED_COUNT" -eq 0 ]]; then
  success "Nothing staged — repository is clean. Nothing to do."
  exit 0
fi

info "Staged files ($STAGED_COUNT):"
git diff --cached --name-only | sed 's/^/  • /'

# ── Step 2: Generate commit message via Bob AI ───────────────
step "Step 2 — Generate commit message (Bob AI)"

DIFF_SUMMARY=$(git diff --cached --stat)
DIFF_PATCH=$(git diff --cached | head -300)   # cap at 300 lines for API safety

# Build the prompt for Bob / any OpenAI-compatible endpoint
COMMIT_PROMPT="You are a senior engineer writing Git commit messages.

Commit style: ${COMMIT_STYLE}
- conventional: use Conventional Commits spec (feat/fix/chore/docs/refactor/test/style/ci/perf/build)
- simple:       one short plain-english sentence, imperative mood
- detailed:     summary line + blank line + bullet-point body

Rules:
1. Summary line ≤ 72 characters
2. Imperative mood (\"Add\", not \"Added\")
3. No trailing period on the summary line
4. Output ONLY the commit message — no explanation, no markdown fences

--- git diff --stat ---
${DIFF_SUMMARY}

--- git diff (first 300 lines) ---
${DIFF_PATCH}"

# ── Bob AI call (OpenAI-compatible) ──────────────────────────
# Set BOB_API_KEY and optionally BOB_API_URL in your environment or config file.
BOB_API_KEY="${BOB_API_KEY:-}"
BOB_API_URL="${BOB_API_URL:-https://api.openai.com/v1/chat/completions}"
BOB_MODEL="${BOB_MODEL:-gpt-4o}"

COMMIT_MSG=""

if [[ -n "$BOB_API_KEY" ]]; then
  info "Calling Bob AI at $BOB_API_URL (model: $BOB_MODEL)..."

  PAYLOAD=$(jq -n \
    --arg model  "$BOB_MODEL" \
    --arg prompt "$COMMIT_PROMPT" \
    '{model: $model, temperature: 0.3, messages: [{role:"user", content: $prompt}]}')

  RESPONSE=$(curl -sS -X POST "$BOB_API_URL" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $BOB_API_KEY" \
    -d "$PAYLOAD" 2>&1) || true

  COMMIT_MSG=$(echo "$RESPONSE" | jq -r '.choices[0].message.content // empty' 2>/dev/null | \
               sed 's/^[[:space:]]*//' | sed 's/[[:space:]]*$//')

  if [[ -z "$COMMIT_MSG" ]]; then
    warn "Bob AI returned empty/invalid response. Falling back to auto-generated message."
  else
    success "Commit message generated by Bob AI"
  fi
fi

# ── Fallback: auto-generate from diff stat ───────────────────
if [[ -z "$COMMIT_MSG" ]]; then
  warn "Using fallback commit message generator (set BOB_API_KEY for AI-powered messages)"

  CHANGED_FILES=$(git diff --cached --name-only | head -5 | paste -sd ', ')
  FILE_COUNT=$(git diff --cached --name-only | wc -l | tr -d ' ')
  INSERTIONS=$(git diff --cached --numstat | awk '{sum+=$1} END {print sum+0}')
  DELETIONS=$(git diff --cached --numstat  | awk '{sum+=$2} END {print sum+0}')

  if [[ "$COMMIT_STYLE" == "conventional" ]]; then
    # Guess type from filenames
    if git diff --cached --name-only | grep -qiE 'test|spec'; then
      TYPE="test"
    elif git diff --cached --name-only | grep -qiE '\.(md|txt|rst)$'; then
      TYPE="docs"
    elif git diff --cached --name-only | grep -qiE '(ci|workflow|\.github|Makefile|Dockerfile)'; then
      TYPE="ci"
    else
      TYPE="chore"
    fi
    COMMIT_MSG="${TYPE}: update ${CHANGED_FILES} (+${INSERTIONS}/-${DELETIONS} lines across ${FILE_COUNT} files)"
  else
    COMMIT_MSG="Update ${CHANGED_FILES} (+${INSERTIONS}/-${DELETIONS} lines)"
  fi
fi

echo -e "\n${BOLD}Commit message:${RESET}"
echo -e "${CYAN}${COMMIT_MSG}${RESET}\n"

# ── Step 3: Commit ───────────────────────────────────────────
step "Step 3 — Commit"

if [[ "$DRY_RUN" == "true" ]]; then
  warn "[DRY-RUN] Would run: git commit -m \"${COMMIT_MSG}\""
else
  git commit -m "$COMMIT_MSG"
  success "Committed: $(git rev-parse --short HEAD)"
fi

# ── Step 4: Push ─────────────────────────────────────────────
step "Step 4 — Push to $REMOTE/$CURRENT_BRANCH"

if [[ "$PUSH_AFTER_COMMIT" == "true" ]]; then
  if [[ "$DRY_RUN" == "true" ]]; then
    warn "[DRY-RUN] Would run: git push $REMOTE $CURRENT_BRANCH"
  else
    git push "$REMOTE" "$CURRENT_BRANCH" 2>&1 | sed 's/^/  /'
    success "Pushed to $REMOTE/$CURRENT_BRANCH"
  fi
else
  info "Skipping push (PUSH_AFTER_COMMIT=false)"
fi

# ── Step 5: Create Pull Request via GitHub CLI ───────────────
step "Step 5 — Create Pull Request"

if [[ "$OPEN_PR" != "true" ]]; then
  info "Skipping PR creation (OPEN_PR=false)"
  exit 0
fi

command -v gh >/dev/null 2>&1 || {
  warn "GitHub CLI (gh) not found — skipping PR creation."
  warn "Install: brew install gh  then  gh auth login"
  exit 0
}

gh auth status >/dev/null 2>&1 || {
  warn "Not authenticated with GitHub CLI. Run: gh auth login"
  exit 0
}

# Generate PR title = first line of commit message
PR_TITLE=$(echo "$COMMIT_MSG" | head -1)

# Build PR body prompt for Bob AI
PR_BODY_PROMPT="You are a senior engineer writing a GitHub pull request description.

Branch:  ${CURRENT_BRANCH}
Base:    ${BASE_BRANCH}
Commit:  ${COMMIT_MSG}

--- git diff --stat ---
${DIFF_SUMMARY}

Write a PR description with:
1. A 1-2 sentence summary of what changed and why
2. A '## Changes' bullet list of specific modifications
3. A '## Testing' section noting how to verify the changes

Output only the markdown body — no fences, no extra commentary."

PR_BODY=""

if [[ -n "$BOB_API_KEY" ]]; then
  info "Generating PR description via Bob AI..."

  PAYLOAD=$(jq -n \
    --arg model  "$BOB_MODEL" \
    --arg prompt "$PR_BODY_PROMPT" \
    '{model: $model, temperature: 0.3, messages: [{role:"user", content: $prompt}]}')

  RESPONSE=$(curl -sS -X POST "$BOB_API_URL" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $BOB_API_KEY" \
    -d "$PAYLOAD" 2>&1) || true

  PR_BODY=$(echo "$RESPONSE" | jq -r '.choices[0].message.content // empty' 2>/dev/null | \
            sed 's/^[[:space:]]*//')
fi

if [[ -z "$PR_BODY" ]]; then
  PR_BODY="## Summary
Auto-generated PR from branch \`${CURRENT_BRANCH}\` → \`${BASE_BRANCH}\`.

## Changes
$(git diff --cached --name-only 2>/dev/null | sed 's/^/- /' || git diff "${BASE_BRANCH}...HEAD" --name-only | sed 's/^/- /')

## Commit
\`\`\`
${COMMIT_MSG}
\`\`\`"
fi

# Build gh pr create command
GH_ARGS=(pr create
  --base   "$BASE_BRANCH"
  --head   "$CURRENT_BRANCH"
  --title  "$PR_TITLE"
  --body   "$PR_BODY"
)
[[ "$PR_DRAFT" == "true" ]] && GH_ARGS+=(--draft)

if [[ "$DRY_RUN" == "true" ]]; then
  warn "[DRY-RUN] Would run: gh ${GH_ARGS[*]}"
  warn "[DRY-RUN] PR title: $PR_TITLE"
else
  PR_URL=$(gh "${GH_ARGS[@]}" 2>&1)
  success "Pull request created: $PR_URL"
fi

# ── Done ─────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}✔ Pipeline complete${RESET}"
echo -e "  Branch : ${CYAN}${CURRENT_BRANCH}${RESET}"
echo -e "  Base   : ${CYAN}${BASE_BRANCH}${RESET}"
echo -e "  Commit : $(git rev-parse --short HEAD 2>/dev/null || echo 'dry-run')"
[[ "$OPEN_PR" == "true" && "$DRY_RUN" != "true" ]] && echo -e "  PR     : ${PR_URL:-created}"
