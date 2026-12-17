#!/usr/bin/env bash
#
# Docker で MySQL を立ち上げ、バックアップから誤操作の直前まで戻せることを確認するテスト
#
# シナリオ:
#   1. 本番役の MySQL に orders テーブルを作り 100 件登録
#   2. フルバックアップ
#   3. さらに 50 件登録 (フルバックアップより後の更新)
#   4. 誤って orders を DROP TABLE
#   5. その後に正常な更新 (customers テーブル作成)
#   6. binlog を退避
#   7-a. 復旧先 A: --stop-datetime で DROP の直前まで戻す → orders 150 件、customers なし
#   7-b. 復旧先 B: --exclude-gtids で DROP だけ除いて戻す   → orders 150 件、customers あり
#
# 使い方: bash tests/e2e-docker.sh
#   Docker が必要。MYSQL_IMAGE (既定 mysql:8.4) と TOOL_IMAGE (既定 percona/percona-server:8.4) で版を変更できる
#
# Copyright (c) 2026 HegiKats. All rights reserved.

set -Eeuo pipefail
cd "$(dirname "$0")/.."

IMAGE="${MYSQL_IMAGE:-mysql:8.4}"
# スクリプトを動かすクライアント側。MySQL 公式イメージには mysqlbinlog が入っていないため、
# 同じ 8.4 系のクライアントが揃っている Percona Server のイメージを使う
TOOL_IMAGE="${TOOL_IMAGE:-percona/percona-server:8.4}"
PREFIX="mbr-test-$$"
NET="${PREFIX}-net"
ROOT_PW="rootpw-$$"
BACKUP_PW="backuppw-$$"
WORK="$(mktemp -d)"
chmod 755 "${WORK}"

cleanup() {
  docker rm -f "${PREFIX}-src" "${PREFIX}-dst-a" "${PREFIX}-dst-b" >/dev/null 2>&1 || true
  docker network rm "${NET}" >/dev/null 2>&1 || true
  # コンテナ内で作られたファイルは root 所有になるため、コンテナから消す
  docker run --rm -v "${WORK}:/w" "${IMAGE}" bash -c 'rm -rf /w/*' >/dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

step() { echo; echo "=== $* ==="; }
ok()   { echo "OK: $*"; }
ng()   { echo "NG: $*"; exit 1; }

MYSQLD_OPTS=(--server-id=1 --log-bin=binlog --gtid-mode=ON --enforce-gtid-consistency=ON
             --character-set-server=utf8mb4 --default-time-zone=+09:00)

start_mysql() {
  local name="$1"
  docker run -d --name "${name}" --network "${NET}" -e MYSQL_ROOT_PASSWORD="${ROOT_PW}" \
    -e TZ=Asia/Tokyo "${IMAGE}" "${MYSQLD_OPTS[@]}" >/dev/null
}
wait_mysql() {
  local name="$1"
  for _ in $(seq 1 90); do
    # 初期化中の一時サーバーではなく、本起動後 (ポート 3306 で待ち受け) を待つ
    if docker exec "${name}" mysql -uroot -p"${ROOT_PW}" -h127.0.0.1 -e 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  docker logs "${name}" | tail -20
  ng "${name} が起動しませんでした"
}
sql() {  # sql コンテナ名 "SQL"
  docker exec -i "$1" mysql -uroot -p"${ROOT_PW}" -h127.0.0.1 -N -B -e "$2" 2>/dev/null
}
# スクリプトを動かす作業用コンテナ
tool() {
  docker run --rm --user 0 --network "${NET}" -e TZ=Asia/Tokyo \
    -v "${PWD}/scripts:/scripts:ro" -v "${WORK}:/work" --entrypoint bash "${TOOL_IMAGE}" -c "$1"
}

step "準備: MySQL (${IMAGE}) を起動"
docker network create "${NET}" >/dev/null
start_mysql "${PREFIX}-src"
start_mysql "${PREFIX}-dst-a"
start_mysql "${PREFIX}-dst-b"
wait_mysql "${PREFIX}-src"; wait_mysql "${PREFIX}-dst-a"; wait_mysql "${PREFIX}-dst-b"
ok "3 台起動 (本番役 1 台、復旧先 2 台)"

for name in src dst-a dst-b; do
  cat > "${WORK}/${name}.cnf" <<EOF
[client]
user=$([[ ${name} == src ]] && echo backup || echo root)
password=$([[ ${name} == src ]] && echo "${BACKUP_PW}" || echo "${ROOT_PW}")
host=${PREFIX}-${name}
port=3306
EOF
done
cat > "${WORK}/backup.conf" <<EOF
MYSQL_DEFAULTS_FILE="/work/conf/src.cnf"
BACKUP_DIR="/work/backup"
FULL_RETENTION_DAYS="14"
BINLOG_RETENTION_DAYS="15"
EOF
# 接続設定ファイルは chmod 600 でないと読み込まない仕様なので、コンテナ内でコピーして権限を付ける
mkdir -p "${WORK}/conf.in" && mv "${WORK}"/*.cnf "${WORK}/backup.conf" "${WORK}/conf.in/"
tool 'mkdir -p /work/conf && cp /work/conf.in/* /work/conf/ && chmod 600 /work/conf/*'

step "1. 本番役にデータを作る"
sql "${PREFIX}-src" "
  CREATE USER 'backup'@'%' IDENTIFIED BY '${BACKUP_PW}';
  GRANT SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT, RELOAD, PROCESS,
        REPLICATION CLIENT, REPLICATION SLAVE ON *.* TO 'backup'@'%';
  GRANT SHOW_ROUTINE ON *.* TO 'backup'@'%';
  CREATE USER 'app'@'%' IDENTIFIED BY 'apppw';
  CREATE DATABASE shop;
  GRANT SELECT, INSERT, UPDATE, DELETE ON shop.* TO 'app'@'%';
  CREATE TABLE shop.orders (id INT AUTO_INCREMENT PRIMARY KEY, item VARCHAR(50), price INT,
                            created_at DATETIME DEFAULT CURRENT_TIMESTAMP);
  INSERT INTO shop.orders (item, price)
    WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 100)
    SELECT CONCAT('item-', n), n * 100 FROM s;"
[[ "$(sql "${PREFIX}-src" 'SELECT COUNT(*) FROM shop.orders')" == 100 ]] || ng "初期データ"
ok "shop.orders に 100 件"

step "2. フルバックアップ"
tool 'bash /scripts/mysql-full-backup.sh -c /work/conf/backup.conf'
BACKUP_DIR_NAME="$(tool 'ls /work/backup/full' | tail -n 1)"
tool "cat /work/backup/full/${BACKUP_DIR_NAME}/meta.txt"
tool "cd /work/backup/full/${BACKUP_DIR_NAME} && sha256sum -c SHA256SUMS"
tool "grep -q \"CREATE USER IF NOT EXISTS \\\`app\\\`\" /work/backup/full/${BACKUP_DIR_NAME}/users.sql" \
  || ng "users.sql に app ユーザーがない"
ok "フルバックアップ取得 (${BACKUP_DIR_NAME})、ハッシュ・users.sql 確認"

step "3. バックアップ後の更新 (50 件追加)"
sql "${PREFIX}-src" "
  INSERT INTO shop.orders (item, price)
    WITH RECURSIVE s(n) AS (SELECT 101 UNION ALL SELECT n + 1 FROM s WHERE n < 150)
    SELECT CONCAT('item-', n), n * 100 FROM s;"
ok "shop.orders は 150 件"
sleep 2
LAST_GOOD="$(sql "${PREFIX}-src" "SELECT DATE_FORMAT(NOW(), '%Y-%m-%d %H:%i:%s')")"
sleep 2

step "4. 誤操作: DROP TABLE"
sql "${PREFIX}-src" 'DROP TABLE shop.orders'
sleep 2

step "5. 誤操作の後の正常な更新"
sql "${PREFIX}-src" "CREATE TABLE shop.customers (id INT PRIMARY KEY, name VARCHAR(50));
                     INSERT INTO shop.customers VALUES (1, 'Sato'), (2, 'Suzuki');"
ok "shop.customers を作成"

step "6. binlog を退避"
tool 'bash /scripts/mysql-binlog-backup.sh -c /work/conf/backup.conf'
tool 'bash /scripts/mysql-binlog-backup.sh -c /work/conf/backup.conf --no-flush' | tail -1
tool 'ls -l /work/backup/binlog && cd /work/backup/binlog && sha256sum -c SHA256SUMS'
ok "binlog を退避 (2 回目は差分なし)"

# 誤操作の GTID を binlog から探す (手順書の「誤操作の位置を特定する」と同じ方法)
# shellcheck disable=SC2016  # コンテナ内で展開させるため意図的にシングルクォート
DROP_GTID="$(tool 'cd /work/backup/binlog && for f in binlog.[0-9]*; do mysqlbinlog "$f"; done' \
  | grep -B 20 -iE 'DROP TABLE .*orders' | sed -nE "s/.*GTID_NEXT= *'([^']+)'.*/\1/p" | tail -n 1 || true)"
[[ -n "${DROP_GTID}" ]] || ng "DROP TABLE の GTID が見つからない"
ok "DROP TABLE の GTID: ${DROP_GTID}"

BK="/work/backup/full/${BACKUP_DIR_NAME}"

step "7-0. dry-run では何も変更しない"
tool "bash /scripts/mysql-pitr-restore.sh --backup ${BK} --binlog-dir /work/backup/binlog \
        --target /work/conf/dst-a.cnf --stop-datetime '${LAST_GOOD}'"
[[ -z "$(sql "${PREFIX}-dst-a" "SHOW DATABASES LIKE 'shop'")" ]] || ng "dry-run で DB が作られた"
ok "dry-run では復旧先に変更なし"

step "7-a. 時刻指定で DROP の直前 (${LAST_GOOD}) まで戻す"
tool "bash /scripts/mysql-pitr-restore.sh --backup ${BK} --binlog-dir /work/backup/binlog \
        --target /work/conf/dst-a.cnf --stop-datetime '${LAST_GOOD}' --with-users --execute"
a_orders="$(sql "${PREFIX}-dst-a" 'SELECT COUNT(*) FROM shop.orders')"
a_cust="$(sql "${PREFIX}-dst-a" "SHOW TABLES FROM shop LIKE 'customers'")"
a_app="$(sql "${PREFIX}-dst-a" "SELECT COUNT(*) FROM mysql.user WHERE user = 'app'")"
[[ "${a_orders}" == 150 ]] || ng "復旧先 A の orders が ${a_orders} 件 (期待 150)"
[[ -z "${a_cust}" ]] || ng "復旧先 A に customers がある (DROP の後の更新が入っている)"
[[ "${a_app}" == 1 ]] || ng "復旧先 A に app ユーザーがない"
ok "復旧先 A: orders 150 件、customers なし、app ユーザーあり"

step "7-b. GTID 指定で DROP だけ除いて最新まで戻す"
tool "bash /scripts/mysql-pitr-restore.sh --backup ${BK} --binlog-dir /work/backup/binlog \
        --target /work/conf/dst-b.cnf --exclude-gtids '${DROP_GTID}' --execute"
b_orders="$(sql "${PREFIX}-dst-b" 'SELECT COUNT(*) FROM shop.orders')"
b_cust="$(sql "${PREFIX}-dst-b" 'SELECT COUNT(*) FROM shop.customers')"
[[ "${b_orders}" == 150 ]] || ng "復旧先 B の orders が ${b_orders} 件 (期待 150)"
[[ "${b_cust}" == 2 ]] || ng "復旧先 B の customers が ${b_cust} 件 (期待 2)"
ok "復旧先 B: orders 150 件、customers 2 件 (誤操作だけ除外)"

step "8. 安全装置: 同名 DB がある復旧先には --force なしで戻さない"
if tool "bash /scripts/mysql-pitr-restore.sh --backup ${BK} --binlog-dir /work/backup/binlog \
          --target /work/conf/dst-b.cnf --execute" 2>/dev/null; then
  ng "同名 DB があるのに実行された"
fi
ok "同名 DB があると止まる"

echo
echo "ALL PASSED"
