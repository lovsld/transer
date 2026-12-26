#!/bin/bash
# One command for the whole test suite: engine (Python unittest) + Swift
# side (CLI test subcommands) + frontmatter cross-check (PyYAML).
# Any failure → non-zero exit. (swift test has no test target yet; the
# CLI subcommands are the test suite until they migrate.)
set -u
cd "$(dirname "$0")/.."
FAILS=0

echo "== swift build"
swift build 2>&1 | grep -E "error|warning" | grep -v "ld: warning" && FAILS=1
swift build >/dev/null 2>&1 || FAILS=1

run() {
  echo "== $*"
  "$@" || { echo "   ^^ FAILED"; FAILS=1; }
}

run ./scripts/test_engine.sh
for t in libtest indextest vectortest pipelinetest rebuildtest fix4test searchtest asktest reviewtest cleanuptest concurrencytest calibrationtest supervisortest; do
  run .build/debug/NotchDrop "$t"
done
run python3 scripts/check_frontmatter.py /tmp/notchdrop-pipelinetest-lib

# Step 2e: UI-logic tests via swift test (XCTest). The CLI suites above stay
# until migrated piece by piece (spec: 不要一次性迁移).
echo "== swift test (XCTest UI logic)"
swift test > /tmp/test_all_xctest.log 2>&1 && echo "XCTEST OK" || { echo "   ^^ FAILED"; FAILS=1; }
grep -E "Executed .* tests" /tmp/test_all_xctest.log | tail -2

# Performance bench (step 2d.5 C): the 300ms target is a production target —
# measure it against the release build (a debug build's unoptimized scalar
# loops are ~10× slower on the 100k×768 matrix).
echo "== swift build -c release (searchbench)"
swift build -c release 2>&1 | grep -E "error|warning" | grep -v "ld: warning" && FAILS=1
swift build -c release >/dev/null 2>&1 || FAILS=1
run .build/release/NotchDrop searchbench

if [ "$FAILS" -eq 0 ]; then echo "TEST_ALL OK"; else echo "TEST_ALL FAILURES"; fi
exit "$FAILS"