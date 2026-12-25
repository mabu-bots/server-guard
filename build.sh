#!/usr/bin/env bash
# 🧪 server-guard ビルド (構文チェック + 静的解析 + テスト)
# 成果物は guard.sh そのものなので、ここでは検証を一括実行する。
set -euo pipefail
cd "$(dirname "$0")"

echo "== bash -n (構文チェック) =="
bash -n guard.sh
bash -n tests/run_tests.sh
for f in tests/stubs/*; do bash -n "$f"; done

echo "== shellcheck =="
if command -v shellcheck >/dev/null 2>&1; then
  # ⚠️ info レベルの指摘 (SC2086 等) は既知のため warning 以上を失敗にする
  shellcheck -S warning guard.sh tests/run_tests.sh build.sh
elif [ "${REQUIRE_SHELLCHECK:-0}" = "1" ]; then
  # 🚫 CIでは静的解析を黙って飛ばさない
  echo "shellcheck が必要ですが見つかりません (REQUIRE_SHELLCHECK=1)" >&2
  exit 1
else
  echo "shellcheck is not available; skipping (REQUIRE_SHELLCHECK=1 で必須化)"
fi

echo "== version format =="
# 💡 VERSIONがX.Y.Z形式でないまま進むのを防ぐ
grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' VERSION

echo "== secret scan =="
# 🔐 検出値は表示せず場所と種別のみ報告する
if command -v python3 >/dev/null 2>&1; then
  python3 scripts/check-secrets.py
else
  echo "python3 is not available; secret scan skipped"
fi

echo "== stub tests =="
./tests/run_tests.sh

echo "build OK: server-guard $(cat VERSION)"
