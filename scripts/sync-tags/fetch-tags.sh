#!/usr/bin/env bash
set -euo pipefail

# Parameterized tag fetcher -- called once for upstream and once for fork.
# Inputs via env:
#   REMOTE_URL       - git URL to ls-remote (e.g. https://github.com/owner/repo.git)
#   OUTPUT_PREFIX    - file prefix: "upstream" or "fork"
#   SYNC_TAGS_TMPDIR - directory for the output files (default /tmp)
# A remote with no tags (new upstream or fork) is valid: every output file is
# then empty. A failing ls-remote still fails the step.

SYNC_TAGS_TMPDIR="${SYNC_TAGS_TMPDIR:-/tmp}"
OUT="${SYNC_TAGS_TMPDIR}/${OUTPUT_PREFIX}"

# Fetch full tag+SHA listing (all entries including ^{} dereferences)
git ls-remote --tags "${REMOTE_URL}" \
  > "${OUT}_tag_raw.txt"

# Tag object SHAs (excluding ^{}). grep exits 1 when it selects nothing, which
# here only means the remote has no tags; exit codes above 1 are real errors.
GREP_RC=0
grep -v '\^{}' "${OUT}_tag_raw.txt" > "${OUT}_tag_shas.txt" || GREP_RC=$?
if [ "${GREP_RC}" -gt 1 ]; then
  echo "::error::Failed to filter the ${OUTPUT_PREFIX} tag listing (grep exit ${GREP_RC})."
  exit "${GREP_RC}"
fi

# Extract tag names only (sort -V: this list is also shown to people)
awk '{print $2}' "${OUT}_tag_shas.txt" | \
  sed 's|refs/tags/||' | \
  sort -V > "${OUT}_tags.txt"

# Build dereferenced SHA map: for each tag, prefer ^{} SHA (commit) over tag object SHA
# This resolves annotated tags to their underlying commit
> "${OUT}_tag_commits.txt"
while IFS= read -r TAG; do
  [ -z "${TAG}" ] && continue
  DEREF_SHA=$(awk -v ref="refs/tags/${TAG}^{}" '$2 == ref {print $1}' "${OUT}_tag_raw.txt")
  if [ -z "${DEREF_SHA}" ]; then
    DEREF_SHA=$(awk -v ref="refs/tags/${TAG}" '$2 == ref {print $1}' "${OUT}_tag_raw.txt")
  fi
  echo "${DEREF_SHA} ${TAG}" >> "${OUT}_tag_commits.txt"
done < "${OUT}_tags.txt"

echo "${OUTPUT_PREFIX^} tags found: $(wc -l < "${OUT}_tags.txt")"
cat "${OUT}_tags.txt"
