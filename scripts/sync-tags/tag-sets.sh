#!/usr/bin/env bash
# Shared helpers for the sync-tags scripts. Sourced, not executed:
#   . "$(dirname "${BASH_SOURCE[0]}")/tag-sets.sh"
#
# SYNC_TAGS_TMPDIR - directory holding the tag files passed between workflow
#                    steps. Defaults to /tmp, which is what the workflow uses;
#                    tests point it at a per-case directory.
SYNC_TAGS_TMPDIR="${SYNC_TAGS_TMPDIR:-/tmp}"

# tag_set_compare <-12|-23|-13> <file1> <file2> <out>
#   -12: names in both files; -23: only in file1; -13: only in file2.
#
# The tag lists from fetch-tags.sh are in `sort -V` order for people to read,
# which is not the collation comm needs (v1.9.0 sorts before v1.10.0, v2 before
# v10). comm then reports "not in sorted order", exits 1 and can miss lines.
# Both inputs are therefore re-sorted with LC_ALL=C into separate files and
# compared with LC_ALL=C comm, so the result does not depend on the order the
# inputs were written in or on the runner's locale. --check-order makes comm
# fail rather than silently drop lines if that ever stops holding. The result
# is written in `sort -V` order. A missing input file fails the caller (set -e).
tag_set_compare() {
  local mode="$1" file1="$2" file2="$3" out="$4"
  case "${mode}" in
    -12|-23|-13) ;;
    *)
      echo "::error::tag_set_compare: unsupported mode '${mode}'" >&2
      return 2
      ;;
  esac
  LC_ALL=C sort -u "${file1}" > "${out}.lc_c.1"
  LC_ALL=C sort -u "${file2}" > "${out}.lc_c.2"
  LC_ALL=C comm "${mode}" --check-order "${out}.lc_c.1" "${out}.lc_c.2" | sort -V > "${out}"
}
