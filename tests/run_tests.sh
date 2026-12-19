#!/usr/bin/env bash
# ============================================================
# server-guard スタブテスト
# pm2 / ss / curl / df / free / hostname をスタブに差し替えて guard.sh を
# 実際に起動し、状態ファイル・ログ・(スタブ経由の) 投稿内容で挙動を
# 検証する。ネットワークにも実 pm2 にも触れない。
#
# 使い方: ./tests/run_tests.sh   (build.sh からも呼ばれる)
# ============================================================
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

ASSERTIONS=0
FAILURES=0
SCENARIOS=0
CASE_DIR=""

ok() { # ok <exit-code> <description>
  ASSERTIONS=$((ASSERTIONS + 1))
  if [ "$1" = "0" ]; then
    echo "  ok - $2"
  else
    FAILURES=$((FAILURES + 1))
    echo "  FAIL - $2  (case dir: $CASE_DIR)"
  fi
}
assert_contains() { # assert_contains <file> <fixed-string> <description>
  [ -f "$1" ] && grep -qF -- "$2" "$1"
  ok $? "$3"
}
assert_not_contains() { # assert_not_contains <file> <fixed-string> <description>
  if [ -f "$1" ] && grep -qF -- "$2" "$1"; then
    ok 1 "$3"
  else
    ok 0 "$3"
  fi
}
assert_absent() { # assert_absent <file> <description>
  [ ! -e "$1" ]
  ok $? "$2"
}
assert_eq() { # assert_eq <actual> <expected> <description>
  [ "$1" = "$2" ]
  ok $? "$3 (expected: $2, actual: $1)"
}
count_posts() { # count_posts <file> -> number of POST records
  if [ -f "$1" ]; then grep -c '^POST ' "$1" || true; else echo 0; fi
}
count_occurrences() { # count_occurrences <file> <fixed-string>
  if [ -f "$1" ]; then grep -oF -- "$2" "$1" | wc -l; else echo 0; fi
}

OLD_UPTIME_MS=$((($(date +%s) - 3600) * 1000))

setup_case() {
  SCENARIOS=$((SCENARIOS + 1))
  echo "scenario $SCENARIOS: $1"
  CASE_DIR=$(mktemp -d)
  export STUB_DIR="$CASE_DIR/stub"
  export GUARD_HOME="$CASE_DIR/guard"
  export PM2LOG="$CASE_DIR/pm2logs"
  mkdir -p "$STUB_DIR" "$GUARD_HOME" "$PM2LOG"
  # ------------------------------------------------------------
  # テスト用の偽 Webhook URL (実在しないドメイン。スタブが受けるだけ)
  # ------------------------------------------------------------
  printf 'https://example.invalid/admin-hook\n' >"$GUARD_HOME/webhook.txt"
}
teardown_case() {
  if [ -z "${KEEP_CASES:-}" ] && [ "$FAILURES" = "0" ]; then
    rm -rf "$CASE_DIR"
  fi
}
run_guard() {
  env SERVER_GUARD_DIR="$GUARD_HOME" \
    SERVER_GUARD_BIN_DIR="$ROOT/tests/stubs" \
    SERVER_GUARD_PM2_LOG_DIR="$PM2LOG" \
    STUB_DIR="$STUB_DIR" \
    "$@" bash "$ROOT/guard.sh"
}
proc_json() { # proc_json <name> <pid> <status> <uptime_ms> <mem_bytes>
  printf '{"name":"%s","pid":%s,"pm2_env":{"status":"%s","pm_uptime":%s},"monit":{"memory":%s}}' \
    "$1" "$2" "$3" "$4" "$5"
}
set_pm2() { printf '[%s]' "$1" >"$STUB_DIR/pm2_jlist.json"; }
ss_line() { # ss_line <pid>
  printf 'ESTAB 0 0 10.0.0.5:51000 142.250.0.1:443 users:(("node",pid=%s,fd=21))\n' "$1"
}
state_field() { # state_field <name> <column> -> state.tsv の値
  awk -F '\t' -v n="$1" -v c="$2" '$1 == n { print $c }' "$GUARD_HOME/state.tsv" 2>/dev/null
}

# ---------------------------------------
# S1: 正常時は通知しない (ボードだけ更新)
# ---------------------------------------
setup_case "healthy run stays silent"
set_pm2 "$(proc_json alpha 4242 online "$OLD_UPTIME_MS" 52428800)"
ss_line 4242 >"$STUB_DIR/ss_output.txt"
run_guard
assert_absent "$STUB_DIR/posts.log" "no admin/public posts when healthy"
assert_eq "$(count_posts "$STUB_DIR/board_posts.log")" "1" "status board posted once"
assert_eq "$(cat "$GUARD_HOME/board_message_id")" "900000000000000001" "board message id saved"
assert_not_contains "$GUARD_HOME/guard.log" "events:" "no events logged when healthy"
assert_not_contains "$STUB_DIR/calls.log" "pm2 restart" "no restart when healthy"
teardown_case

# --------------------------------
# S2: プロセス停止 → 再起動 + 通知
# --------------------------------
setup_case "stopped process is restarted and notified"
set_pm2 "$(proc_json alpha 0 errored "$OLD_UPTIME_MS" 0)"
: >"$STUB_DIR/ss_output.txt"
run_guard
assert_contains "$STUB_DIR/calls.log" "pm2 restart alpha" "restart attempted for stopped process"
assert_contains "$STUB_DIR/posts.log" "再起動しました" "admin notification mentions the restart"
assert_contains "$STUB_DIR/posts.log" "server-guard 通知" "admin notification has the guard title"
lr="$(state_field alpha 2)"
[ -n "$lr" ] && [ "$lr" != "0" ]
ok $? "last restart time recorded in state.tsv"
teardown_case

# ---------------------------------------------
# S3: 停止が続いても再通知しない (クールダウン)
# ---------------------------------------------
setup_case "still-down process does not re-notify during cooldown"
set_pm2 "$(proc_json alpha 0 errored "$OLD_UPTIME_MS" 0)"
: >"$STUB_DIR/ss_output.txt"
run_guard
posts_after_first="$(count_posts "$STUB_DIR/posts.log")"
run_guard
assert_eq "$(grep -c 'pm2 restart alpha' "$STUB_DIR/calls.log" || true)" "1" "restart not repeated during cooldown"
assert_eq "$(count_posts "$STUB_DIR/posts.log")" "$posts_after_first" "no duplicate notification while still down"
assert_contains "$GUARD_HOME/guard.log" "skip restart: alpha (cooldown)" "cooldown skip is logged"
teardown_case

# ---------------------------------------
# S4: Discord 接続なしが2回続いたら再起動
# ---------------------------------------
setup_case "missing Discord connection restarts on the second run"
set_pm2 "$(proc_json alpha 4242 online "$OLD_UPTIME_MS" 52428800)"
: >"$STUB_DIR/ss_output.txt"
run_guard
assert_not_contains "$STUB_DIR/calls.log" "pm2 restart" "no restart on first connection failure"
assert_eq "$(state_field alpha 3)" "1" "connection failure count is 1 after first run"
run_guard
assert_contains "$STUB_DIR/calls.log" "pm2 restart alpha" "restart on second consecutive connection failure"
assert_contains "$STUB_DIR/posts.log" "確立済み接続" "notification explains the connection loss"
assert_eq "$(state_field alpha 3)" "0" "connection failure count reset after restart"
teardown_case

# --------------------------
# S5: DRY_RUN では対処しない
# --------------------------
setup_case "dry-run records intentions but takes no action"
set_pm2 "$(proc_json alpha 0 errored "$OLD_UPTIME_MS" 0)"
: >"$STUB_DIR/ss_output.txt"
run_guard SERVER_GUARD_DRY_RUN=1
assert_not_contains "$STUB_DIR/calls.log" "pm2 restart" "no restart executed in dry-run"
assert_contains "$GUARD_HOME/guard.log" "DRY-RUN would restart: alpha" "dry-run intention is logged"
assert_contains "$STUB_DIR/posts.log" "再起動するはずでした" "dry-run event is still notified"
assert_absent "$STUB_DIR/board_posts.log" "status board is skipped in dry-run"
assert_contains "$GUARD_HOME/guard.log" "DRY-RUN skip status board sync" "board skip is logged"
teardown_case

# ------------------------------
# S6: ディスク閾値超過は通知のみ
# ------------------------------
setup_case "disk threshold only notifies"
set_pm2 "$(proc_json alpha 4242 online "$OLD_UPTIME_MS" 52428800)"
ss_line 4242 >"$STUB_DIR/ss_output.txt"
printf 'Filesystem     1024-blocks    Used Available Capacity Mounted on\n/dev/root         10000000 9200000    800000      92%% /\n' >"$STUB_DIR/df_output.txt"
run_guard
assert_contains "$STUB_DIR/posts.log" "ディスク使用率が 92% です" "disk alert notified with the actual percentage"
assert_not_contains "$STUB_DIR/calls.log" "pm2 restart" "no restart for a resource alert"
teardown_case

# ---------------------------------
# S7: 肥大した pm2 ログは切り捨てる
# ---------------------------------
setup_case "oversized pm2 log is truncated"
set_pm2 "$(proc_json alpha 4242 online "$OLD_UPTIME_MS" 52428800)"
ss_line 4242 >"$STUB_DIR/ss_output.txt"
truncate -s 201M "$PM2LOG/big-out.log"
run_guard
assert_eq "$(stat -c %s "$PM2LOG/big-out.log")" "0" "oversized log truncated to zero"
assert_contains "$STUB_DIR/posts.log" "切り捨てました" "truncation is notified"
assert_contains "$GUARD_HOME/guard.log" "truncated oversized log" "truncation is logged"
teardown_case

# ----------------------------------------
# S8: 利用者向けお知らせの状態機械 (p1228)
# ----------------------------------------
setup_case "public notices fire once on failure and once on recovery"
# ----------------------------------------------------------
# お知らせタイトルの期待値は guard.sh の固定文面から取り出す
# ----------------------------------------------------------
DOWN_VV=$(grep DOWN_TITLE= "$ROOT/guard.sh" | grep 読み上げ | head -1 | sed 's/.*DOWN_TITLE="//' | sed 's/"$//')
UP_VV=$(grep UP_TITLE= "$ROOT/guard.sh" | grep 読み上げ | head -1 | sed 's/.*UP_TITLE="//' | sed 's/"$//')
DOWN_ANY=$(printf '%s' "$DOWN_VV" | sed 's/読み上げ.*$//')
UP_ANY=$(printf '%s' "$UP_VV" | sed 's/読み上げ.*$//')
printf 'https://example.invalid/public-hook\n' >"$GUARD_HOME/public_webhook.txt"
set_pm2 "$(proc_json p1228-java 4242 online "$OLD_UPTIME_MS" 52428800),$(proc_json voicevox 5555 online "$OLD_UPTIME_MS" 104857600),$(proc_json llama 6666 online "$OLD_UPTIME_MS" 209715200)"
ss_line 4242 >"$STUB_DIR/ss_output.txt"
printf '{"status":"ok"}' >"$STUB_DIR/llama_response.txt"
# ----------------------------------------
# vv_response.txt が無い = VOICEVOX 無応答
# ----------------------------------------
run_guard SERVER_GUARD_ROLE=p1228
assert_eq "$(count_occurrences "$STUB_DIR/posts.log" "$DOWN_ANY")" "0" "no public notice on the first failure"
run_guard SERVER_GUARD_ROLE=p1228
assert_eq "$(count_occurrences "$STUB_DIR/posts.log" "$DOWN_VV")" "1" "down notice posted once after repeated failures"
assert_contains "$STUB_DIR/posts.log" "発生日時" "down notice carries 発生日時 field"
assert_contains "$STUB_DIR/posts.log" "障害影響範囲" "down notice carries 障害影響範囲 field"
assert_contains "$STUB_DIR/posts.log" "対応状況" "down notice carries 対応状況 field"
assert_contains "$STUB_DIR/posts.log" "読み上げ（声）のみ" "down notice impact text for voicevox"
run_guard SERVER_GUARD_ROLE=p1228
assert_eq "$(count_occurrences "$STUB_DIR/posts.log" "$DOWN_ANY")" "1" "down notice not repeated while still down"
printf '{"version":"0.26.1"}' >"$STUB_DIR/vv_response.txt"
run_guard SERVER_GUARD_ROLE=p1228
assert_eq "$(count_occurrences "$STUB_DIR/posts.log" "$UP_VV")" "1" "recovery notice posted once"
run_guard SERVER_GUARD_ROLE=p1228
assert_eq "$(count_occurrences "$STUB_DIR/posts.log" "$UP_ANY")" "1" "recovery notice not repeated"
assert_eq "$(awk -F '\t' '$1 == "voicevox" { print $2 "," $3}' "$GUARD_HOME/notice_state.tsv")" "0,0" "notice state reset after recovery"
teardown_case

# ----------------------------
# S9: ロック中は即座に終了する
# ----------------------------
setup_case "concurrent run exits silently while locked"
set_pm2 "$(proc_json alpha 4242 online "$OLD_UPTIME_MS" 52428800)"
ss_line 4242 >"$STUB_DIR/ss_output.txt"
flock "$GUARD_HOME/guard.lock" sleep 3 &
lock_pid=$!
sleep 0.3
run_guard
assert_absent "$STUB_DIR/posts.log" "no posts while another run holds the lock"
assert_absent "$STUB_DIR/board_posts.log" "no board sync while locked"
wait "$lock_pid"
teardown_case

echo
echo "scenarios: $SCENARIOS, assertions: $ASSERTIONS, failures: $FAILURES"
[ "$FAILURES" = "0" ]
