# SQLite と比べる確認用のスクリプト

sqbyte の結果とファイルを SQLite 3.55.0 と比べる。SQLite のソースとテストはリポジトリに入れず、`tmp/check/` に取得する。作業用のファイルも全て `tmp/check/` に置く。作業用の DB は実行ごとに `tmp/check/run-*/` に作り、終わると消すので、並行して動かしてもぶつからない。`corrupt.py` は異常終了や無限ループになった DB を、`crash_journal.py` と `crash_wal.py` は失敗したときの DB を、そこに残す。

## 準備

```sh
scripts/check/setup.sh        # SQLite を取得して tmp/check/sqlite にビルドする
zig build -Doptimize=fast     # 比べる sqbyte の CLI (zig-out/bin/sqbyte)
```

`zig build test` と `zig build -Djson=false` は `zig-out/bin/sqbyte` をデバッグビルドで置き換える。その後に比べるときは、ビルドし直す。別の CLI を比べるときは、環境変数 `SQBYTE` にパスを入れる。

## スクリプト

| スクリプト | 内容 |
| --- | --- |
| `compare.py [--update] [テスト名...]` | SQLite の `.test` から取り出した SQL を両方で実行し、ブロックごとに比べる。`known-differences.txt` にない違いがあれば失敗する |
| `compare_sql.py [SQL ファイル...]` | SQL ファイルを両方の CLI で実行して出力を比べる。省くと `cases/` の全て |
| `fuzz_generated.py SEED 件数 表示数 [--without-rowid]` | 生成列と `WITHOUT ROWID` の表への、ランダムな書き込み |
| `fuzz_join.py SEED 件数` | ランダムな外部結合 |
| `fuzz_window.py SEED 件数 表示数` | ランダムなウィンドウ関数 |
| `fuzz_json.py SEED 件数 表示数` | ランダムな JSON とパス |
| `crash_journal.py 回数 [synchronous]` | 書き込み中に強制終了し、ジャーナルから復旧できるかを確かめる |
| `crash_wal.py 回数 [synchronous]` | 同じことを WAL モードで確かめる |
| `corrupt.py 回数 [乱数の種] [auto_vacuum]` | DB ファイルを壊して開く。`zig build -Doptimize=safe` のビルドで実行する |

性能は `scripts/perf.py --sqlite tmp/check/sqlite/sqlite3` で比べる。

## 全体照合の仕組み

`compare.py` は、`names.txt` のテストごとに次のことを行う。

1. `extract.tcl` が `.test` を Tcl で動かし、実行した SQL を順に書き出す
2. `record`（`record.c`）が、その SQL を SQLite で実行した結果を書き出す
3. `replay`（`replay/`）が、同じ SQL を sqbyte で実行した結果を書き出す。テストが作る DB ファイルは、テストごとのディレクトリーに置く
4. 結果をブロックごとに比べ、違いを `tmp/check/report.txt` に書く

`EXPLAIN QUERY PLAN` の行は、木の形と `detail` だけを比べる。`id` と `notused` は SQLite の内部の値なので比べない。プランナーの選ぶ計画が SQLite と違うブロックは、`known-differences.txt` に入れてある。

1 と 2 の結果は `tmp/check/corpus/` に残り、次からは 3 と 4 だけを行う。`known-differences.txt` は、既知の違いの「テスト名 #ブロック番号」の一覧。違いを直したか、受け入れると決めたら、`--update` で置き換える。
