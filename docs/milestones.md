# マイルストーン

sqbyte は SQLite の主要機能を Zig で実装した組み込み SQL データベースである。

## 目標

サイズと速度の値は目安とする。コードを複雑にする最適化より、単純さを優先する。

| 項目 | 目標 | 現在 | SQLite 3.55.0 |
| --- | --- | --- | --- |
| 動的ライブラリ (サイズ優先) | `strip -x` の後で 400 KB 前後 | 455 KB (`strip -x` の後は 406 KB) | 911 KB (`-Os`) |
| 速度 (18 種類のクエリの合計) | SQLite と同等以上 | 約 0.9 倍の時間 | `-O2` ビルド、キャッシュ 64 MB |
| 速度 (全件の `UPDATE`) | SQLite の 2 倍以下 | 1.1〜1.2 倍の時間 | `-O2` ビルド |
| コード量 | 数値目標なし | 約 19,000 行 | 約 128,000 行 |
| ファイル形式 | SQLite 3 と相互に読み書きできる | 達成 | - |

## 方針

- 言語は Zig。libc 以外に依存しない。
- ファイル形式とロックは SQLite と互換にする。SQL の挙動も、外部キーの検査を既定で有効にする点を除いて SQLite に合わせる。
- 実行方式は、AST に名前解決の結果を書き込み、それを直接評価する。バイトコードと VM は持たない。
- 自動テストは、機能ごとの要点に絞った単体テストだけにする。

## フェーズ

重要な順に進める。

| フェーズ | 状態 |
| --- | --- |
| 1. ストレージ | 完了 |
| 2. 基本 SQL | 完了 |
| 3. クエリ | 完了 |
| 4. 組み込み | 完了 |
| 5. WASM | 完了 |
| 6. スキーマ機能 | 完了 |
| 7. 性能と堅牢性 | 完了 |
| 8. 追加機能 | 完了 |

### 1. ストレージ

- レコード形式、B-tree (テーブル / インデックス)、オーバーフローページ、フリーリスト
- ページキャッシュ、ロールバックジャーナル、ファイルロック、セーブポイント

完了条件: 作成したファイルが SQLite の `integrity_check` を通る。書き込み中に停止しても復旧できる。

### 2. 基本 SQL

- `CREATE TABLE` / `CREATE INDEX` / `DROP`
- `INSERT` / `SELECT` / `UPDATE` / `DELETE`、`WHERE` / `ORDER BY` / `LIMIT`
- `NOT NULL` / `UNIQUE` / `PRIMARY KEY` / `CHECK` / `DEFAULT`、`ON CONFLICT`
- `BEGIN` / `COMMIT` / `ROLLBACK` / `SAVEPOINT`
- 主要なスカラー関数

完了条件: 対象機能の結果が SQLite と一致する。

### 3. クエリ

- `JOIN` (INNER / LEFT / CROSS / NATURAL / USING)、サブクエリ、`UNION` などの複合 SELECT
- `GROUP BY` / `HAVING` / 集約関数 / `DISTINCT`、CTE (再帰を含む)
- インデックスの選択、結合順の決定、結合用の一時ハッシュ

完了条件: 対象機能の結果が SQLite と一致する。

### 4. 組み込み

- Zig モジュール、C ヘッダーと静的 / 動的ライブラリ、CLI

完了条件: 別の Zig プロジェクトと C プログラムから使える。

### 5. WASM

- `wasm32-freestanding` ビルド、JavaScript ラッパー
- メモリ上の DB と、バイト列での保存 / 読み込み

完了条件: Node または Bun から SQL を実行できる。

### 6. スキーマ機能

- `VIEW`、`TRIGGER`、外部キー、`ALTER TABLE`、UPSERT、`RETURNING`、`AUTOINCREMENT`
- 日付関数、`VACUUM`、`auto_vacuum`

完了条件: 対象機能の結果が SQLite と一致する。

### 7. 性能と堅牢性

- SQLite とのベンチマーク、バイナリサイズの計測
- 書き込み中の強制終了、複数プロセスの同時書き込み、壊れたファイルの読み込みの確認

完了条件: 強制終了や壊れたファイルで、異常終了やデータの破損が起きない。

### 8. 追加機能

- WAL
- `RIGHT` / `FULL JOIN`
- JSON 関数、ウィンドウ関数
- 生成列、`WITHOUT ROWID`

完了条件: 対象機能の結果が SQLite と一致する。

JSON 関数は、ビルドオプション `-Djson=false` でバイナリから外せる。

## 未対応

- WAL モードの DB を、`-shm` ファイルに書き込めない環境で開くこと
- `ALTER TABLE ... ADD / DROP CONSTRAINT`、`ALTER COLUMN`
- 列の名前変更と削除に伴う、ビューとトリガーの本体の書き換え。参照が壊れる変更はエラーにする。表の名前変更では書き換える
- 集約関数の引数の `ORDER BY`、副問い合わせから外側の問い合わせの集約を参照する式
- JSON5、JSONB、`json_error_position()`、`json_each` / `json_tree` の隠し列 (`json`、`root`)
- `json_each` / `json_tree` 以外のテーブル値関数 (`pragma_table_info()` など)、`EXPLAIN`、`ANALYZE` の統計
- `PRAGMA recursive_triggers`、`VACUUM INTO`、`VACUUM` によるページサイズの変更
- 式を対象にした UPSERT
- 再帰 CTE の `ORDER BY` で、中の `SELECT` の列名を使うこと

## 対象外

仮想テーブル、FTS、R-Tree、`ATTACH`、UTF-16、共有キャッシュ、ロード可能な拡張、Windows。
