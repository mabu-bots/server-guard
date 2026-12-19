#!/usr/bin/env bash
# ============================================================
# 🛡️ server-guard: サーバー内蔵の自己監視と一次対処
#
# 各サーバー自身の cron から5分ごとに実行され、外部の監視が届かない
# 時間帯でも異常の検知・一次対処・Discord 通知までをサーバー内で
# 完結させるためのスクリプト。
#
# 監視は3層に分かれている:
# 第1層: Bot 内蔵ウォッチドッグ (READY 停滞を検知して自ら終了し、
# pm2 の自動再起動に委ねる)
# 第2層: このガード (プロセス停止・Discord 接続の喪失・リソース
# 異常・ログ肥大を検知し、pm2 再起動やログ切り捨てで一次
# 対処し、結果を Discord へ通知する)
# 第3層: 外部の定期監視 (全体の俯瞰報告と二次対応)
#
# 正常時は Discord へ何も送らない (ローカルの guard.log にだけ残す)。
# 通知するのは異常・対処があったときと、ステータスボードの更新だけ。
# Webhook URL は同ディレクトリの webhook.txt (chmod 600) から読む。
#
# 任意の利用者向けお知らせ: public_webhook.txt (chmod 600) に別の
# Webhook URL を置くと、利用者が見られるチャンネルへ「何が使えない
# か」だけを平易な文面で速報する (専門用語・エラーコードは出さない)。
# 自動対処で短時間に直る障害は出さず、続いた場合だけ1回出し、
# 直ったら復旧を1回だけ出す。現在は ROLE=p1228 のみ対応。
#
# 環境変数:
# SERVER_GUARD_ROLE           "bots" / "p1228" (既定: bots)
# SERVER_GUARD_DRY_RUN        "1" で対処を実行せず記録だけにする
# SERVER_GUARD_DIR            配置ディレクトリ (既定: /root/server-guard)
# SERVER_GUARD_NOTICE_FAIL_RUNS 利用者向けお知らせまでの連続失敗回数 (既定: 2)
# SERVER_GUARD_DISK_ALERT_PCT ディスク使用率の通知閾値 % (既定: 85)
# SERVER_GUARD_MEM_ALERT_PCT  メモリ空き率の通知閾値 % (既定: 10)
# SERVER_GUARD_SWAP_ALERT_PCT スワップ使用率の通知閾値 % (既定: 50)
# SERVER_GUARD_PM2_LOG_DIR    pm2 ログの置き場所 (既定: /root/.pm2/logs)
# SERVER_GUARD_BIN_DIR        設定時のみ PATH の先頭に足す (テスト用)
# ============================================================
set -uo pipefail
export HOME=/root
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# ------------------------------------------------------------
# 📌 テスト用シーム: スタブコマンドで挙動を検証するときだけ使う。
# 未設定なら本番どおり固定 PATH のみで動く。
# ------------------------------------------------------------
if [ -n "${SERVER_GUARD_BIN_DIR:-}" ]; then
  export PATH="$SERVER_GUARD_BIN_DIR:$PATH"
fi

GUARD_DIR="${SERVER_GUARD_DIR:-/root/server-guard}"
STATE_FILE="$GUARD_DIR/state.tsv"
LOG_FILE="$GUARD_DIR/guard.log"
WEBHOOK_FILE="$GUARD_DIR/webhook.txt"
PUBLIC_WEBHOOK_FILE="$GUARD_DIR/public_webhook.txt"
NOTICE_FAIL_RUNS="${SERVER_GUARD_NOTICE_FAIL_RUNS:-2}" # 利用者向けお知らせを出すまでの連続失敗回数 (5分間隔で2回≒10分)
ROLE="${SERVER_GUARD_ROLE:-bots}"
DRY_RUN="${SERVER_GUARD_DRY_RUN:-0}"
HOST="$(hostname)"

# -------------------------------------------------------
# 閾値 (一部は環境変数で上書き可能。アラート経路の検証用)
# -------------------------------------------------------
DISK_ALERT_PCT="${SERVER_GUARD_DISK_ALERT_PCT:-85}"        # ディスク使用率 (%) 以上で通知
MEM_AVAIL_ALERT_PCT="${SERVER_GUARD_MEM_ALERT_PCT:-10}"    # メモリ available (%) 未満で通知
SWAP_ALERT_PCT="${SERVER_GUARD_SWAP_ALERT_PCT:-50}"        # スワップ使用率 (%) 以上で通知
PM2_LOG_DIR="${SERVER_GUARD_PM2_LOG_DIR:-/root/.pm2/logs}" # 肥大チェックの対象
LOG_TRUNCATE_BYTES=$((200 * 1024 * 1024))                  # pm2ログの切り捨て上限
RESTART_COOLDOWN_SEC=1800                                  # 同一プロセスの再起動は30分に1回まで
CONN_FAIL_THRESHOLD=2                                      # Discord接続なしが2回連続 (≒10分) で再起動
MIN_UPTIME_SEC=180                                         # 起動直後は接続チェックをしない

mkdir -p "$GUARD_DIR"
# ------------------------------------------------------------
# 🔒 多重起動の防止: ロックが取れなければ前回がまだ動いているので何もしない
# ------------------------------------------------------------
exec 9>"$GUARD_DIR/guard.lock"
flock -n 9 || exit 0

now=$(date +%s)
EVENTS=()
BOARD_LINES=()
SEVERE=0
declare -A TROUBLE=()

log() { echo "$(date '+%F %T') $*" >>"$LOG_FILE"; }

# ------------------------------------------------------------
# 状態ファイル (プロセス名 -> 最終再起動時刻 / 接続なし連続回数)
# ------------------------------------------------------------
declare -A LAST_RESTART=() CONN_FAILS=()
if [ -f "$STATE_FILE" ]; then
  while IFS=$'\t' read -r n lr cf; do
    if [ -n "$n" ]; then
      LAST_RESTART[$n]=${lr:-0}
      CONN_FAILS[$n]=${cf:-0}
    fi
  done <"$STATE_FILE"
fi
save_state() {
  : >"$STATE_FILE.tmp"
  local n
  for n in $(printf '%s\n' "${!LAST_RESTART[@]}" "${!CONN_FAILS[@]}" | sort -u); do
    [ -z "$n" ] && continue
    echo -e "$n\t${LAST_RESTART[$n]:-0}\t${CONN_FAILS[$n]:-0}" >>"$STATE_FILE.tmp"
  done
  mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# --------------------------------------------------
# pm2 プロセス一覧 (必要な項目だけを TSV で取り出す)
# --------------------------------------------------
pm2_snapshot() {
  pm2 jlist 2>/dev/null | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for p in data:
    env = p.get("pm2_env", {})
    print("\t".join([
        p.get("name", ""),
        str(env.get("status", "")),
        str(p.get("pid", "")),
        str(env.get("pm_uptime", 0)),
        str(p.get("monit", {}).get("memory", 0)),
    ]))
'
}

# ------------------------------------------------------------
# 再起動 (クールダウン付き)
# 対処した事実は呼び出し元があとで参照できるよう TROUBLE に残す
# (利用者向けお知らせの判定に使う)。
# ------------------------------------------------------------
guard_restart() {
  local name="$1" reason="$2"
  TROUBLE[$name]=1
  local last=${LAST_RESTART[$name]:-0}
  if [ $((now - last)) -lt $RESTART_COOLDOWN_SEC ]; then
    log "skip restart: $name (cooldown) reason=$reason"
    return
  fi
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY-RUN would restart: $name reason=$reason"
    EVENTS+=("🔍 [dry-run] $name を再起動するはずでした: $reason")
    LAST_RESTART[$name]=$now
    return
  fi
  log "restart: $name reason=$reason"
  if pm2 restart "$name" >/dev/null 2>&1; then
    LAST_RESTART[$name]=$now
    EVENTS+=("🛠️ $name を再起動しました: $reason")
  else
    SEVERE=1
    EVENTS+=("❌ $name の再起動に失敗しました: $reason")
  fi
}

# ============================================================
# 1. プロセス状態と Discord 接続
# Discord への確立済み接続 (リモート :443) を pid ごとに数える。
# ⚠️ ss の列位置は環境でずれるため、列ではなく「:443 の直後に users:」
# という行全体のパターンで判定する (ピア列の直後がプロセス列になる
# 性質を使う)。
# ============================================================
declare -A CONNS=()
while read -r pid; do
  [ -n "$pid" ] && CONNS[$pid]=$((${CONNS[$pid]:-0} + 1))
done < <(ss -tnp state established 2>/dev/null | grep -E ':443[[:space:]]+users:' | grep -oP 'pid=\K[0-9]+')

# ----------------------------------------------------------
# Discord 接続を持たないのが正常なプロセス (p1228 の音声/AI)
# ----------------------------------------------------------
NO_CONN_CHECK=""
[ "$ROLE" = "p1228" ] && NO_CONN_CHECK=" voicevox llama "

while IFS=$'\t' read -r name status pid uptime_ms mem_bytes; do
  [ -z "$name" ] && continue
  # ------------------------------------------------------------
  # ignore.txt に名前があるプロセスは意図的に止めているものとして扱う
  # ------------------------------------------------------------
  if [ -f "$GUARD_DIR/ignore.txt" ] && grep -qx "$name" "$GUARD_DIR/ignore.txt"; then
    BOARD_LINES+=("⚪ $name — 対象外 (停止中)")
    continue
  fi
  mem_mb=$(awk -v b="${mem_bytes:-0}" 'BEGIN { printf "%.0f", b / 1048576 }')
  if [ "$status" != "online" ]; then
    SEVERE=1
    BOARD_LINES+=("🔴 $name — $status")
    guard_restart "$name" "pm2 status=$status"
    continue
  fi
  BOARD_LINES+=("🟢 $name — online · ${mem_mb}MB")
  # ---------------------------------------------
  # 接続チェック (対象外プロセスと起動直後は除く)
  # ---------------------------------------------
  case "$NO_CONN_CHECK" in *" $name "*) continue ;; esac
  uptime_sec=$((now - ${uptime_ms:-0} / 1000))
  [ "$uptime_sec" -lt $MIN_UPTIME_SEC ] && continue
  conns=${CONNS[${pid:-0}]:-0}
  if [ "$conns" -ge 1 ]; then
    CONN_FAILS[$name]=0
  else
    CONN_FAILS[$name]=$((${CONN_FAILS[$name]:-0} + 1))
    log "no discord connection: $name pid=$pid count=${CONN_FAILS[$name]}"
    if [ "${CONN_FAILS[$name]}" -ge $CONN_FAIL_THRESHOLD ]; then
      CONN_FAILS[$name]=0
      guard_restart "$name" "Discord への確立済み接続が ${CONN_FAIL_THRESHOLD} 回連続で確認できない"
    fi
  fi
done < <(pm2_snapshot)

# ========================================================
# 2. リソース (通知のみ。再起動では直らないため対処しない)
# ========================================================
disk_pct=$(df -P / | awk 'NR==2 {gsub(/%/,"",$5); print $5}')
if [ "${disk_pct:-0}" -ge $DISK_ALERT_PCT ]; then
  EVENTS+=("💾 ディスク使用率が ${disk_pct}% です (閾値 ${DISK_ALERT_PCT}%)")
fi
read -r mem_total mem_avail swap_total swap_used <<<"$(free -m | awk '
  /^Mem:/  {mt=$2; ma=$7}
  /^Swap:/ {st=$2; su=$3}
  END {print mt, ma, st, su}')"
if [ "${mem_total:-0}" -gt 0 ]; then
  avail_pct=$((mem_avail * 100 / mem_total))
  if [ "$avail_pct" -lt $MEM_AVAIL_ALERT_PCT ]; then
    EVENTS+=("🧠 メモリ空きが ${avail_pct}% しかありません (${mem_avail}MB / ${mem_total}MB)")
  fi
fi
if [ "${swap_total:-0}" -gt 0 ]; then
  swap_pct=$((swap_used * 100 / swap_total))
  if [ "$swap_pct" -ge $SWAP_ALERT_PCT ]; then
    EVENTS+=("💱 スワップ使用率が ${swap_pct}% です (${swap_used}MB / ${swap_total}MB)")
  fi
fi

# ============================================================
# 3. pm2 ログの肥大対策 (過去に 4.6GB まで膨らんだ事故の再発防止)
# ============================================================
for f in "$PM2_LOG_DIR"/*.log; do
  [ -f "$f" ] || continue
  size=$(stat -c %s "$f" 2>/dev/null || echo 0)
  if [ "$size" -gt $LOG_TRUNCATE_BYTES ]; then
    size_mb=$((size / 1024 / 1024))
    if [ "$DRY_RUN" = "1" ]; then
      log "DRY-RUN would truncate: $f (${size_mb}MB)"
      EVENTS+=("🔍 [dry-run] 肥大したログ $f (${size_mb}MB) を切り捨てるはずでした")
    else
      truncate -s 0 "$f"
      log "truncated oversized log: $f (${size_mb}MB)"
      EVENTS+=("✂️ 肥大したログ $f (${size_mb}MB) を切り捨てました")
    fi
  fi
done

# ===============================================
# 4. p1228 専用: VOICEVOX / ローカルAI の応答確認
# ===============================================
if [ "$ROLE" = "p1228" ]; then
  vv=$(curl -s -m 5 http://127.0.0.1:50021/version 2>/dev/null || true)
  case "$vv" in
    *'"0.26.1"'*) : ;;
    *)
      EVENTS+=("🔊 VOICEVOX が応答しません (version: ${vv:-無応答})")
      guard_restart "voicevox" "VOICEVOX /version 無応答"
      ;;
  esac
  lh=$(curl -s -m 5 http://127.0.0.1:8080/health 2>/dev/null || true)
  case "$lh" in
    *'"status":"ok"'*) : ;;
    *)
      EVENTS+=("🤖 ローカルAI (llama) が応答しません (health: ${lh:-無応答})")
      guard_restart "llama" "llama /health 無応答"
      ;;
  esac
fi

save_state

# =============================================
# 5. 通知 (異常・対処があった時だけ Discord へ)
# =============================================
if [ ${#EVENTS[@]} -gt 0 ]; then
  log "events: ${EVENTS[*]}"
  if [ -s "$WEBHOOK_FILE" ]; then
    webhook=$(cat "$WEBHOOK_FILE")
    payload=$(EVENTS_JOINED="$(printf '%s\n' "${EVENTS[@]}")" HOST_NAME="$HOST" SEVERE="$SEVERE" python3 -c '
import json, os
color = 15158332 if os.environ.get("SEVERE") == "1" else 15105570
title = "🛡️ [" + os.environ.get("HOST_NAME", "server") + "] server-guard 通知"
embed = {
    "title": title,
    "description": os.environ.get("EVENTS_JOINED", ""),
    "color": color,
    "footer": {"text": "server guard"},
}
print(json.dumps({"username": "サーバー監視", "embeds": [embed]}))
')
    curl -s -m 10 -H "Content-Type: application/json" --data "$payload" "$webhook" >/dev/null 2>&1 ||
      log "webhook post failed"
  else
    log "webhook not configured; events only logged"
  fi
fi

# ============================================================
# 6. ステータスボードの同期 (Webhook メッセージを再投稿)
# 監視チャンネルに1サーバー1枚のボードを置き、毎回「新規投稿してから
# 前回のボードを削除する」ことで、ボードが常にチャンネルの最下部に
# 来るようにする。異常通知 (5.) はこれとは別に新規投稿する。
# 現在のボードのメッセージ ID は board_message_id に保存し、次回は
# その ID を削除対象にする。削除に失敗しても次回以降に残りを消す
# ため、ボードが2枚以上たまることはない (最大で一時的に2枚)。
# ============================================================
BOARD_ID_FILE="$GUARD_DIR/board_message_id"
if [ "$DRY_RUN" = "1" ]; then
  log "DRY-RUN skip status board sync"
elif [ -s "$WEBHOOK_FILE" ]; then
  webhook=$(cat "$WEBHOOK_FILE")
  board_color=5763719
  if [ "$SEVERE" = "1" ]; then
    board_color=15158332
  elif [ ${#EVENTS[@]} -gt 0 ]; then board_color=15105570; fi
  summary="💾 ディスク ${disk_pct:-?}% · 🧠 メモリ空き ${avail_pct:-?}% · 🔄 最終確認 $(date '+%Y-%m-%d %H:%M:%S')"
  board_payload=$(BOARD_JOINED="$(printf '%s\n' "${BOARD_LINES[@]}")" SUMMARY="$summary" HOST_NAME="$HOST" BOARD_COLOR="$board_color" python3 -c '
import json, os
embed = {
    "title": "📊 [" + os.environ.get("HOST_NAME", "server") + "] ステータスボード",
    "description": os.environ.get("SUMMARY", "") + "\n" + os.environ.get("BOARD_JOINED", ""),
    "color": int(os.environ.get("BOARD_COLOR", "5763719")),
    "footer": {"text": "server guard · 5分ごとに自動更新"},
}
print(json.dumps({"embeds": [embed]}))
')
  old_id=""
  [ -f "$BOARD_ID_FILE" ] && old_id=$(cat "$BOARD_ID_FILE")
  resp=$(curl -s -m 10 -H "Content-Type: application/json" --data "$board_payload" "$webhook?wait=true")
  new_id=$(RESP="$resp" python3 -c '
import json, os
try:
    print(json.loads(os.environ.get("RESP", "")).get("id", ""))
except Exception:
    print("")
')
  if [ -n "$new_id" ]; then
    echo "$new_id" >"$BOARD_ID_FILE"
    log "status board posted: message $new_id"
    if [ -n "$old_id" ] && [ "$old_id" != "$new_id" ]; then
      dcode=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -X DELETE "$webhook/messages/$old_id")
      if [ "$dcode" != "204" ] && [ "$dcode" != "404" ]; then
        log "status board delete of old message failed: HTTP $dcode"
      fi
    fi
  else
    log "status board post failed"
  fi
fi

# ============================================================
# 7. 利用者向けお知らせ (速報文面、専門用語なし)
# 5. の通知は管理者向け (技術情報)。こちらは利用者が見られる
# チャンネル向けに、「何が使えないか」だけを平易な文面で知らせる。
# public_webhook.txt が無いサーバーでは何もしない。
# 対処で短時間に直る障害は出さず、NOTICE_FAIL_RUNS 回連続で
# 失敗したら1回だけ出し、復旧したら復旧を1回だけ出す。
# ============================================================
NOTICE_STATE_FILE="$GUARD_DIR/notice_state.tsv"
if [ "$ROLE" = "p1228" ] && [ -s "$PUBLIC_WEBHOOK_FILE" ]; then
  declare -A N_FAILS=() N_ACTIVE=() N_SINCE=()
  if [ -f "$NOTICE_STATE_FILE" ]; then
    while IFS=$'\t' read -r nf_key nf_v na_v ns_v; do
      if [ -n "$nf_key" ]; then
        N_FAILS[$nf_key]=${nf_v:-0}
        N_ACTIVE[$nf_key]=${na_v:-0}
        N_SINCE[$nf_key]=${ns_v:-0}
      fi
    done <"$NOTICE_STATE_FILE"
  fi
  # ------------------------------------------------------------
  # お知らせの「発生日時」用に epoch 秒を日本時間の文字列へ整える
  # ------------------------------------------------------------
  fmt_jst() {
    local epoch="$1"
    case "$epoch" in '' | *[!0-9]*) epoch=$(date +%s) ;; esac
    TZ=Asia/Tokyo date -d "@$epoch" +'%Y年%-m月%-d日 %H:%M'
  }
  # --------------------------------------------------------
  # 機能ごとの障害有無 (TROUBLE は guard_restart が立てた印)
  # --------------------------------------------------------
  feature_down() {
    case "$1" in
      bot) [ -n "${TROUBLE[p1228 - java]:-}" ] ;;
      voicevox) [ -n "${TROUBLE[voicevox]:-}" ] ;;
      ai) [ -n "${TROUBLE[llama]:-}" ] ;;
      *) return 1 ;;
    esac
  }
  # ------------------------------------------------------------
  # 機能ごとの固定文面 (専門用語・エラーコードなし)。お知らせ本文は
  # 「発生日時」「障害影響範囲」「対応状況」の3項目で構成する
  # (2026-12-09 の利用者決定。夜凪鯖ローンチ時の文面仕様)。
  # ------------------------------------------------------------
  feature_texts() {
    case "$1" in
      bot)
        DOWN_TITLE="【不具合のお知らせ】Botが止まっています"
        UP_TITLE="【復旧のお知らせ】Botが使えるようになりました"
        IMPACT="星燈・言ノ葉・紡言の全機能（コマンドと読み上げ）が使えません"
        ;;
      voicevox)
        DOWN_TITLE="【不具合のお知らせ】読み上げが使えません"
        UP_TITLE="【復旧のお知らせ】読み上げが使えるようになりました"
        IMPACT="文章の読み上げ（声）のみが使えません。Botの他の機能は使えます"
        ;;
      ai)
        DOWN_TITLE="【不具合のお知らせ】AI機能が使えません"
        UP_TITLE="【復旧のお知らせ】AI機能が使えるようになりました"
        IMPACT="/ai のAI応答のみが使えません。Botの他の機能は使えます"
        ;;
    esac
  }
  # ------------------------------------------------------------
  # $1=タイトル $2=色 $3=発生日時(epoch) $4=障害影響範囲 $5=対応状況
  # ------------------------------------------------------------
  post_public() {
    local payload
    payload=$(P_TITLE="$1" P_COLOR="$2" P_SINCE="$(fmt_jst "$3")" P_IMPACT="$4" P_STATUS="$5" python3 -c '
import json, os
embed = {
    "title": os.environ.get("P_TITLE", ""),
    "color": int(os.environ.get("P_COLOR", "15158332")),
    "fields": [
        {"name": "発生日時", "value": os.environ.get("P_SINCE", "")},
        {"name": "障害影響範囲", "value": os.environ.get("P_IMPACT", "")},
        {"name": "対応状況", "value": os.environ.get("P_STATUS", "")},
    ],
    "footer": {"text": "自動お知らせ"},
}
print(json.dumps({"username": "サーバーお知らせ", "embeds": [embed]}))
')
    if [ "$DRY_RUN" = "1" ]; then
      log "DRY-RUN public notice: $1"
    else
      curl -s -m 10 -H "Content-Type: application/json" --data "$payload" "$(cat "$PUBLIC_WEBHOOK_FILE")" >/dev/null 2>&1 ||
        log "public webhook post failed"
    fi
  }
  for f in bot voicevox ai; do
    feature_texts "$f"
    if feature_down "$f"; then
      if [ "${N_FAILS[$f]:-0}" = "0" ]; then N_SINCE[$f]=$(date +%s); fi
      N_FAILS[$f]=$((${N_FAILS[$f]:-0} + 1))
      if [ "${N_FAILS[$f]}" -ge "$NOTICE_FAIL_RUNS" ] && [ "${N_ACTIVE[$f]:-0}" = "0" ]; then
        post_public "$DOWN_TITLE" 15158332 "${N_SINCE[$f]:-0}" "$IMPACT" "復旧作業中です。復旧までしばらくお待ちください。ご不便をおかけします。"
        N_ACTIVE[$f]=1
        log "public notice posted: $f down"
      fi
    else
      if [ "${N_ACTIVE[$f]:-0}" = "1" ]; then
        post_public "$UP_TITLE" 5763719 "${N_SINCE[$f]:-0}" "$IMPACT" "復旧しました（復旧日時: $(fmt_jst "$(date +%s)"))。ご不便をおかけしました。"
        log "public notice posted: $f recovered"
      fi
      N_FAILS[$f]=0
      N_ACTIVE[$f]=0
      N_SINCE[$f]=0
    fi
  done
  : >"$NOTICE_STATE_FILE.tmp"
  for f in bot voicevox ai; do
    echo -e "$f\t${N_FAILS[$f]:-0}\t${N_ACTIVE[$f]:-0}\t${N_SINCE[$f]:-0}" >>"$NOTICE_STATE_FILE.tmp"
  done
  mv "$NOTICE_STATE_FILE.tmp" "$NOTICE_STATE_FILE"
fi
