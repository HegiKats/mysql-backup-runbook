# shellcheck shell=bash
# mysql-backup-runbook の各スクリプトで共通に使う関数
# Copyright (c) 2026 HegiKats. All rights reserved.

# 設定のデフォルト値 (設定ファイルで上書き)。使うのは各スクリプト側
# shellcheck disable=SC2034
MYSQL_DEFAULTS_FILE="/etc/mysql-backup/client.cnf"   # 接続情報 ([client] user/password/host/port)
BACKUP_DIR="/var/backups/mysql"
DATABASES=""                  # 空ならシステム DB 以外の全データベース
FULL_RETENTION_DAYS="14"      # フルバックアップを残す日数
BINLOG_RETENTION_DAYS="15"    # binlog を残す日数 (FULL_RETENTION_DAYS 以上にすること)
LOG_FILE=""                   # 空なら標準エラーのみ

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$1] ${*:2}"
  echo "${line}" >&2
  if [[ -n "${LOG_FILE}" ]]; then echo "${line}" >> "${LOG_FILE}" || true; fi
}
info() { log INFO "$@"; }
warn() { log WARN "$@"; }
die()  { log ERROR "$@"; exit 1; }

require_cmds() {
  local c
  for c in "$@"; do
    command -v "${c}" >/dev/null 2>&1 || die "コマンドが見つかりません: ${c}"
  done
}

load_config() {
  local file="$1"
  if [[ -n "${file}" ]]; then
    [[ -f "${file}" ]] || die "設定ファイルが見つかりません: ${file}"
    # shellcheck source=/dev/null
    source "${file}"
  fi
  [[ "${FULL_RETENTION_DAYS}" =~ ^[0-9]+$ ]] || die "FULL_RETENTION_DAYS は数値で指定してください"
  [[ "${BINLOG_RETENTION_DAYS}" =~ ^[0-9]+$ ]] || die "BINLOG_RETENTION_DAYS は数値で指定してください"
  check_defaults_file "${MYSQL_DEFAULTS_FILE}"
}

# パスワードを書いた接続設定ファイルが他人に読めないことを確認する
check_defaults_file() {
  local f="$1" perm
  [[ -r "${f}" ]] || die "接続設定ファイルが読めません: ${f}"
  perm="$(stat -c '%a' "${f}")"
  if (( (8#${perm} & 8#077) != 0 )); then
    die "接続設定ファイルの権限が緩すぎます (chmod 600 にしてください): ${f} (${perm})"
  fi
}

# mysql クライアントを接続設定ファイル付きで呼ぶ (パスワードをコマンドラインに出さない)
mysql_q() {
  mysql --defaults-extra-file="${MYSQL_DEFAULTS_FILE}" --batch --skip-column-names "$@"
}

# 同じスクリプトの多重起動を防ぐ
acquire_lock() {
  local name="$1"
  mkdir -p "${BACKUP_DIR}"
  exec 9>"${BACKUP_DIR}/.${name}.lock"
  if command -v flock >/dev/null 2>&1; then
    flock -n 9 || die "${name} は別のプロセスで実行中です"
  else
    warn "flock が無いため多重起動の確認を省略しました"
  fi
}

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }
