#!/usr/bin/env bash
#
# mysql-binlog-backup.sh - バイナリログ (binlog) を別の場所に退避する
#
# フルバックアップの後に起きた更新は binlog にしか残りません。binlog を退避しておくと、
# 「フルバックアップ + binlog」で任意の時点まで戻せます (ポイントインタイムリカバリ)。
#
# 書き込み中の最新の binlog は FLUSH BINARY LOGS で閉じてから取得します。
# mysqlbinlog --read-from-remote-server を使うので、DB サーバーのファイルに直接触れる必要はありません。
# cron で 5〜15 分ごとに実行すると、失うデータをその間隔までに抑えられます。
#
# 使い方: mysql-binlog-backup.sh -c /etc/mysql-backup/backup.conf [--no-flush]
#
# Copyright (c) 2026 HegiKats. All rights reserved.

set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CONFIG=""
FLUSH="yes"
usage() {
  cat <<EOF
使い方: ${0##*/} -c CONFIG [--no-flush]

  -c, --config FILE   設定ファイル
      --no-flush      FLUSH BINARY LOGS をしない (閉じ済みの binlog だけ取得)
  -h, --help          ヘルプを表示
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--config) CONFIG="${2:?}"; shift 2 ;;
    --no-flush) FLUSH="no"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "不明なオプション: $1" ;;
  esac
done

load_config "${CONFIG}"
require_cmds mysql mysqlbinlog sha256sum
(( BINLOG_RETENTION_DAYS == 0 || BINLOG_RETENTION_DAYS >= FULL_RETENTION_DAYS )) \
  || die "BINLOG_RETENTION_DAYS は FULL_RETENTION_DAYS 以上にしてください (古いフルバックアップから戻せなくなります)"
umask 077
acquire_lock binlog-backup

[[ "$(mysql_q -e 'SELECT @@log_bin')" == "1" ]] || die "binlog が無効です (log_bin = OFF)"

DEST="${BACKUP_DIR}/binlog"
mkdir -p "${DEST}"

if [[ "${FLUSH}" == "yes" ]]; then
  mysql_q -e 'FLUSH BINARY LOGS'
fi

# SHOW BINARY LOGS: Log_name, File_size (, Encrypted)
mapfile -t LOGS < <(mysql_q -e 'SHOW BINARY LOGS' | cut -f1,2)
[[ ${#LOGS[@]} -ge 2 ]] || { info "閉じ済みの binlog がまだありません"; exit 0; }
# 最後の 1 本は書き込み中なので取得しない
unset 'LOGS[${#LOGS[@]}-1]'

copied=0
for entry in "${LOGS[@]}"; do
  name="${entry%%$'\t'*}"
  size="${entry##*$'\t'}"
  [[ "${name}" =~ ^[A-Za-z0-9._-]+$ ]] || die "想定外の binlog 名です: ${name}"
  if [[ -f "${DEST}/${name}" ]] && [[ "$(stat -c '%s' "${DEST}/${name}")" == "${size}" ]]; then
    continue   # 取得済み
  fi
  tmp_dir="$(mktemp -d "${DEST}/.tmp.XXXXXX")"
  mysqlbinlog --defaults-extra-file="${MYSQL_DEFAULTS_FILE}" \
    --read-from-remote-server --raw --result-file="${tmp_dir}/" "${name}"
  got="$(stat -c '%s' "${tmp_dir}/${name}")"
  if [[ "${got}" != "${size}" ]]; then
    rm -rf "${tmp_dir}"
    die "${name} のサイズが一致しません (サーバー ${size} / 取得 ${got})"
  fi
  mv -f "${tmp_dir}/${name}" "${DEST}/${name}"
  rmdir "${tmp_dir}"
  # 同じファイル名の行があれば置き換える
  touch "${DEST}/SHA256SUMS"
  grep -v "  ${name}\$" "${DEST}/SHA256SUMS" > "${DEST}/SHA256SUMS.tmp" || true
  echo "$(sha256_of "${DEST}/${name}")  ${name}" >> "${DEST}/SHA256SUMS.tmp"
  mv -f "${DEST}/SHA256SUMS.tmp" "${DEST}/SHA256SUMS"
  info "取得: ${name} (${size} bytes)"
  copied=$((copied + 1))
done
info "完了: ${copied} 本を取得しました (保存先 ${DEST})"

# --- 古い binlog の削除 (退避先のみ。サーバー側の削除は binlog_expire_logs_seconds に任せる) ---
if (( BINLOG_RETENTION_DAYS > 0 )); then
  find "${DEST}" -maxdepth 1 -type f ! -name 'SHA256SUMS*' ! -name '.*' \
    -mtime "+${BINLOG_RETENTION_DAYS}" -print0 |
  while IFS= read -r -d '' old; do
    info "保存期間を過ぎたため削除: ${old}"
    rm -f -- "${old}"
    grep -v "  ${old##*/}\$" "${DEST}/SHA256SUMS" > "${DEST}/SHA256SUMS.tmp" || true
    mv -f "${DEST}/SHA256SUMS.tmp" "${DEST}/SHA256SUMS"
  done
fi
