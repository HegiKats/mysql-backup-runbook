# mysql-backup-runbook

MySQL の **バックアップと、誤操作・障害の直前まで戻す復旧 (ポイントインタイムリカバリ)** の手順書とスクリプトです。

- 手順書: [docs/runbook.md](docs/runbook.md) (方針、事前設定、日々の確認、復旧手順、トラブルシューティング)
- スクリプト: フルバックアップ / binlog の退避 / 指定時点への復旧
- テスト: Docker 上で「バックアップ → 誤操作 (DROP TABLE) → 復旧」を自動で再現して確認

## 構成

```
scripts/
├── mysql-full-backup.sh     # mysqldump でフルバックアップ (ロックなし、binlog 位置・GTID を記録、SHA256)
├── mysql-binlog-backup.sh   # binlog を別の場所へ退避 (差分のみ、サイズとハッシュを確認)
├── mysql-pitr-restore.sh    # フルバックアップ + binlog で指定時点まで復旧 (既定は dry-run)
├── backup.conf.example      # 設定ファイルの例
└── lib/common.sh
docs/runbook.md              # 手順書
tests/e2e-docker.sh          # Docker でのエンドツーエンドテスト
```

## できること

- InnoDB を **止めずに** 一貫性のあるフルバックアップ (`--single-transaction`)
- binlog を数分おきに退避し、DB サーバーが壊れても失うデータを最小限に
- 3 通りの戻し方
  - 時刻を指定: `--stop-datetime '2026-12-01 15:04:59'`
  - binlog の位置を指定: `--stop-position 1534 --stop-file binlog.000042`
  - **誤操作のトランザクションだけを除いて最新まで**: `--exclude-gtids 'uuid:23'`
- 事故を防ぐ仕組み
  - 復旧は既定で dry-run (実行内容を表示するだけ)。`--execute` で実行
  - 復旧先に同名の DB があれば止まる
  - バックアップのハッシュを復旧前に検証
  - パスワードはコマンドラインに出さない (権限 600 の接続設定ファイル以外は拒否)
  - 作りかけのバックアップは残さない (完成してから所定の場所へ移動)

## クイックスタート

```bash
# 1. 設定 (詳しくは docs/runbook.md の 2 章)
sudo install -d -m 700 /etc/mysql-backup
sudo cp scripts/backup.conf.example /etc/mysql-backup/backup.conf
sudo vi /etc/mysql-backup/client.cnf && sudo chmod 600 /etc/mysql-backup/client.cnf

# 2. バックアップ
sudo scripts/mysql-full-backup.sh   -c /etc/mysql-backup/backup.conf
sudo scripts/mysql-binlog-backup.sh -c /etc/mysql-backup/backup.conf

# 3. 復旧 (まず dry-run で内容を確認し、--execute で実行)
scripts/mysql-pitr-restore.sh \
  --backup /var/backups/mysql/full/20261201-030000 \
  --binlog-dir /var/backups/mysql/binlog \
  --target /etc/mysql-backup/restore.cnf \
  --stop-datetime '2026-12-01 15:04:59'
```

## 動作確認

```bash
bash tests/e2e-docker.sh
```

Docker で MySQL 8.4 を 3 台 (本番役 1、復旧先 2) 起動し、次を確認します。

1. 100 件のデータを作ってフルバックアップ
2. さらに 50 件追加したあと、誤って `DROP TABLE`、その後に別のテーブルを作成
3. binlog を退避
4. 復旧先 A: 時刻指定で DROP の直前まで → 150 件、DROP 後のテーブルは無い
5. 復旧先 B: DROP の GTID だけ除外して最新まで → 150 件、DROP 後のテーブルもある
6. dry-run では何も変わらないこと、同名 DB がある復旧先では止まること

MySQL 公式の Docker イメージには `mysqlbinlog` が入っていないため、テストのクライアント側には同じ 8.4 系の Percona Server のイメージを使っています (`TOOL_IMAGE` で変更可)。

## 動作環境

- MySQL 8.0.26 以降 / 8.4 LTS、InnoDB
- bash, gzip, sha256sum と MySQL クライアント (`mysql`, `mysqldump`, `mysqlbinlog`)
- binlog の有効化 (MySQL 8.0 以降は既定で有効)、GTID は推奨

データ量が数百 GB を超える場合は、物理バックアップ (Percona XtraBackup など) との組み合わせを検討してください (手順書の 7 章)。

## ライセンス

Copyright (c) 2026 HegiKats. All rights reserved.

作品例として閲覧のみを目的に公開しています。許可なく使用・複製・改変・再配布することはできません。詳しくは [LICENSE](LICENSE) を参照してください。
