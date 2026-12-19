#!/usr/bin/env bash
# ============================================================
# server-guard ビルド (構文チェック + 静的解析 + テスト)
# 成果物は guard.sh そのものなので、ここでは検証を一括実行する。
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"

echo "== bash -n (構文チェック) =="
bash -n guard.sh
bash -n tests/run_tests.sh
for f in tests/stubs/*; do bash -n "$f"; done

echo "== shellcheck (あれば) =="
if command -v shellcheck >/dev/null 2>&1; then
  # ------------------------------------------------------------
  # info レベルの指摘 (SC2086 等) は既知のため warning 以上を失敗にする
  # ------------------------------------------------------------
  shellcheck -S warning guard.sh
else
  echo "shellcheck is not available; skipping"
fi

echo "== stub tests =="
./tests/run_tests.sh

echo "build OK: server-guard $(cat VERSION)"
