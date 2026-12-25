#!/usr/bin/env bash
# Vendors SQLite's newest release, the one sqlite.org's download page lists: writes its sources, NOTICE's first section
# and Tests/OneSQLiteTests/Pinned.swift, once the zip is the one the page describes. Takes no argument.
# The sources are written with the patches of Sources/CSQLite/patches in them, applied in the order of their names, each a
# check-in of SQLite's own that no release had when it was taken. A patch's head has a line for each thing that a program
# reads there: "Check-in: <URL>", "CVE: <id>" for each that it mends (scripts/upstream-check.sh), and "Test: <path>
# SHA-256 <hex>" for a test of SQLite's own that is carried with it (Tests/RepositoryTests/VendoredTests.swift). What else is
# deleted with the patch has a line each, "Goes-With: <path>" or "Goes-With: <path>, <what of it>: <text that stands there>".
# Needs curl, git, unzip and openssl 3.x (for sha3-256).
set -euo pipefail
[[ $# -eq 0 ]] || {
  given=$(printf '"%s" ' "$@")
  echo "scripts/update-sqlite.sh was given ${given% }, and takes no argument: run scripts/update-sqlite.sh alone, which" \
    "vendors the newest release sqlite.org lists; nothing was fetched and no file was changed" >&2
  exit 1
}
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/OneSQLite-update.XXXXXX")
# the files of the checkout that a run writes, by their paths from its root
written=(Sources/CSQLite/sqlite3.c Sources/CSQLite/include/sqlite3.h Sources/sqlite3/shell.c
  Tests/OneSQLiteTests/Pinned.swift NOTICE)
copying= # true from the first of them written to the last
at_the_end() {
  local status=$?
  rm -rf "$work"
  [[ -z $copying ]] || {
    echo "scripts/update-sqlite.sh ended with $status while it copied SQLite $version into the checkout, whose files are" \
      "now written in part, new ones beside old. This brings back each as the last commit has it, and no other file:" >&2
    printf '  git -C %q checkout HEAD --%s\n' "$root" "$(printf ' %s' "${written[@]}")" >&2
    echo "what stopped it is said above, or was a signal where it ended with 129, 130 or 143: mend that, and run it again" >&2
  }
}
trap at_the_end EXIT
# a signal ends the run by the trap above, once the program that runs has ended
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

sha256_of() { openssl dgst -sha256 -r "$1" | cut -d ' ' -f 1; }

echo "reading the newest release from https://sqlite.org/download.html"
curl -sS --fail -m 60 -o "$work/download.html" https://sqlite.org/download.html
# PRODUCT,<version>,<year>/sqlite-amalgamation-<n>.zip,<size>,<sha3-256>
line=$(grep -E '^PRODUCT,[0-9.]+,[0-9]{4}/sqlite-amalgamation-[0-9]+\.zip,' "$work/download.html" || true)
listed=$(grep -c . <<<"$line" || true)
[[ $listed -eq 1 ]] || {
  printf 'https://sqlite.org/download.html lists %s amalgamations, where one is wanted:\n%s\n' "$listed" "$line" >&2
  echo "no file was changed: look at the PRODUCT lines in that page's source and mend how this script reads them" >&2
  exit 1
}
IFS=, read -r _ version path size sha3 <<<"$line"
url=https://sqlite.org/$path
mkdir "$work/zip"
echo "downloading $url, $size bytes"
curl -sS --fail -m 300 -o "$work/zip/amalgamation.zip" "$url"
got3=$(openssl dgst -sha3-256 -r "$work/zip/amalgamation.zip" | cut -d ' ' -f 1)
[[ $got3 == "$sha3" ]] || {
  echo "$url: SHA3-256 $got3, https://sqlite.org/download.html says $sha3; no file was changed: run this again," \
    "and if it says the same, do not take the zip: it is not the one sqlite.org describes" >&2
  exit 1
}
got_size=$(wc -c <"$work/zip/amalgamation.zip" | tr -d ' ')
[[ $got_size == "$size" ]] || {
  echo "$url: $got_size bytes, https://sqlite.org/download.html says $size; no file was changed: run this again," \
    "and if it says the same, look at the PRODUCT line in that page's source, whose form may have changed" >&2
  exit 1
}
sha256=$(sha256_of "$work/zip/amalgamation.zip")
mkdir "$work/unzipped"
unzip -q "$work/zip/amalgamation.zip" -d "$work/unzipped"
from=$work/unzipped/$(basename "$path" .zip)
header_version=$(sed -n 's/^#define SQLITE_VERSION  *"\(.*\)"$/\1/p' "$from/sqlite3.h")
[[ $header_version == "$version" ]] || {
  echo "sqlite3.h in $url has SQLITE_VERSION \"$header_version\", https://sqlite.org/download.html says $version; no" \
    "file was changed: the fix cannot be known from here; look at both" >&2
  exit 1
}
source_id=$(sed -n 's/^#define SQLITE_SOURCE_ID  *"\(.*\)"$/\1/p' "$from/sqlite3.h")
[[ -n $source_id ]] || {
  echo "sqlite3.h in $url has no line #define SQLITE_SOURCE_ID \"<id>\", its words parted by spaces; no file was changed:" \
    "look at how that header writes it, and mend how this script reads it" >&2
  exit 1
}
released=$(curl -sS --fail -m 60 https://sqlite.org/changes.html |
  sed -n "s|.*<h3>\([0-9-]*\) (${version//./\\.})</h3>.*|\1|p" | head -n 1)
[[ -n $released ]] || {
  echo "https://sqlite.org/changes.html has no heading <h3><date> ($version)</h3>; no file was changed: look at that" \
    "page: run this again once it names $version, or mend how this script reads its headings" >&2
  exit 1
}

# before any file is written, so that a run that fails here leaves the checkout as it was
notice=$root/NOTICE
grep -q '^SQLite is in the public domain' "$notice" || {
  echo "NOTICE has no line that starts 'SQLite is in the public domain', from which its license section is kept; no" \
    "file was changed: restore it with git checkout HEAD -- NOTICE and run this again" >&2
  exit 1
}

# the release's files at the paths they have in the checkout, which the patches name
carried=$work/carried
mkdir -p "$carried/Sources/CSQLite/include" "$carried/Sources/sqlite3"
cp "$from/sqlite3.c" "$carried/Sources/CSQLite/sqlite3.c"
cp "$from/sqlite3.h" "$carried/Sources/CSQLite/include/sqlite3.h"
cp "$from/shell.c" "$carried/Sources/sqlite3/shell.c"
# what is deleted with the patch $1, by the lines of its head
going_with() {
  sed '/^--- a\//,$d' "$1" | sed -n -e 's/^Test: \(.*\) SHA-256 .*$/  \1/p' -e 's/^Goes-With: /  /p'
}
patch_lines=
refused=
for patch in "$root"/Sources/CSQLite/patches/*.patch; do
  [[ -e $patch ]] || continue
  name=$(basename "$patch")
  # with no setting of the user's, by which git may mend white space, and outside any repository, in which it would leave
  # out a path that is not under the working folder
  if said=$(cd "$carried" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES=$work \
    git apply --verbose --whitespace=nowarn "$patch" 2>&1); then
    printf 'applied %s:\n%s\n' "$name" "$said"
    patch_lines+="  $name SHA-256 $(sha256_of "$patch")"$'\n'
  else
    refused+="Sources/CSQLite/patches/$name does not apply to SQLite $version, for which git says:"$'\n'"$said"$'\n'
    going=$(going_with "$patch")
    [[ -z $going ]] || refused+="with $name, where it is deleted, go:"$'\n'"$going"$'\n'
  fi
done
[[ -z $refused ]] || {
  printf '%s' "$refused" >&2
  echo "no file was changed: for the first patch named here, open the URL after \"Check-in:\" at its head. Where SQLite" \
    "$version has that change already, delete the patch, and with it each thing that is said above to go with it;" \
    "otherwise make the patch anew from sqlite.org's files, as AGENTS.md says. Then run this again. A patch named after" \
    "the first may only have failed because the first is not in" >&2
  exit 1
}

# the rest of what a run writes, made here too, so that what is left to do in the checkout is to copy
mkdir -p "$carried/Tests/OneSQLiteTests"
cat >"$carried/Tests/OneSQLiteTests/Pinned.swift" <<EOF
// Written by scripts/update-sqlite.sh: the SQLite release vendored, as its sqlite3.h names it.
let pinnedVersion = "$version"
let pinnedSourceID =
  "$source_id"
EOF

sha256_c_released=$(sha256_of "$from/sqlite3.c")
sha256_h_released=$(sha256_of "$from/sqlite3.h")
sha256_shell_released=$(sha256_of "$from/shell.c")
sha256_c=$(sha256_of "$carried/Sources/CSQLite/sqlite3.c")
sha256_h=$(sha256_of "$carried/Sources/CSQLite/include/sqlite3.h")
sha256_shell=$(sha256_of "$carried/Sources/sqlite3/shell.c")
today=$(date -u +%Y-%m-%d)
{
  echo "OneSQLite carries SQLite $version (https://sqlite.org), released $released, source id"
  echo "$source_id."
  echo "Sources/CSQLite/sqlite3.c, Sources/CSQLite/include/sqlite3.h and Sources/sqlite3/shell.c are the"
  echo "amalgamation's:"
  echo "  $url ($size bytes)"
  echo "  SHA3-256 $sha3 (as sqlite.org's download page prints it)"
  echo "  SHA-256  $sha256"
  echo "  sqlite3.c as released SHA-256 $sha256_c_released"
  echo "  sqlite3.h as released SHA-256 $sha256_h_released"
  echo "  shell.c as released SHA-256 $sha256_shell_released"
  if [[ -n $patch_lines ]]; then
    echo "They are carried with these changes and no other, each a check-in of SQLite's own that no release had when it"
    echo "was taken, as a patch of Sources/CSQLite/patches whose head says what it mends, applied in this order. The"
    echo "source id above, which sqlite3_sourceid() and sqlite_source_id() give, names the release alone:"
    printf '%s' "$patch_lines"
  else
    echo "They are carried as released, with no patch:"
  fi
  echo "  sqlite3.c SHA-256 $sha256_c"
  echo "  sqlite3.h SHA-256 $sha256_h"
  echo "  shell.c SHA-256 $sha256_shell"
  echo "  taken $today by scripts/update-sqlite.sh"
  echo
  sed -n '/^SQLite is in the public domain/,$p' "$notice"
} >"$carried/NOTICE"

pinned=$root/Tests/OneSQLiteTests/Pinned.swift
had=$([[ ! -e $pinned ]] || sed -n 's/^let pinnedVersion = "\(.*\)"$/\1/p' "$pinned")
copying=true
for file in "${written[@]}"; do cp "$carried/$file" "$root/$file"; done
copying=
if [[ $had == "$version" ]]; then
  echo "SQLite $version ($released), SHA3-256 $sha3, was vendored already: its files are written again, in ${SECONDS} s:" \
    "run one-gate test where git status shows a change"
else
  echo "vendored SQLite $version ($released), SHA3-256 $sha3, where ${had:-no release} was, in ${SECONDS} s:" \
    "run one-gate test, whose tests say what it changed"
fi
