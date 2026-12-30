#!/bin/bash
# One command for the whole test suite: engine (Python unittest) + Swift
# side (swift test + CLI test subcommands) + frontmatter cross-check (PyYAML).
# Any failure → non-zero exit. (UI-logic cases are migrating from the kbtest
# CLI subcommand back to Tests/NotchDropTests; both run until that's done.)
set -u
cd "$(dirname "$0")/.."
FAILS=0

run() {
  echo "== $*"
  "$@" || { echo "   ^^ FAILED"; FAILS=1; }
}

echo "== swift build"
swift build 2>&1 | grep -E "error|warning" | grep -v "ld: warning" && FAILS=1
swift build >/dev/null 2>&1 || FAILS=1

run swift test

run ./scripts/test_engine.sh
for t in libtest indextest vectortest pipelinetest rebuildtest fix4test searchtest asktest reviewtest cleanuptest concurrencytest calibrationtest supervisortest kbtest; do
  run .build/debug/NotchDrop "$t"
done
run python3 scripts/check_frontmatter.py /tmp/notchdrop-pipelinetest-lib


# Performance bench (step 2d.5 C): the 300ms target is a production target —
# measure it against the release build (a debug build's unoptimized scalar
# loops are ~10× slower on the 100k×768 matrix).
echo "== swift build -c release (searchbench)"
swift build -c release 2>&1 | grep -E "error|warning" | grep -v "ld: warning" && FAILS=1
swift build -c release >/dev/null 2>&1 || FAILS=1
run .build/release/NotchDrop searchbench

# Step 2f fix §2 acceptance: duplicates at library scale (full build < 5s,
# incremental +10 docs < 200ms, concurrent-search p95 reported).
run .build/release/NotchDrop dupbench --dir /tmp/notchdrop-dupbench-lib

# Step 2f fix §4 deliverable: kbprof on a freshly seeded 10k×768 library —
# refreshCounts cold/warm end-to-end, one search's main-thread slice, and
# the scroll primitives (200KB body parse + citation lookup + browse page 2).
run .build/release/NotchDrop kbprof --dir /tmp/notchdrop-kbprof-lib --seed 10000

# Step 2e fix 4: the KB automation hooks (NOTCH_KB_* / NOTCH_OPEN_KB) are
# DEBUG-only — a release binary must not contain them.
echo "== release build: no NOTCH_KB_ hooks"
if [ ! -f .build/release/NotchDrop ]; then
  echo "   ^^ FAILED: release binary missing"
  FAILS=1
elif strings .build/release/NotchDrop | grep -q "NOTCH_KB_"; then
  echo "   ^^ FAILED: release binary contains NOTCH_KB_ hooks"
  FAILS=1
else
  echo "OK"
fi

if [ "$FAILS" -eq 0 ]; then echo "TEST_ALL OK"; else echo "TEST_ALL FAILURES"; fi
exit "$FAILS"