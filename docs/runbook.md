# MySQL バックアップ・復旧 手順書

フルバックアップ (mysqldump) とバイナリログ (binlog) を組み合わせて、**障害や誤操作の直前まで**データを戻せるようにするための手順書です。

- 対象: MySQL 8.0.26 以降 / 8.4 LTS (InnoDB)
- 使うスクリプト: `scripts/` 以下の 3 本
- 動作確認: `tests/e2e-docker.sh` (Docker で「バックアップ → 誤操作 → 復旧」を再現)

---

## 1. バックアップの方針

| 種類 | 方法 | 頻度 (例) | 保存期間 (例) | 役割 |
|---|---|---|---|---|
| フルバックアップ | `mysql-full-backup.sh` (mysqldump) | 1 日 1 回、深夜 | 14 日 | 復旧の起点 |
| binlog の退避 | `mysql-binlog-backup.sh` | 10 分ごと | 15 日 | フルバックアップ以降の更新を補う |

この組み合わせで、次のように戻せます。

- **戻せる時点:** 保存期間内の任意の時刻 (ポイントインタイムリカバリ)
- **失う可能性のあるデータ (RPO):** DB サーバーごと失った場合、最大で binlog 退避の間隔分 (上の例では 10 分)
- **復旧にかかる時間 (RTO):** ダンプの復元時間 + binlog の適用時間。データ量で大きく変わるので、6 章のリストアテストで実測しておきます

> バックアップは **DB サーバーとは別のディスク・別のホスト** に保存してください。可能ならさらにオブジェクトストレージ (S3 / OCI Object Storage など) にもコピーします。同じサーバーにしか無いバックアップは、サーバー障害のときに一緒に失われます。

---

## 2. 事前準備

### 2.1 binlog を有効にする

`my.cnf` (例: `/etc/my.cnf.d/binlog.cnf`) に設定します。MySQL 8.0 以降は binlog が既定で有効ですが、明示しておきます。

```ini
[mysqld]
server_id                    = 1
log_bin                      = binlog
binlog_format                = ROW
binlog_expire_logs_seconds   = 604800   # サーバー上は 7 日 (退避先で長く持つ)
sync_binlog                  = 1        # クラッシュ時に binlog を失わない
innodb_flush_log_at_trx_commit = 1
gtid_mode                    = ON       # 推奨。誤操作だけを除外して戻せる
enforce_gtid_consistency     = ON
```

設定後、反映を確認します。

```sql
SELECT @@log_bin, @@binlog_format, @@gtid_mode, @@sync_binlog;
SHOW BINARY LOGS;
```

> 稼働中のサーバーで `gtid_mode` を OFF から ON にするには段階的な手順が必要です (`OFF` → `OFF_PERMISSIVE` → `ON_PERMISSIVE` → `ON`)。レプリカがある場合は特に、公式マニュアルの手順に沿って行ってください。

### 2.2 バックアップ用ユーザーを作る

必要な権限だけを持つ専用ユーザーを作ります。

```sql
CREATE USER 'backup'@'10.0.0.%' IDENTIFIED BY '<十分に長いパスワード>';
GRANT SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT, RELOAD, PROCESS,
      REPLICATION CLIENT, REPLICATION SLAVE ON *.* TO 'backup'@'10.0.0.%';
GRANT SHOW_ROUTINE ON *.* TO 'backup'@'10.0.0.%';
```

| 権限 | 使う理由 |
|---|---|
| `SELECT`, `SHOW VIEW`, `TRIGGER`, `EVENT`, `SHOW_ROUTINE` | テーブル・ビュー・トリガー・イベント・ストアドを読む |
| `LOCK TABLES`, `RELOAD` | 一貫性のある時点と binlog の位置を取る (一瞬だけグローバルロック) |
| `PROCESS` | mysqldump が内部で使う |
| `REPLICATION CLIENT` | `SHOW BINARY LOGS` |
| `REPLICATION SLAVE` | `mysqlbinlog --read-from-remote-server` で binlog を取得 |

接続元のホスト (`'10.0.0.%'`) は、バックアップを実行するサーバーに合わせて絞ってください。

### 2.3 接続設定ファイルを作る

パスワードをコマンドラインに書かないよう、接続情報はファイルに置きます。

```bash
sudo install -d -m 700 /etc/mysql-backup
sudo tee /etc/mysql-backup/client.cnf >/dev/null <<'EOF'
[client]
user=backup
password=<パスワード>
host=db01.example.com
port=3306
EOF
sudo chmod 600 /etc/mysql-backup/client.cnf
```

スクリプトは、このファイルが `chmod 600` 相当でないと実行を止めます。

### 2.4 スクリプトの配置と設定

```bash
sudo cp -r scripts /opt/mysql-backup
sudo cp /opt/mysql-backup/backup.conf.example /etc/mysql-backup/backup.conf
sudo vi /etc/mysql-backup/backup.conf      # 保存先・保存期間・対象 DB
```

必要なコマンド: `mysql`, `mysqldump`, `mysqlbinlog`, `gzip`, `sha256sum` (MySQL のクライアントは、サーバーと同じメジャーバージョンを推奨)。

### 2.5 初回の手動実行

```bash
sudo /opt/mysql-backup/mysql-full-backup.sh   -c /etc/mysql-backup/backup.conf
sudo /opt/mysql-backup/mysql-binlog-backup.sh -c /etc/mysql-backup/backup.conf
```

出力先の構成:

```
/var/backups/mysql/
├── full/
│   └── 20261201-030000/
│       ├── dump.sql.gz   # ダンプ
│       ├── users.sql     # ユーザーと権限
│       ├── meta.txt      # binlog の起点 (binlog_file / binlog_pos)、GTID など
│       └── SHA256SUMS
└── binlog/
    ├── binlog.000041
    ├── binlog.000042
    └── SHA256SUMS
```

### 2.6 定期実行 (cron)

```cron
# /etc/cron.d/mysql-backup
MAILTO=dba@example.com
0 3 * * *    root /opt/mysql-backup/mysql-full-backup.sh   -c /etc/mysql-backup/backup.conf
*/10 * * * * root /opt/mysql-backup/mysql-binlog-backup.sh -c /etc/mysql-backup/backup.conf
```

失敗するとスクリプトは 0 以外で終了し、エラーを標準エラーに出すので、cron のメールや監視ツールで検知できます。

---

## 3. 日々の確認

| 確認すること | 方法 | 異常の例 |
|---|---|---|
| 毎日フルバックアップができている | `ls /var/backups/mysql/full/` に当日の日付がある | 日付が抜けている |
| binlog が退避されている | `ls -lt /var/backups/mysql/binlog \| head` の最新が 10〜20 分以内 | 何時間も更新がない |
| サイズの推移 | `du -sh /var/backups/mysql/full/*` | 急に小さくなった (対象 DB の漏れなど) |
| 壊れていない | `cd <バックアップ> && sha256sum -c SHA256SUMS` | `FAILED` |
| ディスクの空き | `df -h /var/backups` | 空きが 2 日分を切っている |

---

## 4. 復旧の手順

### 4.1 まず決めること

| 状況 | 戻す時点 | 使うオプション |
|---|---|---|
| DB サーバーやディスクの故障 | 退避済み binlog の最後まで | 指定なし |
| 誤った `DELETE` / `UPDATE` / `DROP` | 誤操作の直前まで | `--stop-datetime` または `--stop-position` |
| 誤操作の後にも必要な更新が続いている | 誤操作だけを除いて最新まで | `--exclude-gtids` (GTID 有効時) |

> 誤操作に気づいたら、まず **binlog を退避** してください (`mysql-binlog-backup.sh`)。サーバー上の binlog が保存期間で消える前に、誤操作を含む binlog を確保します。

### 4.2 誤操作の位置を特定する

退避した binlog を読める形に変換して、誤操作の SQL を探します。

```bash
cd /var/backups/mysql/binlog
# 行ベースの変更も読めるように -vv で出力
mysqlbinlog --base64-output=decode-rows -vv binlog.000042 > /tmp/binlog.000042.txt

# DROP / TRUNCATE などの文を探す
grep -n -i -E 'DROP TABLE|TRUNCATE' /tmp/binlog.000042.txt

# DELETE は行ごとに "### DELETE FROM" と出る
grep -n '### DELETE FROM `shop`.`orders`' /tmp/binlog.000042.txt | head
```

見つかった行の少し上に、そのトランザクションの情報があります。

```
# at 1534                                    ← 位置 (--stop-position に使う)
#261201 15:05:02 server id 1  end_log_pos 1613 ... GTID  ...
SET @@SESSION.GTID_NEXT= '3e11fa47-71ca-11e1-9e33-c80aa9429562:23'   ← GTID (--exclude-gtids に使う)
...
DROP TABLE `orders` /* generated by server */
```

- `--stop-position=1534 --stop-file=binlog.000042` : この位置の直前まで適用
- `--exclude-gtids='3e11fa47-...:23'` : このトランザクションだけ適用しない
- `--stop-datetime='2026-12-01 15:05:02'` : この時刻の直前まで (同じ秒に正常な更新があると巻き込むので、位置か GTID の指定が確実)

> `--stop-datetime` は **mysqlbinlog を実行する環境のタイムゾーン** で解釈されます。`TZ=Asia/Tokyo` などを揃えてから実行してください。

### 4.3 復旧先を用意する

いきなり本番の MySQL に戻さず、**別の空の MySQL** に戻して確認します。

- 本番と同じバージョン (少なくとも同じメジャー / LTS)
- `gtid_mode` を本番と同じにする (GTID 付きの binlog を適用するため)
- 復旧先の接続設定ファイルを作る (例: `/etc/mysql-backup/restore.cnf`、`chmod 600`。root など DB 作成ができるユーザー)

### 4.4 手順を確認してから実行する

スクリプトは既定で **何もせず、実行する内容を表示するだけ** です。

```bash
/opt/mysql-backup/mysql-pitr-restore.sh \
  --backup /var/backups/mysql/full/20261201-030000 \
  --binlog-dir /var/backups/mysql/binlog \
  --target /etc/mysql-backup/restore.cnf \
  --stop-position 1534 --stop-file binlog.000042
```

表示を確認し、問題なければ `--execute` を付けて実行します。

```bash
/opt/mysql-backup/mysql-pitr-restore.sh ...(同じ引数)... --execute
```

スクリプトが行うこと:

1. フルバックアップと binlog のハッシュ (`SHA256SUMS`) を検証
2. `meta.txt` から binlog の起点 (ファイル名と位置) を読む
3. 復旧先に同名の DB があれば止まる (上書きするときは `--force`)
4. `dump.sql.gz` を流し込む (`--with-users` でユーザーと権限も)
5. 起点から指定の位置まで binlog を適用する

フルバックアップは **戻したい時点より前のもので一番新しいもの** を選びます。

### 4.5 復旧後の確認

```sql
-- 件数
SELECT COUNT(*) FROM shop.orders;
-- 最新のデータが想定どおりか (誤操作の直前のレコードがあるか)
SELECT * FROM shop.orders ORDER BY id DESC LIMIT 5;
-- 本番 (誤操作の影響がないテーブル) との一致確認
CHECKSUM TABLE shop.customers;
```

アプリの担当者にも、画面や API で主要なデータを確認してもらいます。

### 4.6 本番へ戻す

状況に合わせてどちらかを選びます。

**A. 復旧先にそのまま切り替える** (サーバー障害のとき)

1. アプリを停止またはメンテナンス表示にする
2. アプリの接続先 (DNS / 設定ファイル) を復旧先に変更
3. 復旧先でバックアップと binlog 退避の設定をやり直す (2 章)

**B. 必要なテーブルだけ本番に戻す** (誤操作のとき)

```bash
# 復旧先から対象テーブルだけを取り出す
mysqldump --defaults-extra-file=/etc/mysql-backup/restore.cnf \
  --single-transaction --set-gtid-purged=OFF shop orders > /tmp/orders.sql
# 本番に流し込む (既存テーブルは DROP & CREATE されるので、対象を必ず確認)
mysql --defaults-extra-file=/etc/mysql-backup/admin.cnf shop < /tmp/orders.sql
```

`DELETE` の誤操作で、消えた行だけを戻したい場合は、復旧先から該当行を `SELECT ... INTO OUTFILE` などで取り出して `INSERT` します。

---

## 5. 定期的なリストアテスト

バックアップは「戻せることを確認して初めて」意味があります。月に 1 回程度、次を行います。

1. 最新のフルバックアップと binlog を検証用の MySQL に戻す (4.4 の手順)
2. 件数・最新データを本番と比べる
3. かかった時間を記録する (RTO の実績)

このリポジトリの `tests/e2e-docker.sh` は、Docker 上で同じ流れ (データ作成 → フルバックアップ → 追加更新 → 誤操作 → binlog 退避 → 時刻指定 / GTID 除外の 2 通りで復旧 → 件数確認) を自動で行います。スクリプトを変更したときの確認にも使えます。

```bash
bash tests/e2e-docker.sh
```

---

## 6. トラブルシューティング

| 症状 | 原因と対処 |
|---|---|
| `Access denied; you need (at least one of) the RELOAD ... privilege(s)` | バックアップ用ユーザーの権限不足。2.2 の GRANT を確認 |
| `接続設定ファイルの権限が緩すぎます` | `chmod 600 <ファイル>` |
| `ダンプが途中で終わっています` | ディスク容量不足、接続断、`max_allowed_packet` 不足など。ログと `df -h` を確認 |
| `起点の binlog がありません` | binlog の退避が止まっていた、または保存期間が短い。`BINLOG_RETENTION_DAYS` を `FULL_RETENTION_DAYS` 以上に |
| `@@GLOBAL.GTID_PURGED cannot be changed` | 復旧先に既に GTID の履歴がある。空の MySQL に戻すか、`RESET BINARY LOGS AND GTIDS` (8.4) / `RESET MASTER` (8.0) を実行してから (**本番では実行しない**) |
| binlog 適用で `Table doesn't exist` | フルバックアップより前の binlog を適用している、または起点がずれている。`meta.txt` の `binlog_file` / `binlog_pos` を確認 |
| `--stop-datetime` で止めたのに誤操作が入る / 必要な更新が入らない | タイムゾーンの違い、または同じ秒の更新。`--stop-position` か `--exclude-gtids` を使う |

---

## 7. この方式の制約

- **データ量が大きい場合** (目安: 数百 GB 以上) は、mysqldump の取得・復元に時間がかかります。Percona XtraBackup や MySQL Enterprise Backup などの物理バックアップ、またはクラウドのスナップショットを検討してください。binlog の退避と復旧の考え方は同じです。
- `--single-transaction` で一貫性が保たれるのは **InnoDB だけ** です。MyISAM のテーブルがある場合は InnoDB への変更を検討してください。
- ダンプ取得中に `ALTER TABLE` などの DDL を実行すると、ダンプが失敗したり不整合になったりします。DDL の作業はバックアップの時間帯を避けます。
- binlog を暗号化している (`binlog_encryption=ON`) 場合でも、`--read-from-remote-server` で取得した binlog は復号された状態で保存されます。保存先の権限と暗号化に注意してください。
