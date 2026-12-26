#!/usr/bin/env bash
# Says whether sqlite.org offers a newer SQLite than the release x.y.z, and which vulnerabilities OSV (osv.dev) knows
# for it; with no x.y.z, for the release vendored, which Tests/OneSQLiteTests/Pinned.swift names. It changes no file.
#   scripts/upstream-check.sh [x.y.z]
# OSV is asked by the commit of the tag version-<x.y.z> in SQLite's git mirror: SQLite's CVE records carry affected
# commit ranges. Of the release vendored it tells those that a patch of Sources/CSQLite/patches mends, by the lines
# "CVE: <id>" at the patches' heads, apart from the others: where NOTICE names each patch that has the line, as
# scripts/update-sqlite.sh names there each one that it has put into sqlite3.c. Each line it says begins "SQLite: ".
# With x.y.z it ends with 2 when a source (sqlite.org, the mirror, OSV) gave no answer it could read, whatever the
# others said; else 1 when a newer release is out or a vulnerability is known; else 0. With none it ends with 0 whatever
# it learnt: of the release vendored it is news, which is said and fails no change, as the change brought none of it.
# Given what is no x.y.z, or none where Pinned.swift names no release, it asks nobody and ends with 2.
set -euo pipefail
folder=$(dirname "$0")
cd "$folder/.." || exit 2
mirror=https://github.com/sqlite/sqlite

# a fourth number is a patch of a release's, as in 3.8.11.1
release='^[0-9]+(\.[0-9]+){2,3}$'
if [[ $# -eq 0 ]]; then
  subject=vendored
  pinned=Tests/OneSQLiteTests/Pinned.swift
  version=$(sed -n 's/^let pinnedVersion = "\(.*\)"$/\1/p' "$pinned") || version=
  [[ $version =~ $release ]] || {
    echo "SQLite: $pinned has no line let pinnedVersion = \"x.y.z\", which names the release vendored: restore it with" \
      "git checkout HEAD -- $pinned, or mend how this script reads what scripts/update-sqlite.sh writes there"
    exit 2
  }
else
  subject=checked
  version=$1
  [[ $# -eq 1 && $version =~ $release ]] || {
    given=$(printf '"%s" ' "$@")
    echo "SQLite: scripts/upstream-check.sh was given ${given% }, and takes one release of SQLite's as x.y.z, or nothing" \
      "for the one vendored: run scripts/upstream-check.sh 3.43.0, or scripts/upstream-check.sh"
    exit 2
  }
fi
newest=$(curl -sS --fail -m 60 https://sqlite.org/download.html |
  sed -n 's/^PRODUCT,\([0-9.]*\),[0-9]*\/sqlite-amalgamation-[0-9]*\.zip,.*/\1/p' | head -n 1) || newest=
mirror_seconds=120
commit=$(timeout "$mirror_seconds" git ls-remote --tags --refs "$mirror" "version-$version" | cut -f 1) || commit=
known="?"
if [[ -n $commit ]]; then
  answer=$(curl -sS --fail -m 60 -X POST https://api.osv.dev/v1/query -H 'Content-Type: application/json' \
    -d "{\"commit\": \"$commit\"}") || answer=
  known=$(printf '%s' "$answer" |
    python3 -I -c 'import json, sys
answer = json.load(sys.stdin)
# OSV answers {} for none known; anything else (an error, a further page not asked for) is not "none"
assert isinstance(answer, dict) and set(answer) <= {"vulns"}, answer
print(" ".join(v["id"] for v in answer.get("vulns", [])))') ||
    known="?"
fi

mended=
unmended=
not_applied=
if [[ $known != "?" ]]; then
  for id in $known; do
    by=
    waiting=
    # a release that is asked for by its number is SQLite's own, with no patch
    if [[ $# -eq 0 ]]; then
      for patch in Sources/CSQLite/patches/*.patch; do
        if [[ ! -e $patch ]] || ! grep -qxF "CVE: $id" "$patch"; then continue; fi
        name=$(basename "$patch")
        if grep -qF "  $name SHA-256 " NOTICE; then by+=" $name"; else waiting+=" $id ($name)"; fi
      done
    fi
    # by all of them, as each mends a part of it
    if [[ -n $by && -z $waiting ]]; then mended+=" $id (${by# })"; else unmended+=" $id" not_applied+=$waiting; fi
  done
fi

shown_commit=${commit:0:12}
echo "SQLite: $subject $version (mirror commit ${shown_commit:-unknown}); newest release ${newest:-unknown}"
failed=0
found=0
[[ -n $newest ]] || {
  echo "SQLite: could not read the newest release from https://sqlite.org/download.html: with an error of curl's above it" \
    "did not answer, so run this again later; with none its PRODUCT lines changed, so mend how this script reads them"
  failed=1
}
[[ -n $commit ]] || {
  echo "SQLite: could not find the tag version-$version in $mirror: with an error of git's above, or after $mirror_seconds s, it did" \
    "not answer, so run this again later; otherwise it has no such tag, so give a release of SQLite's as x.y.z"
  failed=1
}
[[ $known != "?" ]] || {
  if [[ -n $commit ]]; then
    echo "SQLite: could not read what OSV knows: with an error of curl's above https://api.osv.dev did not answer, so run" \
      "this again later; with python3's alone its answer has another form, so mend how this script reads it"
  else
    echo "SQLite: did not ask OSV, which is asked by the commit of the tag not found"
  fi
  failed=1
}
later=$(printf '%s\n' "$version" "$newest" | sort -V | tail -n 1)
if [[ $newest != "$version" ]] && [[ $newest == "$later" ]]; then
  echo "SQLite: newer upstream: $newest"
  found=1
fi
if [[ -n $unmended ]]; then
  echo "SQLite: OSV knows, affecting this commit:$unmended"
  found=1
fi
[[ -z $not_applied ]] || echo "SQLite: not mended yet, as NOTICE does not name the patch, so that nothing says it is in" \
  "sqlite3.c; run scripts/update-sqlite.sh, which puts it in:$not_applied"
[[ -z $mended ]] || echo "SQLite: OSV knows, affecting this commit and mended by a patch carried here:$mended"
if [[ $known != "?" ]] && [[ -z $unmended ]]; then
  echo "SQLite: OSV knows none affecting this commit${mended:+ that no patch carried here mends}"
fi
[[ $# -gt 0 ]] || exit 0
[[ $failed -eq 0 ]] || exit 2
exit "$found"
