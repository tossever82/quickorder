#!/bin/bash
# 纯逻辑单测（不启动 App、不碰同花顺）
set -e -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/quickorder-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
swiftc -O -swift-version 5 -o "$TMP/qo_tests" \
  "$DIR/Tests/main.swift" \
  "$DIR/PureLogic.swift" \
  "$DIR/CurrentStock.swift" \
  "$DIR/OrderEngine.swift" \
  "$DIR/PureParsers.swift" \
  "$DIR/FillReader.swift" \
  "$DIR/QuoteFetcher.swift"
"$TMP/qo_tests"
