#!/bin/bash
# Reject internal paths, bundled binaries and Apple-derived shader artifacts.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0

echo "== path scan"
if grep -RInE --exclude=sanitize-check.sh '(/Users/|/home/|ruby-ci|ruby-lky|/private/var/tmp|127\.0\.0\.1|:7890|[Cc]:\\|[Dd]:\\)' \
    README.md LICENSE NOTICE .gitignore src shim tools examples scripts docs; then
  echo "FAIL: internal path or proxy string found" >&2
  fail=1
else
  echo "ok"
fi

echo "== binary / shader artifact scan"
if git ls-files | grep -E '\.(dylib|a|o|metallib|air|spv|p7sp|ppm|png|jpg|bundle|framework)(/|$)' ; then
  echo "FAIL: binary or Apple-derived artifact is tracked" >&2
  fail=1
else
  echo "ok"
fi

echo "== large tracked files"
if git ls-files -z | xargs -0 -r du -k 2>/dev/null | awk '$1 > 200 {print}' | grep . ; then
  echo "FAIL: tracked file over 200 KiB" >&2
  fail=1
else
  echo "ok"
fi

exit $fail