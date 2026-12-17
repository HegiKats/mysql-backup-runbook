#!/usr/bin/env bash
#
# mysql-pitr-restore.sh - フルバックアップ + binlog で、指定した時点までデータを戻す
#
# 既定では実行する手順を表示するだけです。内容を確認してから --execute を付けて実行してください。
# 復旧先は本番とは別の (空の) MySQL を推奨します。確認してから本番へ切り替えるか、
# 必要なテーブルだけを本番へ戻します (手順書 docs/runbook.md を参照)。
#
# 例:
#   # 2026-12-01 15:04:59 の状態に戻す
#   mysql-pitr-restore.sh --backup /var/backups/mysql/full/20261201-030000 \
#     --binlog-dir /var/backups/mysql/binlog --target /etc/mysql-backup/restore.cnf \
#     --stop-datetime '2026-12-01 15:04:59'
#
#   # 誤操作の 1 トランザクション (GTID) だけを除いて、最新まで戻す
#   mysql-pitr-restore.sh ... --exclude-gtids '3E11FA47-71CA-11E1-9E33-C80AA9429562:23'
#
# Copyright (c) 2026 HegiKats. All rights reserved.

set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

BACKUP=""
BINLOG_DIR=""
TARGET=""
STOP_DATETIME=""
STOP_POSITION=""
STOP_FILE=""
EXCLUDE_GTIDS=""
WITH_USERS="no"
FORCE="no"
EXECUTE="no"

usage() {
  cat <<EOF
使い方: ${0##*/} --backup DIR --binlog-dir DIR --target CNF [止める位置] [--execute]

必須:
  --backup DIR            フルバックアップのディレクトリ (mysql-full-backup.sh の出力)
  --binlog-dir DIR        退避した binlog のディレクトリ (mysql-binlog-backup.sh の出力)
  --target CNF            復旧先 MySQL の接続設定ファイル ([client] user/password/host/port)

止める位置 (どれも指定しなければ、退避済みの binlog の最後まで適用):
  --stop-datetime 'YYYY-MM-DD HH:MM:SS'   この時刻の直前まで (このコマンドを実行する環境のタイムゾーン)
  --stop-position N --stop-file NAME      binlog ファイル NAME の位置 N の直前まで
  --exclude-gtids SET                     指定した GTID のトランザクションだけ適用しない

その他:
  --with-users            ユーザーと権限 (users.sql) も復元する
  --force                 復旧先に同名のデータベースがあっても続行する (上書き)
  --execute               実際に実行する (付けなければ手順の表示だけ)
  -h, --help              ヘルプを表示
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup) BACKUP="${2:?}"; shift 2 ;;
    --binlog-dir) BINLOG_DIR="${2:?}"; shift 2 ;;
    --target) TARGET="${2:?}"; shift 2 ;;
    --stop-datetime) STOP_DATETIME="${2:?}"; shift 2 ;;
    --stop-position) STOP_POSITION="${2:?}"; shift 2 ;;
    --stop-file) STOP_FILE="${2:?}"; shift 2 ;;
    --exclude-gtids) EXCLUDE_GTIDS="${2:?}"; shift 2 ;;
    --with-users) WITH_USERS="yes"; shift ;;
    --force) FORCE="yes"; shift ;;
    --execute) EXECUTE="yes"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明なオプション: $1" ;;
  esac
done

[[ -n "${BACKUP}" && -n "${BINLOG_DIR}" && -n "${TARGET}" ]] || { usage >&2; die "--backup, --binlog-dir, --target は必須です"; }
[[ -d "${BACKUP}" ]] || die "フルバックアップが見つかりません: ${BACKUP}"
[[ -d "${BINLOG_DIR}" ]] || die "binlog のディレクトリが見つかりません: ${BINLOG_DIR}"
if [[ -n "${STOP_POSITION}" || -n "${STOP_FILE}" ]]; then
  [[ -n "${STOP_POSITION}" && -n "${STOP_FILE}" ]] || die "--stop-position と --stop-file は一緒に指定してください"
  [[ "${STOP_POSITION}" =~ ^[0-9]+$ ]] || die "--stop-position は数値で指定してください"
  [[ -z "${STOP_DATETIME}" ]] || die "--stop-datetime と --stop-position は同時に使えません"
fi
check_defaults_file "${TARGET}"
MYSQL_DEFAULTS_FILE="${TARGET}"
require_cmds mysql mysqlbinlog gzip sha256sum

# --- 1. バックアップの検証 ---
info "1. バックアップのハッシュを検証します"
(cd "${BACKUP}" && sha256sum --quiet -c SHA256SUMS) || die "フルバックアップのハッシュが一致しません: ${BACKUP}"
if [[ -f "${BINLOG_DIR}/SHA256SUMS" ]]; then
  (cd "${BINLOG_DIR}" && sha256sum --quiet -c SHA256SUMS) || die "binlog のハッシュが一致しません"
fi

meta() { sed -n "s/^$1=//p" "${BACKUP}/meta.txt"; }
START_FILE="$(meta binlog_file)"
START_POS="$(meta binlog_pos)"
DBS="$(meta databases)"
info "   フルバックアップ: $(meta started_at) / 対象 DB: ${DBS}"
info "   binlog の起点: ${START_FILE:-なし}:${START_POS:-}"

# --- 2. 適用する binlog の一覧 ---
BINLOGS=()
if [[ -n "${START_FILE}" ]]; then
  [[ -f "${BINLOG_DIR}/${START_FILE}" ]] || die "起点の binlog がありません: ${BINLOG_DIR}/${START_FILE}"
  while IFS= read -r f; do
    name="${f##*/}"
    # 起点のファイル以降を対象にする (binlog の連番は辞書順で並ぶ)
    if [[ "${name}" < "${START_FILE}" ]]; then continue; fi
    BINLOGS+=("${f}")
    if [[ -n "${STOP_FILE}" && "${name}" == "${STOP_FILE}" ]]; then break; fi
  done < <(find "${BINLOG_DIR}" -maxdepth 1 -type f -name "${START_FILE%.*}.[0-9]*" | sort)
  if [[ -n "${STOP_FILE}" ]] && [[ ${#BINLOGS[@]} -eq 0 || "${BINLOGS[-1]##*/}" != "${STOP_FILE}" ]]; then
    die "--stop-file の binlog が見つかりません: ${STOP_FILE}"
  fi
else
  warn "このバックアップには binlog の位置がありません。フルバックアップの時点にしか戻せません"
fi
info "2. 適用する binlog: ${#BINLOGS[@]} 本 (${BINLOGS[*]##*/})"

MYSQLBINLOG_OPTS=()
[[ -n "${START_POS}" ]] && MYSQLBINLOG_OPTS+=(--start-position="${START_POS}")   # 最初のファイルにだけ効く
[[ -n "${STOP_DATETIME}" ]] && MYSQLBINLOG_OPTS+=(--stop-datetime="${STOP_DATETIME}")
[[ -n "${STOP_POSITION}" ]] && MYSQLBINLOG_OPTS+=(--stop-position="${STOP_POSITION}")  # 最後のファイルにだけ効く
[[ -n "${EXCLUDE_GTIDS}" ]] && MYSQLBINLOG_OPTS+=(--exclude-gtids="${EXCLUDE_GTIDS}")

# --- 3. 復旧先の確認 ---
info "3. 復旧先を確認します"
TARGET_HOST="$(mysql_q -e 'SELECT CONCAT(@@hostname, ":", @@port, " (MySQL ", VERSION(), ", gtid_mode=", @@gtid_mode, ")")')"
info "   復旧先: ${TARGET_HOST}"
existing=""
for db in ${DBS}; do
  if [[ -n "$(mysql_q -e "SELECT schema_name FROM information_schema.schemata WHERE schema_name = '${db//\'/\'\'}'")" ]]; then
    existing+="${db} "
  fi
done
if [[ -n "${existing}" ]]; then
  if [[ "${FORCE}" == "yes" ]]; then
    warn "   復旧先に同名の DB があります (--force のため上書きします): ${existing}"
  else
    die "復旧先に同名の DB があります: ${existing}。空の MySQL に戻すか、確認のうえ --force を付けてください"
  fi
fi

if [[ "${EXECUTE}" != "yes" ]]; then
  cat <<EOF

---- 実行される内容 (dry-run) ----
gzip -dc ${BACKUP}/dump.sql.gz | mysql --defaults-extra-file=${TARGET}
$( [[ "${WITH_USERS}" == "yes" ]] && echo "mysql --defaults-extra-file=${TARGET} < ${BACKUP}/users.sql" )
$( [[ ${#BINLOGS[@]} -gt 0 ]] && echo "mysqlbinlog $(printf '%q ' "${MYSQLBINLOG_OPTS[@]}" "${BINLOGS[@]}")| mysql --defaults-extra-file=${TARGET}" )
----------------------------------
内容を確認してから --execute を付けて実行してください。
EOF
  exit 0
fi

# --- 4. フルバックアップの復元 ---
info "4. フルバックアップを復元します"
gzip -dc "${BACKUP}/dump.sql.gz" | mysql --defaults-extra-file="${TARGET}"
if [[ "${WITH_USERS}" == "yes" ]]; then
  info "   ユーザーと権限を復元します"
  mysql --defaults-extra-file="${TARGET}" < "${BACKUP}/users.sql"
fi

# --- 5. binlog の適用 ---
if [[ ${#BINLOGS[@]} -gt 0 ]]; then
  info "5. binlog を適用します: ${MYSQLBINLOG_OPTS[*]}"
  mysqlbinlog "${MYSQLBINLOG_OPTS[@]}" "${BINLOGS[@]}" | mysql --defaults-extra-file="${TARGET}"
fi

info "完了しました。アプリから使う前に、件数や最新データを確認してください (docs/runbook.md の「復旧後の確認」)"
