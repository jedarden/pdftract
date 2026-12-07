#!/bin/bash
# NEEDLE per-bead verify wrapper for the ardenone-cluster ci lane.
# Pushes worker worktree to wip/<worker>/<bead>, submits rust-verify through
# the lane's /ci-run webhook, polls through its read-only Kubernetes proxy,
# and returns the workflow result to the agent.
#
# Usage: needle-verify-wrapper.sh <bead-id> <worker-name> <repo-path> [test-args]
#
# Environment variables:
# - CI_RUN_URL: /ci-run webhook (default: webhooks-ardenone-cluster)
# - CI_RUN_TOKEN_FILE: webhook bearer-token file
# - CI_RUN_KUBE_SERVER: read-only Kubernetes proxy
# - DRY_RUN: Set to "true" to skip workflow submission (for testing)

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${GREEN}[$(date +'%Y-%m-%d %H:%M:%S')]${NC} $*"; }
error() { echo -e "${RED}[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $*${NC}" >&2; }
warn() { echo -e "${YELLOW}[$(date +'%Y-%m-%d %H:%M:%S')] WARN: $*${NC}" >&2; }

if [ $# -lt 3 ]; then
    error "Usage: $0 <bead-id> <worker-name> <repo-path> [test-args]"
    exit 1
fi

BEAD_ID="$1"
WORKER_NAME="$2"
REPO_PATH="$3"
TEST_ARGS="${4:-}"

[ -n "$BEAD_ID" ] || { error "bead-id cannot be empty"; exit 1; }
[ -n "$WORKER_NAME" ] || { error "worker-name cannot be empty"; exit 1; }
[ -d "$REPO_PATH" ] || { error "repo-path does not exist: $REPO_PATH"; exit 1; }

CI_RUN_URL="${CI_RUN_URL:-https://webhooks-ardenone-cluster.ardenone.com/ci-run}"
CI_RUN_NAMESPACE="${CI_RUN_NAMESPACE:-ci}"
CI_RUN_KUBE_SERVER="${CI_RUN_KUBE_SERVER:-http://traefik-ardenone-cluster:8001}"
CI_RUN_TOKEN_FILE="${CI_RUN_TOKEN_FILE:-$HOME/.config/ci-run/webhook-token}"

kubectl_ci() {
    kubectl --kubeconfig=/dev/null --server="$CI_RUN_KUBE_SERVER" \
        --request-timeout=20s "$@"
}

BRANCH_NAME="wip/$WORKER_NAME/$BEAD_ID"
RUN_ID=$(printf 'nv-%s-%s-%s' "$BEAD_ID" "$WORKER_NAME" "$(date +%s)" \
    | tr '[:upper:]' '[:lower:]' \
    | tr -c '[:alnum:]-' '-' \
    | sed 's/^-*//;s/-*$//' \
    | cut -c1-32)
RUN_ID="${RUN_ID:-nv-run}"
WORKFLOW_NAME="ci-run-$RUN_ID"

log "Starting verification for bead $BEAD_ID (worker: $WORKER_NAME)"
log "Repo: $REPO_PATH"
log "Branch: $BRANCH_NAME"
log "Lane: $CI_RUN_NAMESPACE via $CI_RUN_KUBE_SERVER"

cd "$REPO_PATH"
git rev-parse --git-dir > /dev/null 2>&1 || { error "Not a git repository: $REPO_PATH"; exit 1; }

CURRENT_COMMIT=$(git rev-parse HEAD)
log "Current commit: $CURRENT_COMMIT"

if ! git diff-index --quiet HEAD --; then
    log "Uncommitted changes detected, creating commit"
    if ! git config user.email > /dev/null 2>&1; then
        warn "git user.email not set, configuring temporary identity"
        git config user.email "needle@worker.local"
        git config user.name "NEEDLE Worker"
    fi
    git add -A
    git commit -m "NEEDLE verify: $BEAD_ID

Worker: $WORKER_NAME
Bead: $BEAD_ID
Test args: $TEST_ARGS

Auto-generated commit for rust-verify workflow.
"
fi

if git show-ref --verify --quiet "refs/heads/$BRANCH_NAME"; then
    log "Branch $BRANCH_NAME already exists, updating it"
    git checkout "$BRANCH_NAME"
    git reset --hard "$CURRENT_COMMIT"
else
    log "Creating new branch $BRANCH_NAME"
    git checkout -b "$BRANCH_NAME"
fi

log "Pushing branch to forgejo origin"
if git push origin "$BRANCH_NAME" 2>&1; then
    log "Branch pushed successfully"
else
    error "Failed to push branch to origin"
    git checkout main > /dev/null 2>&1 || git checkout master > /dev/null 2>&1 || true
    exit 1
fi

REPO_URL=$(git config --get remote.origin.url)
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/needle-verify.XXXXXX")
cleanup() {
    rm -rf "$WORK_DIR"
    git checkout main > /dev/null 2>&1 || git checkout master > /dev/null 2>&1 || true
    git branch -D "$BRANCH_NAME" > /dev/null 2>&1 || true
}
trap cleanup EXIT HUP INT TERM

REQUEST_BODY=$(jq -n \
    --arg template "rust-verify" \
    --arg run_id "$RUN_ID" \
    --arg repo "$REPO_URL" \
    --arg revision "refs/heads/$BRANCH_NAME" \
    --arg test_args "$TEST_ARGS" \
    '{template: $template, "run-id": $run_id, repo: $repo, revision: $revision, "test-args": $test_args}')

if [ "${DRY_RUN:-false}" = "true" ]; then
    warn "DRY_RUN mode: skipping /ci-run submission"
    printf '%s\n' "$REQUEST_BODY"
    exit 0
fi

if [ ! -r "$CI_RUN_TOKEN_FILE" ]; then
    error "CI run token file not found or unreadable: $CI_RUN_TOKEN_FILE"
    exit 1
fi

AUTH_HEADER_FILE="$WORK_DIR/auth-header"
{
    printf 'Authorization: Bearer '
    tr -d '\r\n' < "$CI_RUN_TOKEN_FILE"
    printf '\n'
} > "$AUTH_HEADER_FILE"

RESPONSE_FILE="$WORK_DIR/submit-response"
HTTP_CODE=$(curl --silent --show-error --output "$RESPONSE_FILE" \
    --write-out '%{http_code}' \
    --header 'Content-Type: application/json' \
    --header "@$AUTH_HEADER_FILE" \
    --data "$REQUEST_BODY" \
    "$CI_RUN_URL") || {
        error "Failed to submit rust-verify to $CI_RUN_URL"
        exit 1
    }
if [[ ! "$HTTP_CODE" =~ ^2 ]]; then
    error "rust-verify submission returned HTTP $HTTP_CODE"
    sed -n '1,80p' "$RESPONSE_FILE" >&2
    exit 1
fi

log "Submitted rust-verify run $RUN_ID; monitoring workflow $WORKFLOW_NAME"
POLL_INTERVAL=10
MAX_WAIT=1800
ELAPSED=0

while [ "$ELAPSED" -lt "$MAX_WAIT" ]; do
    WORKFLOW_STATUS=$(kubectl_ci get workflow "$WORKFLOW_NAME" \
        -n "$CI_RUN_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
    WORKFLOW_MESSAGE=$(kubectl_ci get workflow "$WORKFLOW_NAME" \
        -n "$CI_RUN_NAMESPACE" -o jsonpath='{.status.message}' 2>/dev/null || echo "")
    log "Workflow status: $WORKFLOW_STATUS ${WORKFLOW_MESSAGE:+($WORKFLOW_MESSAGE)}"

    case "$WORKFLOW_STATUS" in
        Succeeded)
            RESULT=$(kubectl_ci get workflow "$WORKFLOW_NAME" \
                -n "$CI_RUN_NAMESPACE" \
                -o jsonpath='{.status.outputs.parameters[?(@.name=="result")].value}' 2>/dev/null || echo "")
            OUTPUT=$(kubectl_ci get workflow "$WORKFLOW_NAME" \
                -n "$CI_RUN_NAMESPACE" \
                -o jsonpath='{.status.outputs.parameters[?(@.name=="output")].value}' 2>/dev/null || echo "")
            log "Result: $RESULT"
            if [ "$RESULT" = "pass" ]; then
                log "Verification PASSED"
                [ -n "$OUTPUT" ] && printf '%s\n' "$OUTPUT"
                exit 0
            fi
            error "Verification FAILED"
            [ -n "$OUTPUT" ] && printf '%s\n' "$OUTPUT" >&2
            exit 1
            ;;
        Failed|Error|Errored)
            error "Workflow failed: $WORKFLOW_STATUS"
            OUTPUT=$(kubectl_ci get workflow "$WORKFLOW_NAME" \
                -n "$CI_RUN_NAMESPACE" \
                -o jsonpath='{.status.outputs.parameters[?(@.name=="output")].value}' 2>/dev/null || echo "")
            [ -n "$OUTPUT" ] && printf '%s\n' "$OUTPUT" >&2
            exit 1
            ;;
        Pending|Running)
            sleep "$POLL_INTERVAL"
            ELAPSED=$((ELAPSED + POLL_INTERVAL))
            ;;
        *)
            warn "Unknown workflow status: $WORKFLOW_STATUS"
            sleep "$POLL_INTERVAL"
            ELAPSED=$((ELAPSED + POLL_INTERVAL))
            ;;
    esac
done

error "Workflow did not complete within ${MAX_WAIT}s"
exit 1
