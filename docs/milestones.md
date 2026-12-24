# マイルストーン

sqbyte は SQLite の主要機能を Zig で実装した組み込み SQL データベースである。

## 目標

サイズと速度の値は目安とする。コードを複雑にする最適化より、単純さを優先する。サイズ、速度、機能のどれか 1 つを常に優先することはせず、変更ごとに得るものと失うものを比べて決める。

| 項目 | 目標 | 現在 | SQLite 3.55.0 |
| --- | --- | --- | --- |
| 動的ライブラリ (サイズ優先) | 数値目標なし | 511 KB (`strip -x` の後は 455 KB) | 911 KB (`-Os`) |
| 速度 (18 種類のクエリの合計) | SQLite と同等以上 | 約 0.9 倍の時間 | `-O2` ビルド、キャッシュ 64 MB |
| 速度 (全件の `UPDATE`) | SQLite の 2 倍以下 | 約 1.0 倍の時間 | `-O2` ビルド |
| 起動、速度、メモリー、プランナー (`scripts/perf.py` の 47 項目) | SQLite より劣る項目がない | 劣る項目なし | `-O2` ビルド、キャッシュ 8 MB |
| コード量 | 数値目標なし | 約 22,000 行 | 約 128,000 行 |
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
- `EXPLAIN QUERY PLAN`

完了条件: 対象機能の結果が SQLite と一致する。

`EXPLAIN QUERY PLAN` は、sqbyte のプランナーが選んだ計画を返す。計画の作り方が SQLite と違うので、行が SQLite と一致するのは同じ計画を選んだときだけ。違いは README の「対応範囲」にまとめている。

JSON 関数は、ビルドオプション `-Djson=false` でバイナリから外せる。

JSON5 の入力は、読むときに標準の JSON に直す。そのため、次の 2 つが SQLite と違う。

- `json_each` / `json_tree` の `fullkey` と `path` は、キーのエスケープを標準の JSON の書き方で返す (`\x41` は `\u0041` になる)
- 64 ビットに入らない 16 進数の `json_type` は `real` (SQLite は `integer`)

## 未対応

- WAL モードの DB を、`-shm` ファイルに書き込めない環境で開くこと
- 副問い合わせから外側の問い合わせの集約を参照する式
- JSONB、`json_error_position()`、`json_each` / `json_tree` の隠し列 (`json`、`root`)
- スキーマを読む PRAGMA (`table_info`、`table_xinfo`、`table_list`、`index_list`、`index_info`、`foreign_key_list`、`database_list`) 以外の `pragma_*()` テーブル値関数、`EXPLAIN` (`EXPLAIN QUERY PLAN` は対応する)、`ANALYZE` の統計
- `INTERSECT`、`EXCEPT`、`ORDER BY` の照合順序が列と違う `UNION`、ウィンドウ関数の 1 つの区切りで、行を一時ファイルに出すこと (全ての行をメモリーに置く)
- インデックスのない結合で、ハッシュ表を一時ファイルに出すこと (行ごとに 16 バイトをメモリーに置く)
- 結合、集約、`DISTINCT` を含む `SELECT` や、`INTERSECT`、`EXCEPT` を、インデックスの順に読んで併合すること (全ての行を並べ替える。併合するのは、1 つの表を読むだけの `SELECT` を `UNION` だけでつないだもの)
- `OR` の項が範囲条件や `IN` だけのときに、項ごとにインデックスを使うこと (等値条件を含む項だけが対象)
- `PRAGMA case_sensitive_like` (`LIKE` は常に ASCII の大文字と小文字を区別しない)
- `VACUUM INTO`、`VACUUM` によるページサイズの変更
- トリガーの入れ子は 100 段まで (SQLite は 1000 段)。`PRAGMA recursive_triggers = ON` での再帰も同じ

## 対象外

仮想テーブル、FTS、R-Tree、`ATTACH`、一時表 (`TEMP`)、UTF-16、共有キャッシュ、ロード可能な拡張、Windows。

スキーマは `main` だけがある。`temp.t` のように `main` 以外のスキーマ名を付けた名前は、存在しないものとして扱う。ビューとトリガーの定義に `temp.t.a` のような列を書くと、作るときにエラーにする (SQLite は使うときにエラーにする)。
