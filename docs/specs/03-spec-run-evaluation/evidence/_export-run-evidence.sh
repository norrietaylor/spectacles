#!/usr/bin/env bash
# Export a forensic bundle of an SDD pipeline run for retroactive evaluation.
#
# Run this from any machine where `gh` is authenticated with read access to
# the target repository. Produces <out-dir>.tar.gz containing the tracking
# issue, its full sub-issue tree, timelines (label events with actors and
# timestamps), all comments, minimized-comment flags (GraphQL), every
# spec/arch/sdd pull request with reviews + review threads + diffs, the
# workflow-run index for the window, and (optionally) per-run jobs and
# agent artifacts.
#
# Usage:
#   _export-run-evidence.sh <owner/repo> <tracking-issue> [out-dir] [--artifacts]
#
#   EXTRA_PRS="581 589" _export-run-evidence.sh acme/widgets 478
#     also exports PRs whose head branches are not sdd/ spec/ arch/ prefixed
#     (e.g. human remediation PRs).
#
#   WINDOW_FROM=2026-06-01 overrides the workflow-run window start.
#
# GraphQL issue/PR comments and review threads are paged in full. Comments
# inside one review thread are capped at 50; the REST review-comment export
# still carries every body.
#
# The out-dir must be absent or empty. The export fails when the workflow-run
# index reaches GitHub's 1,000-result limit on filtered searches.
#
# A failed fetch of required evidence aborts the export. Only the optional
# extras (labels, per-run jobs and artifacts, repository variables) are
# written as empty on failure.

set -euo pipefail

REPO="${1:?usage: $0 <owner/repo> <tracking-issue> [out-dir] [--artifacts]}"
TRACKER="${2:?usage: $0 <owner/repo> <tracking-issue> [out-dir] [--artifacts]}"
OUT="${3:-run-evidence-${TRACKER}}"
ARTIFACTS="${4:-}"
WINDOW_FROM="${WINDOW_FROM:-2026-06-01}"

OWNER="${REPO%%/*}"
NAME="${REPO##*/}"

if [ -d "$OUT" ] && [ -n "$(ls -A "$OUT")" ]; then
  echo "refusing: $OUT is not empty; pass a new out-dir or remove it first" >&2
  exit 1
fi
mkdir -p "$OUT/issues" "$OUT/prs" "$OUT/runs" "$OUT/graphql"

api() { gh api -H "Accept: application/vnd.github+json" "$@"; }
note() { printf '>> %s\n' "$*" >&2; }

fetch_json() { # fetch_json <path> <outfile> ; exits on failure
  api --paginate "$1" > "$2" || { note "failed: $1"; exit 1; }
}

fetch_optional() { # fetch_optional <path> <outfile> ; writes [] on failure
  if ! api --paginate "$1" > "$2" 2>/dev/null; then echo '[]' > "$2"; fi
}

numbers_in() { jq -r '.[].number' "$1"; }

# ---- 1. tracking issue + full sub-issue tree ------------------------------
note "tracking issue #$TRACKER and sub-issue tree"
api "repos/$REPO/issues/$TRACKER" > "$OUT/issues/$TRACKER.json"

: > "$OUT/.issuelist"
queue=("$TRACKER")
while [ "${#queue[@]}" -gt 0 ]; do
  cur="${queue[0]}"
  queue=("${queue[@]:1}")
  if grep -qx "$cur" "$OUT/.issuelist"; then continue; fi
  echo "$cur" >> "$OUT/.issuelist"
  fetch_json "repos/$REPO/issues/$cur/sub_issues" "$OUT/issues/$cur.sub_issues.json"
  while IFS= read -r child; do
    [ -n "$child" ] || continue
    queue+=("$child")
  done <<< "$(numbers_in "$OUT/issues/$cur.sub_issues.json")"
done
sort -un "$OUT/.issuelist" -o "$OUT/.issuelist"

while IFS= read -r n; do
  [ -n "$n" ] || continue
  note "issue #$n: body, comments, timeline"
  api "repos/$REPO/issues/$n" > "$OUT/issues/$n.json"
  fetch_json "repos/$REPO/issues/$n/comments" "$OUT/issues/$n.comments.json"
  fetch_json "repos/$REPO/issues/$n/timeline" "$OUT/issues/$n.timeline.json"
done < "$OUT/.issuelist"

# ---- 2. pull requests ------------------------------------------------------
note "pull-request index"
gh pr list --repo "$REPO" --state all --limit 100000 \
  --json number,title,headRefName,baseRefName,state,createdAt,closedAt,mergedAt,additions,deletions,changedFiles,author,labels,url \
  > "$OUT/prs/index.json"

: > "$OUT/.prlist"
jq -r '.[] | select(.headRefName | test("^(sdd|spec|arch)/")) | .number' \
  "$OUT/prs/index.json" >> "$OUT/.prlist"
for x in ${EXTRA_PRS:-}; do echo "$x" >> "$OUT/.prlist"; done
sort -un "$OUT/.prlist" -o "$OUT/.prlist"

while IFS= read -r n; do
  [ -n "$n" ] || continue
  note "PR #$n: body, reviews, threads, files, commits, diff"
  api "repos/$REPO/pulls/$n" > "$OUT/prs/$n.json"
  fetch_json "repos/$REPO/pulls/$n/reviews" "$OUT/prs/$n.reviews.json"
  fetch_json "repos/$REPO/pulls/$n/comments" "$OUT/prs/$n.review_comments.json"
  fetch_json "repos/$REPO/issues/$n/comments" "$OUT/prs/$n.comments.json"
  fetch_json "repos/$REPO/issues/$n/timeline" "$OUT/prs/$n.timeline.json"
  fetch_json "repos/$REPO/pulls/$n/files" "$OUT/prs/$n.files.json"
  fetch_json "repos/$REPO/pulls/$n/commits" "$OUT/prs/$n.commits.json"
  api "repos/$REPO/pulls/$n" -H "Accept: application/vnd.github.v3.diff" \
    > "$OUT/prs/$n.diff" || { note "failed: PR #$n diff"; exit 1; }
done < "$OUT/.prlist"

# ---- 3. minimized flags + review threads (GraphQL; REST omits both) --------
# Each query pages exactly one connection with `--paginate`.
# shellcheck disable=SC2016  # $owner/$name/$num/$endCursor are GraphQL variables, not shell
GQL_COMMENTS='query($owner:String!,$name:String!,$num:Int!,$endCursor:String){
  repository(owner:$owner,name:$name){
    issueOrPullRequest(number:$num){
      __typename
      ... on Issue { comments(first:100,after:$endCursor){
        pageInfo{hasNextPage endCursor}
        nodes{databaseId isMinimized minimizedReason createdAt author{login}}}}
      ... on PullRequest { comments(first:100,after:$endCursor){
        pageInfo{hasNextPage endCursor}
        nodes{databaseId isMinimized minimizedReason createdAt author{login}}}}
    }
  }
}'
# shellcheck disable=SC2016
GQL_THREADS='query($owner:String!,$name:String!,$num:Int!,$endCursor:String){
  repository(owner:$owner,name:$name){
    pullRequest(number:$num){
      reviewThreads(first:100,after:$endCursor){
        pageInfo{hasNextPage endCursor}
        nodes{isResolved isOutdated path
          comments(first:50){nodes{databaseId isMinimized author{login}}}}}
    }
  }
}'
gql() { # gql <query> <number> <outfile>
  gh api graphql --paginate -f query="$1" -F owner="$OWNER" -F name="$NAME" -F num="$2" \
    > "$3" || { note "failed: GraphQL for #$2"; exit 1; }
}
sort -un "$OUT/.issuelist" "$OUT/.prlist" | while IFS= read -r n; do
  [ -n "$n" ] || continue
  note "GraphQL flags for #$n"
  gql "$GQL_COMMENTS" "$n" "$OUT/graphql/$n.comments.json"
done
while IFS= read -r n; do
  [ -n "$n" ] || continue
  note "GraphQL review threads for PR #$n"
  gql "$GQL_THREADS" "$n" "$OUT/graphql/$n.threads.json"
done < "$OUT/.prlist"

# ---- 4. workflow runs in the window ----------------------------------------
note "workflow runs since $WINDOW_FROM"
api --paginate -X GET "repos/$REPO/actions/runs" \
  -f created=">=$WINDOW_FROM" -F per_page=100 \
  --jq '.workflow_runs[] | {id,name,event,status,conclusion,head_branch,head_sha,run_started_at,updated_at,html_url}' \
  > "$OUT/runs/index.jsonl" || { note "failed: workflow-run index"; exit 1; }
# A filtered workflow-run search returns at most 1,000 results.
if [ "$(wc -l < "$OUT/runs/index.jsonl")" -ge 1000 ]; then
  note "failed: the workflow-run index reached GitHub's 1,000-result limit; set a later WINDOW_FROM"
  exit 1
fi

# ---- 5. optional: per-run jobs + agent artifacts ----------------------------
if [ "$ARTIFACTS" = "--artifacts" ]; then
  jq -r 'select(.name | test("sdd-|distillery")) | .id' "$OUT/runs/index.jsonl" \
    > "$OUT/.runlist"
  while IFS= read -r rid; do
    [ -n "$rid" ] || continue
    note "run $rid: jobs + artifacts"
    fetch_optional "repos/$REPO/actions/runs/$rid/jobs" "$OUT/runs/$rid.jobs.json"
    fetch_optional "repos/$REPO/actions/runs/$rid/artifacts" "$OUT/runs/$rid.artifacts.json"
    while IFS=$'\t' read -r aid aname; do
      [ -n "$aid" ] || continue
      note "  artifact $aname"
      api "repos/$REPO/actions/artifacts/$aid/zip" \
        > "$OUT/runs/$rid.$aname.zip" 2>/dev/null || true
    done <<< "$(jq -r '.artifacts[]? | [.id, .name] | @tsv' "$OUT/runs/$rid.artifacts.json")"
  done < "$OUT/.runlist"
fi

# ---- 6. repo labels (variables need admin; ignore failures) -----------------
fetch_optional "repos/$REPO/labels" "$OUT/labels.json"
gh variable list --repo "$REPO" > "$OUT/variables.txt" 2>/dev/null || true

tar -czf "$OUT.tar.gz" "$OUT"
note "done: $OUT.tar.gz"
