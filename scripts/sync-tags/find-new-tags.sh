#!/usr/bin/env bash
set -euo pipefail

# Find new tags -- tags in upstream that the fork does not have yet.
# Reads the files written by fetch-tags.sh from SYNC_TAGS_TMPDIR (default /tmp)
# and writes new_tags.txt there (sort -V order) for create-new-tag-issues.sh.
# Outputs to $GITHUB_OUTPUT: new_tag_count

. "$(dirname "${BASH_SOURCE[0]}")/tag-sets.sh"
D="${SYNC_TAGS_TMPDIR}"

tag_set_compare -23 "${D}/upstream_tags.txt" "${D}/fork_tags.txt" "${D}/new_tags.txt"

NEW_TAG_COUNT=$(wc -l < "${D}/new_tags.txt")
echo "new_tag_count=${NEW_TAG_COUNT}" >> "$GITHUB_OUTPUT"
echo "New tags found: ${NEW_TAG_COUNT}"
cat "${D}/new_tags.txt"
