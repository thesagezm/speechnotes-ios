#!/usr/bin/env bash
# The LOCAL package gate: the Linux-compatible, pure-logic subset of the
# SpeechLogic package, built and tested in a throwaway swift:6.0 container.
#
# WHY this exists. This box has no Xcode, so the app target cannot be
# compiled here — CI is that gate. But most of the package's unit-tested
# logic (the parsers, mappers and sanitizers that carry the app's rules) is
# pure Foundation and CAN be compiled and tested on Linux. This keeps
# exactly those files, so the rules get a local answer between CI runs.
#
# WHY it is in the repo. It used to live in /tmp, where it was lost every
# time the machine was cleaned — and every handoff then pointed at a file
# that no longer existed.
#
# WHAT IT DOES NOT COVER, stated plainly: it cannot type-check UIKit, and
# it does not run the test files that need Apple frameworks (the zip reader
# needs Compression, so EpubTests never runs here). A green gate is a
# pre-filter for CI, never a substitute for it.
#
# Usage:  bash Scripts/logic-subset-gate.sh
# Exit:   0 = the subset compiled, and every kept test class ran and passed.
#         1 = a test failed, a kept test class did not run, or swift test
#             skipped a target.
#         2 = refused to run: a KEEP name matches no file, or the prune did
#             not leave exactly the KEEP lists.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE="$REPO/Packages/SpeechLogic"
IMAGE="${GATE_IMAGE:-swift:6.0}"

# The pure-logic sources to keep, by file stem, and the test files to run.
# A test file is named <name>Tests.swift and holds the class <name>Tests.
#
# To widen the gate: add the test file to KEEP_TESTS and EVERY source it
# needs (directly or through another kept source) to KEEP_SOURCES. The build
# fails on a missing type, so nothing here can pass by omission — but a test
# file left off KEEP_TESTS is simply never run, which is the one mistake
# this script cannot see.
KEEP_SOURCES=(
  MathNotation
  MathCommands
  MarkdownSlashMenu
  MarkdownText
  MarkdownHTMLFragment
  HTMLEntities
  ProsePlanner
  SentenceChunker
  SelectionOffsetMapper
  PdfPageOffset
  SpeechSanitizer
  PaywallHeuristics
  ArticleSettle
  TextHash
  EpubTocParser
  FeedParser
)
KEEP_TESTS=(
  MarkdownText
  ProsePlanner
  SelectionOffsetMapper
  MarkdownSlashMenu
  PaywallHeuristics
  ArticleSettle
  InterstitialPage
  EpubTocParser
  FeedParser
)

# The file names the KEEP lists stand for.
keep_source_files=()
for name in "${KEEP_SOURCES[@]}"; do keep_source_files+=("$name.swift"); done
keep_test_files=()
for name in "${KEEP_TESTS[@]}"; do keep_test_files+=("${name}Tests.swift"); done

# ---- a loud pre-flight: every KEEP name must exist BEFORE anything is cut.
missing=0
for name in "${keep_source_files[@]}"; do
  [ -f "$PACKAGE/Sources/SpeechLogic/$name" ] || { echo "GATE: source not found: $name" >&2; missing=1; }
done
for name in "${keep_test_files[@]}"; do
  [ -f "$PACKAGE/Tests/SpeechLogicTests/$name" ] || { echo "GATE: test file not found: $name" >&2; missing=1; }
done
[ "$missing" -eq 0 ] || { echo "GATE: refusing to run — fix the KEEP lists in $0" >&2; exit 2; }

# ---- the subset package, in a scratch directory the container can write to.
# Package.swift is copied UNCHANGED: the real manifest already builds this
# subset on Linux. (An earlier version of this script generated a manifest
# of its own to leave COpus out. That was built on a wrong diagnosis — see
# the guard at the bottom — and a second manifest is one more thing that
# can quietly disagree with the package.)
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/pkg"
tar -C "$PACKAGE" --exclude=.build --exclude=.swiftpm -cf - . | tar -C "$WORK/pkg" -xf -

# ---- seed SPM's caches, so swift-cmark is fetched ONCE, ever.
# A fresh container starts with nothing, and `swift test` would clone
# swift-cmark on every run: minutes on a good network — and on a bad one it
# crawls at kilobytes a second, which is exactly how the first run of this
# script spent a quarter of an hour on line one. The package's own
# `.build` (untracked; left by any earlier local build) already holds the
# mirror and the checkout, so those two directories are carried forward and
# SPM resolves against them without the network.
seeded=0
if [ -d "$PACKAGE/.build/repositories" ]; then
  mkdir -p "$WORK/pkg/.build"
  cp -R "$PACKAGE/.build/repositories" "$WORK/pkg/.build/repositories"
  if [ -d "$PACKAGE/.build/checkouts" ]; then
    cp -R "$PACKAGE/.build/checkouts" "$WORK/pkg/.build/checkouts"
  fi
  seeded=1
  echo "GATE: SPM caches seeded from Packages/SpeechLogic/.build — no network needed"
else
  echo "GATE: no local SPM cache found — this run must fetch swift-cmark (needs the network)" >&2
fi

# Delete every .swift directly under $1 whose FILE NAME is not listed after
# it. File names, not stems: the first version of this script compared test
# files by stem against bare names ("MarkdownText" vs "MarkdownTextTests"),
# deleted all six kept test files, and left an EMPTY test target.
prune() {
  local dir="$1"; shift
  local keep=" $* "
  local file name
  for file in "$dir"/*.swift; do
    name="$(basename "$file")"
    case "$keep" in
      *" $name "*) ;;
      *) rm "$file" ;;
    esac
  done
}
prune "$WORK/pkg/Sources/SpeechLogic" "${keep_source_files[@]}"
prune "$WORK/pkg/Tests/SpeechLogicTests" "${keep_test_files[@]}"

# ---- the prune must leave exactly what was asked for.
# An empty target is not an error on Linux — SwiftPM classes a module with
# no Swift sources as a C module, drops it from the test run with ONE
# warning line ("ignoring target 'SpeechLogicTests' … C language in tests is
# not yet supported"; PackageBuilder.constructProducts), and `swift test`
# then exits 0 on the targets that are left. That is how a gate reports
# green without having run the tests it exists for, so the count is checked
# here and the warning is refused below.
count_swift() { find "$1" -maxdepth 1 -name '*.swift' | wc -l; }
left="$(count_swift "$WORK/pkg/Sources/SpeechLogic")"
[ "$left" -eq "${#keep_source_files[@]}" ] || { echo "GATE: expected ${#keep_source_files[@]} kept sources, the scratch tree has $left" >&2; exit 2; }
left="$(count_swift "$WORK/pkg/Tests/SpeechLogicTests")"
[ "$left" -eq "${#keep_test_files[@]}" ] || { echo "GATE: expected ${#keep_test_files[@]} kept test files, the scratch tree has $left" >&2; exit 2; }

echo "GATE: ${#keep_source_files[@]} sources, ${#keep_test_files[@]} test files, in $IMAGE"
LOG="$WORK/swift-test.log"
# `--skip-update`, only when the mirror was seeded. SPM refreshes a cached
# mirror that is more than a day old — a network round trip the seed exists
# to avoid, and on a bad connection that refresh crawls for a quarter of an
# hour on line one. With the mirror present the pin resolves locally.
SPM_FLAGS=()
[ "$seeded" -eq 1 ] && SPM_FLAGS+=(--skip-update)
# The container runs AS THE HOST USER, with a HOME inside the scratch
# directory. As root it left root-owned files in the mirror, and the trap
# that removes the scratch directory could not remove them. /etc/passwd and
# /etc/group ride along read-only so the uid resolves to a name.
mkdir -p "$WORK/pkg/.home"
start="$SECONDS"
set +e
docker run --rm \
  --user "$(id -u):$(id -g)" -e HOME=/pkg/.home \
  -v /etc/passwd:/etc/passwd:ro -v /etc/group:/etc/group:ro \
  -v "$WORK/pkg":/pkg -w /pkg \
  "$IMAGE" swift test ${SPM_FLAGS[@]+"${SPM_FLAGS[@]}"} 2>&1 | tee "$LOG"
status=$?
set -e
elapsed=$(( SECONDS - start ))

# ---- a skipped test target is a failure, whatever the exit code says.
if grep -q "ignoring target" "$LOG"; then
  echo "GATE: NOT green — swift test SKIPPED a test target (see the warning above):" >&2
  grep "ignoring target" "$LOG" >&2 || true
  exit 1
fi

# ---- what ran, PER TEST BUNDLE, then the total.
# There is one "All tests" summary per bundle. Report every one: the last
# alone lets a bundle that never ran disappear. (The first version also
# matched the "started" line and counted the first test class twice — 78
# for 67.)
bundles="$(awk "/Test Suite 'All tests' (passed|failed) at/ {grab=1; next} grab && /Executed [0-9]+ tests/ {print; grab=0}" "$LOG")"
if [ -z "$bundles" ]; then
  echo "GATE: no XCTest summary at all — nothing ran. Read the log above." >&2
  exit 1
fi
count="$(printf '%s\n' "$bundles" | wc -l)"
tests="$(printf '%s\n' "$bundles" | awk '{s+=$2} END {print s+0}')"
failures="$(printf '%s\n' "$bundles" | awk '{s+=$5} END {print s+0}')"

# ---- the guard that "green" needs: the tests this gate is FOR must have
# executed. `swift test` exits 0 having run only part of the suite, so the
# exit status and the total are not enough — every kept test class has to
# appear in the log by name.
absent=0
for name in "${KEEP_TESTS[@]}"; do
  if ! grep -qF "Test Suite '${name}Tests'" "$LOG"; then
    echo "GATE: kept test class did NOT run: ${name}Tests" >&2
    absent=1
  fi
done

word=bundles; [ "$count" -eq 1 ] && word=bundle
echo "GATE: $tests tests, $failures failures, in $count test $word ($(( elapsed / 60 ))m$(( elapsed % 60 ))s)"
[ "$absent" -eq 0 ] || { echo "GATE: NOT green — a kept test class never ran" >&2; exit 1; }
[ "$status" -eq 0 ] || { echo "GATE: NOT green — swift test exited $status" >&2; exit "$status"; }
[ "$failures" -eq 0 ] || { echo "GATE: NOT green — $failures failing" >&2; exit 1; }
echo "GATE: GREEN — all ${#KEEP_TESTS[@]} kept test classes ran"
