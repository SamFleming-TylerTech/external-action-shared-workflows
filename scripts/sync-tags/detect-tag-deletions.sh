#!/usr/bin/env bash
set -euo pipefail

# Detect tag deletions -- tags in the fork that upstream no longer has.
# Reads the files written by fetch-tags.sh from SYNC_TAGS_TMPDIR (default /tmp)
# and writes deleted_upstream_tags.txt there (sort -V order) for
# create-deletion-alerts.sh.
# Outputs to $GITHUB_OUTPUT: deletion_count

. "$(dirname "${BASH_SOURCE[0]}")/tag-sets.sh"
D="${SYNC_TAGS_TMPDIR}"

# Tags in fork but NOT in upstream (upstream deleted them)
tag_set_compare -13 "${D}/upstream_tags.txt" "${D}/fork_tags.txt" "${D}/deleted_upstream_tags.txt"

# Fork-only tags (e.g. local patches) are not filtered out: every fork tag that
# upstream does not have is reported, so an upstream with no tags at all
# reports every fork tag.
DELETED_COUNT=$(wc -l < "${D}/deleted_upstream_tags.txt")
echo "deletion_count=${DELETED_COUNT}" >> "$GITHUB_OUTPUT"

if [ "${DELETED_COUNT}" -gt 0 ]; then
  echo "Tags in fork but not in upstream: ${DELETED_COUNT}"
  cat "${D}/deleted_upstream_tags.txt"
fi
