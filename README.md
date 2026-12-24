# sqbyte

SQLite の主要機能を Zig で実装した、組み込み SQL データベース。SQLite 3 と同じファイル形式を読み書きする。

sqbyte は SQLite プロジェクトとは関係のない独立した実装で、SQLite のコードを含まない。

## リリースから入れる

[GitHub のリリース](https://github.com/misebox/sqbyte/releases) に、速度優先でビルドした次のファイルがある。

| ファイル | 中身 |
| --- | --- |
| `sqbyte-版-x86_64-linux.tar.gz`、`sqbyte-版-aarch64-macos.tar.gz` | `bin/` に CLI と sqbyte-web、`lib/` に C の静的・動的ライブラリ、`include/` にヘッダー |
| `sqbyte-版-wasm.tar.gz` | `sqbyte.wasm` と `sqbyte.js` |
| `sqbyte-版-SHA256SUMS` | 上のファイルの SHA-256 |

```sh
shasum -a 256 -c sqbyte-0.3.1-SHA256SUMS --ignore-missing
tar -xzf sqbyte-0.3.1-aarch64-macos.tar.gz
install -m 755 sqbyte-0.3.1-aarch64-macos/bin/* ~/.local/bin/
```

Windows では、まだビルドできない。

## ビルド

Zig 0.17.1 が必要。

```sh
zig build -Doptimize=fast                  # CLI と C ライブラリ (速度優先)
zig build -Doptimize=small -Dstrip=true    # CLI と C ライブラリ (サイズ優先)
zig build wasm                             # zig-out/wasm/ に sqbyte.wasm と sqbyte.js
zig build test
```

`-Djson=false` を付けると JSON 関数を含めない。約 19 KB 減る。

macOS では、動的ライブラリに `strip -x` を実行するとさらに約 50 KB 減る。

CLI と sqbyte-web は、`scripts/install.sh` で速度優先でビルドし、`~/.local/bin` に入れられる。

```sh
scripts/install.sh                     # 両方
scripts/install.sh cli                 # CLI だけ
PREFIX=/usr/local scripts/install.sh   # /usr/local/bin に入れる
```

sqbyte-web のビルドには bun が要る（[sqbyte-web](#sqbyte-web)）。

リリースのファイルは `scripts/release.sh` で作る。

```sh
scripts/release.sh build    # dist/ にリリースのファイルを作る
scripts/release.sh patch    # build が通ったら、build.zig.zon の版を上げて commit する (major、minor も)
```

`main` に push すると、`.github/workflows/release.yml` が、版のタグがまだなければ、テストと `scripts/release.sh build` を実行し、タグとリリースを作ってファイルを付ける。手動で実行すると、ビルドしたファイルを workflow の artifact にするだけで、タグとリリースは作らない。

## CLI

```sh
sqbyte app.db "SELECT * FROM users"
sqbyte -header app.db < script.sql
```

## Zig

```zig
// build.zig.zon に依存を追加し、build.zig で module("sqbyte") を import する
const sqbyte = @import("sqbyte");

const db = try sqbyte.Database.open(allocator, "app.db", .{});
defer db.close();
try db.exec("CREATE TABLE IF NOT EXISTS t(id INTEGER PRIMARY KEY, name TEXT)");

const statement = try db.prepare("SELECT id, name FROM t");
defer statement.deinit();
while (try statement.step()) {
    const id = statement.column(0).int;
    _ = id;
}
```

## C

API は [`include/sqbyte.h`](include/sqbyte.h) にある。SQLite の C API との互換性はない。

```c
sqbyte_db *db;
sqbyte_open("app.db", &db);
sqbyte_exec(db, "INSERT INTO t(name) VALUES('a')");
sqbyte_close(db);
```

## JavaScript (WASM)

メモリ上の DB だけを扱う。保存には `serialize()` のバイト列を使う。

```js
import { load } from "./sqbyte.js";

const { open } = await load(await (await fetch("sqbyte.wasm")).arrayBuffer());
const db = open();
db.exec("CREATE TABLE t(a)");
db.query("SELECT * FROM t WHERE a > ?", [1]);
const bytes = db.serialize();
```

## sqbyte-web

ブラウザーで DB の表と構造、ER 図を見て、表を編集し、SQL を実行する画面。HTML、JS、CSS と、ER 図を描く [rusterd](https://github.com/misebox/rusterd) の WASM を埋め込んだ 1 つのバイナリで動く。

```sh
zig build web -Doptimize=fast    # zig-out/bin/sqbyte-web
sqbyte-web app.db                # 表示された URL をブラウザーで開く
sqbyte-web app.db --port 0 --read-only
sqbyte-web app.db --host 0.0.0.0 --allow-host db.example   # ほかのマシンから開く。パスワードを聞く
```

ビルドには bun が要る。`zig build web` だけが bun を使い、ほかのステップは Zig だけでビルドできる。画面のソースは `web/ui/`、サーバーは `web/` にある。

- 既定のポートは 8080。`--port 0` は空いているポートを使う。
- ファイルがなければ、画面にその絶対パスを出し、作るかを確かめる。「Create」で空の DB を作って開き、「Cancel」ではファイルを作らない。確かめるまでは何も書かず、DB の API はエラー (`no database yet`) を返す。ディレクトリーがないか書き込めないときは、その理由を出す (ディレクトリーは作らない)。確かめる間にほかのプロセスがファイルを作ったときは、上書きせずにそのファイルを開き、そう知らせる。`--read-only` でファイルがなければ起動しない。
- 表の中身は、セルの数 (行数 × 列数) が 50,000 以下なら全行を読む。それより大きい表は、見えている範囲の 200 行ずつを、スクロールが止まってから読む。100 万行の表は 43 ms で開いた (Apple Silicon)。
- 列の見出しをクリックすると並べ替え、`WHERE` の式で絞り込める。いま見ている行を選ぶ `SELECT` 文を表の上に出し、SQL エディターに写せる。100 万行の表を、インデックスのない列で並べ替えて開くのに 0.31 秒、そのあと 200 行ずつ読むのに 0.09 秒かかった (Apple Silicon)。
- セルをダブルクリックするか Enter で直し、Tab で次のセルへ移り、Esc でやめる。行の追加、複製、削除もできる。変更はすぐには書かず、「保存」で 1 つのトランザクションにまとめて書く。保存の前に、実行する SQL を見て SQL エディターに写せる。どれかの文が失敗すると全体を戻し、失敗した文とエラーを出す。変更は残る。
- 行は rowid で見分ける。`WITHOUT ROWID` の表は主キーで見分ける。ビューと、rowid を列の名前で隠した表は編集できない。BLOB と生成列のセルは編集できない。
- 入力した値は、SQLite の CLI がリテラルを読むのと同じように読む。数に見えるものは数、それ以外は文字列にし、列の型の扱い (アフィニティー) に従って保存する。`TEXT` の列では、入力したとおりの文字列にする (`007` は `007` のまま)。NULL は「NULL」のボタンで入れる。空の文字列と NULL は表示で見分けられる。
- 選んだセルの値を右に出す。JSON の文字列は整形し、PNG、JPEG、GIF、WebP の BLOB は画像として出す。外部キーの値から参照先の行を開き、その行を参照している行も開ける。
- `--read-only` を付けると、DB を変える文 (`BEGIN` を含む) は実行せず、表の編集と取り込みもできない。
- ER 図は、表と外部キーから描く (ビューは描かない)。図の表をクリックするとその表を開く。表を選ぶと、その表と、参照する表、参照される表だけを描く。描く列 (表の名前だけ、主キー、主キーと外部キー、全部) を切り替え、SVG と PNG で保存できる。SQL エディターで DB を変えると描き直す。
- rusterd の名前は文字、数字、`_` だけなので、ほかの文字を含む表と列の名前は、その文字を `_` に変えて描く。
- SQL エディターは、構文を色分けし、表名、列名、キーワードを補完する (Ctrl+Space でも出す)。Cmd/Ctrl+Enter はカーソルのある文 (選んでいれば選んだ部分) を、Cmd/Ctrl+Shift+Enter は全体を実行する。結果はタブで最大 20 個残す。構文のエラーは、エディターの中で位置に印を付け、行と桁を出す。実行した SQL はブラウザーに履歴として 200 件まで残し、検索して呼び戻せる。
- 「Explain」は、カーソルのある文を `EXPLAIN QUERY PLAN` で実行し、結果を木の形で出す。
- ほかのプロセス (sqlite3 やアプリ) が DB を変えると、表の一覧、ER 図、表の行を読み直す。サーバーは DB ファイルと WAL ファイルの大きさ、更新時刻、ヘッダーの変更カウンターを 250 ms ごとに見る。sqlite3 で書いてから、待っている要求にサーバーが答えるまで 17〜34 ms だった (Apple Silicon)。保存していない編集がある表は読み直さず、ほかのプロセスが変えたことを知らせる。編集は消えない。
- 表と、SQL の結果 (読むだけの 1 文) を CSV、JSON、SQL (`CREATE TABLE` と `INSERT`) で全行ダウンロードできる。CSV と JSON の書き方は SQLite の CLI の `.mode csv` と `.mode json` と同じ。DB ファイルは、1 つの読み取りのトランザクションの中で読んだ写しをダウンロードする。
- CSV と JSON を、ある表か新しい表に取り込める。最初の 20 行と、どの欄をどの列に入れるかを確かめてから、1 つのトランザクションで入れる。CSV の値は SQLite の `.import` と同じく文字列として入れ、列の型に従って変わる。JSON の数は数、`true` と `false` は 1 と 0、オブジェクトと配列は JSON の文字列にする。
- Cmd/Ctrl+K のコマンドパレットで、表とビューを開く、SQL エディターと ER 図へ移る、実行、保存、取り消し、ダウンロード、取り込み、テーマの切り替えをキーボードだけで行える。

安全のため、次のようにする。

- 既定では `127.0.0.1` だけで待ち受ける。
- 既定では、起動ごとにランダムなトークンを作り、トークンを含む URL を表示する。トークンのない要求は断る。API はトークンを `x-sqbyte-token` ヘッダーで受ける。変更の知らせも、ヘッダーを付けられる fetch で待つ (EventSource はヘッダーを付けられない)。ダウンロードは fetch で受けたデータから作るので、トークンを URL に入れない。
- 既定では、`Host` ヘッダーが `localhost` か `127.0.0.1` と待ち受けているポートでない要求は断る (DNS リバインディングを防ぐ)。
- GET 以外の API の要求は、`Sec-Fetch-Site` が `same-origin` 以外のとき、または `Origin` がページのオリジンと違うときに断る。

`--host` で、ほかのマシンから開けるようにする。

- `--host` には待ち受ける IP アドレスを書く (`0.0.0.0` は全てのアドレス)。名前は書けない。
- パスワードが要る。環境変数 `SQBYTE_WEB_PASSWORD` から読み、なければ端末で入力を表示せずに聞く。どちらもなければ起動しない。コマンドラインの引数では受けない (`ps` で見えるため)。8〜1,024 文字。
- 表示する URL にトークンは付かない。ページを開くとパスワードを聞き、合えばセッションの Cookie (`HttpOnly`、`SameSite=Strict`、`Path=/`) を渡す。TLS は扱わないので `Secure` は付けない。
- API は、Cookie のセッションと、ログインのときに渡す CSRF トークンを `x-sqbyte-token` ヘッダーに付けた要求だけを通す。起動時のトークンは使わない。
- セッションはメモリーにだけ持ち、サーバーを止めると消える。1 時間要求がなければ終わる (開いている画面は変更の知らせを待ち続けるので、閉じるまで終わらない)。「Sign out」で終えられる。
- パスワードを間違えると、同じ IP アドレスからは 1 秒待たないと次を試せない。続けて間違えるたびに待つ時間を倍にし、5 分で止める。待つ間の要求には 429 を返す。間違えたことは、相手のアドレスと続けて間違えた回数を標準エラーに出す。
- `Host` は、IP アドレスで書いたものと `localhost` を通し、名前で開くときはその名前を `--allow-host` で渡す (何度でも書ける)。ほかの名前は断る (DNS リバインディングを防ぐ)。IP アドレスの `Host` は攻撃者の名前にならないので通す。
- 通信は暗号化しない HTTP なので、パスワードもデータもそのまま流れる。起動時にそう警告する。信頼できるネットワークの中か、TLS のプロキシーの後ろで使う。プロキシーの名前で開くときは、その名前を `--allow-host` で渡す。

## 対応範囲

- 表、生成列、インデックス (部分・式を含む)、ビュー、トリガー、外部キー、`ALTER TABLE`、`STRICT`、`WITHOUT ROWID`、`AUTOINCREMENT`
- `INNER` / `LEFT` / `RIGHT` / `FULL` / `CROSS` / `NATURAL JOIN`、副問い合わせ、複合 SELECT、CTE (再帰を含む)、集約、ウィンドウ関数
- UPSERT、`RETURNING`、`UPDATE FROM`、セーブポイント
- 文字列・数値・日付関数
- JSON 関数 (JSON5 の入力を含む)、`->` / `->>`、`json_each()` / `json_tree()`
- ロールバックジャーナルと WAL による復旧、複数プロセスからの利用 (ロックも SQLite と互換)
- `VACUUM`、`auto_vacuum` (`NONE` / `FULL` / `INCREMENTAL`)、`incremental_vacuum`
- `EXPLAIN QUERY PLAN` (`EXPLAIN` は対応しない)

`EXPLAIN QUERY PLAN` は、sqbyte のプランナーが選んだ計画を、SQLite と同じ列 (`id`、`parent`、`notused`、`detail`) で返す。文は実行しない。`detail` は SQLite と同じ書き方にするが、計画の作り方が違うので、次の点で SQLite と違う。

- FROM 句の副問い合わせ、ビュー、CTE は外側の問い合わせに展開しないので、常に `CO-ROUTINE` か `MATERIALIZE` の行がある
- `EXISTS` は結合に書き換えず、`CORRELATED SCALAR SUBQUERY` で示す
- インデックスのない結合のハッシュ表は `AUTOMATIC INDEX` (副問い合わせの行なら `AUTOMATIC COVERING INDEX`) で示す。`BLOOM FILTER` の行はない
- `GROUP BY` と `DISTINCT` は常にハッシュ表で集めるので、インデックスの順に読めるときも `USE TEMP B-TREE` の行がある
- 複合 SELECT は、並べ替えずに併合する `UNION` だけを `MERGE (UNION)` で示し、それ以外は `COMPOUND QUERY` で示す
- テーブル値関数は `SCAN 名前 VIRTUAL TABLE` で示す (`INDEX` の番号はない)。ウィンドウ関数の段は示さない
- 副問い合わせの番号は、内側と左のものから振る。複合 SELECT の各 SELECT には番号を振らないので、SQLite と番号がずれることがある
- `id` は 1 からの連番、`notused` は 0。CLI は行をそのまま出す (SQLite の CLI は木の形にする)

外部キーの検査は、SQLite と違って既定で有効になる。`PRAGMA foreign_keys = OFF` で、接続ごとに無効にできる。既存の違反は `PRAGMA foreign_key_check` で調べられる。

トリガーの入れ子は 100 段まで (SQLite は 1000 段)。

`auto_vacuum` の既定値は `NONE`。最初の表を作る前に `PRAGMA auto_vacuum = FULL` を実行すると有効になる。既存の DB では、続けて `VACUUM` を実行する。

`PRAGMA journal_mode = WAL` を実行すると、書き込み中も他の接続が読み取れる。この設定は DB ファイルに残る。`PRAGMA synchronous = NORMAL` と組み合わせるとコミットが速くなるが、電源が落ちたときに直前のコミットを失うことがある。WAL モードの DB は、同じマシンのプロセスだけで共有できる。

未対応の機能は [`docs/milestones.md`](docs/milestones.md) にまとめている。

## サイズと速度

macOS (Apple Silicon)、SQLite 3.55.0 と比較。

| | sqbyte | SQLite |
| --- | --- | --- |
| 動的ライブラリ (サイズ優先) | 511 KB | 911 KB |
| WASM | 527 KB (gzip 後 212 KB) | - |
| ソースコード | 約 22,000 行 | 約 128,000 行 |

18 種類のクエリの合計時間は SQLite (`-O2`) の約 0.9 倍 (キャッシュ 64 MB)。`GROUP BY` と並べ替えは約 0.4 倍、走査と結合は 0.9〜1.4 倍、挿入は 1.0〜1.2 倍、更新と削除は約 1.0 倍。準備済みの文で 1 行ずつ書くと、挿入・更新・削除は 1.0〜1.2 倍かかる。

`scripts/perf.py` は、起動、速度、メモリー、プランナーの 4 つを SQLite と比べる。

```sh
scripts/check/setup.sh
zig build -Doptimize=fast
python3 scripts/perf.py --sqlite tmp/check/sqlite/sqlite3
```

`scripts/check/setup.sh` は、比べる相手の SQLite を `tmp/check/` に取得してビルドする。結果を SQLite と比べるスクリプト (全体照合、ファズ、強制終了からの復旧) は `scripts/check/` にある。使い方は [scripts/check/README.md](scripts/check/README.md)。

47 項目の結果 (30 万行の表、キャッシュ 8 MB、SQLite を 1 とした比):

- 起動: CLI を起動して DB を開き、1 行読むまでの時間は 0.5〜0.7 倍。
- 速度: 16 項目の時間は 0.3〜1.3 倍。`UNION` は、全ての `SELECT` が 1 つの表を結果の列の順に読めるとき、並べ替えずに併合する (0.8 倍)。それ以外の `UNION` は全ての行を並べ替える (約 1.3 倍)。
- メモリー: `ORDER BY`、`GROUP BY`、`DISTINCT`、`UNION`、ウィンドウ関数、`CREATE INDEX`、同じ表への `INSERT ... SELECT` は、行やグループが `PRAGMA cache_size` の量に対して多くなると一時ファイルを使う (1.0〜1.5 倍)。ウィンドウ関数の 1 つの区切りの行は、全てメモリーに置く。インデックスのない結合は、行ごとに 16 バイトのハッシュ表をメモリーに置く (約 1.1 倍)。それ以外は 0.5〜1.2 倍。
- プランナー: インデックスで速くなる 18 項目の時間は 0.7〜1.3 倍。結合の順序は、表の大きさの見積もりから決める。`GLOB 'abc*'` と `LIKE 'abc%'` の前方一致は、列が `TEXT` のときにインデックスを使う (`LIKE` は `COLLATE NOCASE` のインデックス)。`a = ? OR b = ?` は、`OR` の全ての項がインデックスの先頭の列か rowid の等値条件を含むときに、項ごとにインデックスを使う。

ランダムな順にキーを入れたインデックスは、SQLite より空きの多いページになる。行とインデックスを合わせたファイルは約 10% 大きい。
