#!/usr/bin/env bash
#
# mysql-full-backup.sh - mysqldump でフルバックアップを取る
#
# 出力 (BACKUP_DIR/full/<日時>/):
#   dump.sql.gz   データベースのダンプ (InnoDB は --single-transaction でロックなし)
#   users.sql     ユーザーと権限 (CREATE USER / GRANT)
#   meta.txt      取得時刻、binlog の位置、GTID、サーバーのバージョンなど
#   SHA256SUMS    改ざん・破損チェック用のハッシュ
#
# 使い方: mysql-full-backup.sh -c /etc/mysql-backup/backup.conf
#
# Copyright (c) 2026 HegiKats. All rights reserved.

set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CONFIG=""
usage() {
  cat <<EOF
使い方: ${0##*/} -c CONFIG

  -c, --config FILE   設定ファイル (backup.conf.example を参照)
  -h, --help          ヘルプを表示
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--config) CONFIG="${2:?}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明なオプション: $1" ;;
  esac
done

load_config "${CONFIG}"
require_cmds mysql mysqldump gzip sha256sum
umask 077
acquire_lock full-backup

STAMP="$(date '+%Y%m%d-%H%M%S')"
FINAL_DIR="${BACKUP_DIR}/full/${STAMP}"
WORK_DIR="${BACKUP_DIR}/full/.${STAMP}.partial"
mkdir -p "${WORK_DIR}"
# 途中で失敗したら作りかけのディレクトリを消す
cleanup() { [[ -d "${WORK_DIR}" ]] && rm -rf "${WORK_DIR}"; }
trap cleanup EXIT

info "フルバックアップを開始します: ${FINAL_DIR}"
START_EPOCH="$(date +%s)"

# --- 対象データベース ---
if [[ -z "${DATABASES}" ]]; then
  DATABASES="$(mysql_q -e "SELECT schema_name FROM information_schema.schemata
    WHERE schema_name NOT IN ('mysql','sys','information_schema','performance_schema')
    ORDER BY schema_name" | tr '\n' ' ')"
fi
read -r -a DB_LIST <<<"${DATABASES}"
[[ ${#DB_LIST[@]} -gt 0 ]] || die "バックアップ対象のデータベースがありません"
info "対象: ${DB_LIST[*]}"

# --- サーバー情報 ---
SERVER_VERSION="$(mysql_q -e 'SELECT VERSION()')"
LOG_BIN="$(mysql_q -e 'SELECT @@log_bin')"
GTID_MODE="$(mysql_q -e 'SELECT @@gtid_mode' 2>/dev/null || echo OFF)"
[[ "${LOG_BIN}" == "1" ]] || warn "binlog が無効です。フルバックアップ時点にしか戻せません (ポイントインタイムリカバリ不可)"

# MySQL 8.0.26 以降は --source-data、それより前は --master-data
SOURCE_DATA_OPT="--source-data=2"
if ! grep -q -- '--source-data' <<<"$(mysqldump --help 2>/dev/null)"; then
  SOURCE_DATA_OPT="--master-data=2"
fi
DUMP_OPTS=(
  --single-transaction        # InnoDB を一貫性のある状態でロックせずに取得
  --quick
  --routines --events --triggers
  --hex-blob
  --default-character-set=utf8mb4
  --flush-logs                # 取得開始時に binlog を切り替え、復旧の起点をわかりやすくする
  --databases "${DB_LIST[@]}"
)
[[ "${LOG_BIN}" == "1" ]] && DUMP_OPTS=("${SOURCE_DATA_OPT}" "${DUMP_OPTS[@]}")
[[ "${GTID_MODE}" == "ON" ]] && DUMP_OPTS=(--set-gtid-purged=ON "${DUMP_OPTS[@]}")

# --- ダンプ ---
mysqldump --defaults-extra-file="${MYSQL_DEFAULTS_FILE}" "${DUMP_OPTS[@]}" \
  | gzip -c > "${WORK_DIR}/dump.sql.gz"

# 最後の行に "-- Dump completed" があれば最後まで出力できている
if ! grep -q '^-- Dump completed' <<<"$(gzip -dc "${WORK_DIR}/dump.sql.gz" | tail -n 1)"; then
  die "ダンプが途中で終わっています (末尾に Dump completed がありません)"
fi

# --- ユーザーと権限 ---
{
  echo "-- users and grants exported by ${0##*/} at $(date -Iseconds)"
  echo "SET SESSION sql_log_bin = 0;"
  mysql_q -e "SELECT CONCAT(QUOTE(user), '@', QUOTE(host)) FROM mysql.user
    WHERE user NOT IN ('mysql.sys','mysql.session','mysql.infoschema','root','')
    ORDER BY user, host" |
  while IFS= read -r account; do
    # パスワードのハッシュを 16 進で出力して、そのまま流し込めるようにする
    mysql_q -e "SET SESSION print_identified_with_as_hex = ON; SHOW CREATE USER ${account}" \
      | sed -e 's/^CREATE USER /CREATE USER IF NOT EXISTS /' -e 's/$/;/'
    mysql_q -e "SHOW GRANTS FOR ${account}" | sed 's/$/;/'
  done
} > "${WORK_DIR}/users.sql"

# --- メタ情報 (復旧時に使う binlog の起点) ---
BINLOG_FILE=""; BINLOG_POS=""
if [[ "${LOG_BIN}" == "1" ]]; then
  # ダンプ先頭のコメント: -- CHANGE REPLICATION SOURCE TO SOURCE_LOG_FILE='binlog.000003', SOURCE_LOG_POS=157;
  POS_LINE="$(gzip -dc "${WORK_DIR}/dump.sql.gz" | head -n 100 \
    | grep -E "^-- CHANGE (REPLICATION SOURCE|MASTER) TO" || true)"
  POS_LINE="${POS_LINE%%$'\n'*}"
  BINLOG_FILE="$(sed -nE "s/.*_LOG_FILE='([^']+)'.*/\1/p" <<<"${POS_LINE}")"
  BINLOG_POS="$(sed -nE 's/.*_LOG_POS=([0-9]+).*/\1/p' <<<"${POS_LINE}")"
  [[ -n "${BINLOG_FILE}" && -n "${BINLOG_POS}" ]] || die "ダンプから binlog の位置を読み取れませんでした"
fi
GTID_PURGED="$(gzip -dc "${WORK_DIR}/dump.sql.gz" | head -n 100 \
  | sed -nE "s/.*GTID_PURGED=.*'([^']*)';/\1/p" | head -n 1 || true)"

END_EPOCH="$(date +%s)"
cat > "${WORK_DIR}/meta.txt" <<EOF
started_at=$(date -d "@${START_EPOCH}" -Iseconds)
finished_at=$(date -d "@${END_EPOCH}" -Iseconds)
duration_sec=$((END_EPOCH - START_EPOCH))
server_version=${SERVER_VERSION}
databases=${DB_LIST[*]}
gtid_mode=${GTID_MODE}
binlog_file=${BINLOG_FILE}
binlog_pos=${BINLOG_POS}
gtid_purged=${GTID_PURGED}
EOF

(cd "${WORK_DIR}" && sha256sum dump.sql.gz users.sql meta.txt > SHA256SUMS)
mv "${WORK_DIR}" "${FINAL_DIR}"
trap - EXIT
SIZE="$(du -sh "${FINAL_DIR}" | cut -f1)"
info "完了: ${FINAL_DIR} (${SIZE}, $((END_EPOCH - START_EPOCH)) 秒, binlog ${BINLOG_FILE:-なし}:${BINLOG_POS:-})"

# --- 古いバックアップの削除 ---
if (( FULL_RETENTION_DAYS > 0 )); then
  # 直近のフルバックアップは日数に関係なく必ず残す
  find "${BACKUP_DIR}/full" -mindepth 1 -maxdepth 1 -type d -name '20*' \
    -mtime "+${FULL_RETENTION_DAYS}" ! -path "${FINAL_DIR}" -print0 |
  while IFS= read -r -d '' old; do
    info "保存期間を過ぎたため削除: ${old}"
    rm -rf -- "${old}"
  done
fi
