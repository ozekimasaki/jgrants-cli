# jgrants-cli

jGrants（JST 補助金ポータル）の公開 API を検索し、補助金の詳細と添付書類を保存する CLI。Zig 製の単一バイナリで、API キーは不要。

- 検索: `search` — キーワード・受付状況・締切順などの条件で一覧を取得
- 詳細取得: `get` — 1 件の詳細と添付ファイル、`manifest.json` を保存
- 一括取得: `export` — 検索結果の全件をレート制限付きで保存（再開可能）

Qoder 用のスキルも同梱している（`skill/jgrants/`）。

## 必要条件

- 対応プラットフォームは macOS 15 以降（arm64）のみ。同梱の PDFium がこのターゲット向けの静的ライブラリなので、他のプラットフォームではそのままはビルドできない。
- ソースからビルドする場合: Zig 0.17.1
- PDF のテキスト抽出は同梱の PDFium（静的ライブラリ）で行う。外部の `pdftotext` などは不要。

## インストール

### プリビルトバイナリ（macOS arm64）

GitHub Releases にビルド済みバイナリを置いている。v0.2.0 のアセットは次の 2 つ:

| アセット | 内容 |
| --- | --- |
| `jgrants-aarch64-apple-darwin` | macOS 15 以降（arm64）のバイナリ。5,082,712 バイト |
| `jgrants-aarch64-apple-darwin.sha256` | SHA-256 チェックサム |

リポジトリが private のため、ダウンロードには認証済みの `gh` などが要る。macOS 以外や別アーキテクチャ向けのアセットは無く、その場合はソースからビルドする。

```sh
gh release download v0.2.0 --repo ozekimasaki/jgrants-cli \
  --pattern 'jgrants-aarch64-apple-darwin*'
shasum -a 256 jgrants-aarch64-apple-darwin
# 81f379ab4880051fd040d58e898d6243fb918754244d94d4907b6924e3eba59c
chmod +x jgrants-aarch64-apple-darwin
mkdir -p ~/.local/bin
install -m 755 jgrants-aarch64-apple-darwin ~/.local/bin/jgrants
```

`~/.local/bin` が PATH に無ければ追加する（例: `~/.zshrc` に `export PATH="$HOME/.local/bin:$PATH"`）。`.sha256` はパスを含む形式なので、`shasum -c` ではなく上のハッシュと目視で比べる。

### ソースからビルド

Zig 0.17.1 を PATH に置いてビルドする。

```sh
zig build -Doptimize=ReleaseSafe   # -Dstrip=true を足すと 5,082,712 バイト
zig build test                     # 51 tests
```

バイナリは `zig-out/bin/jgrants`。直接動かすか、PATH の通った場所へ置く。

```sh
./zig-out/bin/jgrants --version
mkdir -p ~/.local/bin
install -m 755 zig-out/bin/jgrants ~/.local/bin/jgrants
```

ReleaseSafe のバイナリは 5,531,832 バイト、`-Dstrip=true` で 5,082,712 バイト。PDFium は静的リンクされ、実行時に `libpdfium.dylib` を要求しない（`otool -L` はシステムのフレームワークと libSystem のみ）。

## 動作確認

```sh
jgrants --version        # jgrants 0.2.0

# 受付中を締切の近い順に
jgrants search --keyword 補助金 --acceptance 1 \
  --sort acceptance_end_datetime --order ASC --tz Asia/Tokyo -f table
```

## 使い方

```sh
# 受付中を締切の近い順に（日本時間で表示）
jgrants search --keyword 補助金 --acceptance 1 \
  --sort acceptance_end_datetime --order ASC --tz Asia/Tokyo -f table

# 全フィールドを JSON Lines で
jgrants search --keyword DX --acceptance 1 -f jsonl

# 条件を追加
jgrants search --keyword 補助金 --acceptance 1 \
  --area 東京都 --industry 医療、福祉 --employees 従業員数の制約なし

# 1 件の詳細と添付を保存
jgrants get a0WJ20000087jeOMAQ --out-dir ./out

# 検索結果をまとめて保存（4 並列・3 req/s、--resume で再開）
jgrants export --keyword DX --acceptance 1 --out-dir ./out --jobs 4 --rate 3 --resume
```

`--keyword` は 2〜255 文字（1 文字は API が 400 を返すため CLI が事前に拒否）。`--acceptance` は必須で、`1` が受付中、`0` が受付終了。

`--sort`/`--order` は CLI 側のソート。一覧 API は `sort`/`order` を無視し、日時 2 種類以外のフィールドは HTTP 400 で拒否するため、CLI は全件取得後に並べ替える。指定できるのは `id` `title` `name` `institution_name` `acceptance_start_datetime` `acceptance_end_datetime` `subsidy_max_limit` `target_area_search` `target_number_of_employees`。null・空・解釈不能な値は昇順降順どちらでも末尾、同値は `id` 昇順で安定する。

### 出力形式

`search` の `-f/--format` は `json`（既定）・`jsonl`・`csv`・`table`。`-o/--out` でファイルへ書き出す。日時は既定で UTC、`--tz Asia/Tokyo`（または `UTC`、`+09:00`）で変換される。

`table` の列は `ID  ACCEPTANCE_END  MAX  AREA  TITLE`。TITLE は表示幅 56 桁で切り詰められる（全角は 2 桁）。全文が必要なら jsonl を使う。

### 保存されるもの

`get` / `export` は `<out-dir>/<id>/` に添付ファイルと `manifest.json` を書く。`manifest.json` には次が入る。

- `title`、`detail`（HTML）
- `meta`（用途・業種・従業員数・地域・実施機関・`front_subsidy_detail_page_url`・`subsidy_max_limit`）
- `attachments[]`（`field`、`name`、`file`、`bytes`、`sha256`）

`export` はさらに `list.jsonl`（検索結果そのもの）を書く。`--resume` は `manifest.json` が `complete` の ID をスキップする。`--markdown` は各 PDF のテキスト層を同梱の PDFium で抽出し、`<名前>.md` を PDF の隣に書く。テキスト層が無い画像 PDF・スキャン PDF は `.md` を書かず、manifest の `note` に `本文なし（画像PDF）` と記録する。`--unzip` は ZIP を展開する（200 エントリ / 合計 256 MiB / 1 エントリ 64 MiB の上限）。

ファイル名はパス区切りや制御文字を `_` に置換し、重複には連番を付ける。出力先ディレクトリの外へは書かない。

### 終了コード

| コード | 意味 |
| --- | --- |
| 0 | 成功 |
| 2 | 引数エラー |
| 3 | 0 件（正常系。存在しない ID もこれ） |
| 4 | ネットワーク失敗 |
| 5 | 一部失敗（`export` で個別 ID が失敗。詳細は stderr） |

進捗は stderr、データは stdout に出す。

## アンインストール

置いたバイナリを消すだけでよい。状態を持つファイルは `get` / `export` の出力先にしかない。

```sh
rm ~/.local/bin/jgrants
```

mise で入れた場合は「任意: mise で管理する」の手順で外す。

## API の注意点

- 検索はページングが無く、1 リクエストで全件返る。件数は募集状況で変わる（2026-12-07 時点で `補助金` は 135 件、約 1.0 秒・69 KB）。
- 存在しない ID は 404 ではなく **HTTP 200 + 空の `result`**。0 件はエラーではない。
- 日時は UTC の RFC 3339。`--tz` で表示だけを変換する。
- `subsidy_max_limit: 0` は API の値であり「上限なし」を意味すると決めつけない。
- `name` が補助金番号（`S-00001291`）。`id` は API と公式ページの識別子。
- 公式ページの URL は詳細の `front_subsidy_detail_page_url`（例: `https://www.jgrants-portal.go.jp/subsidy/{id}`）を使う。API が返す値であり、URL を組み立てて推測しない。

## 制限

- JSON の 1 トークンあたり 32 MiB の上限を設けている（メモリ保護のため）。これを超える詳細は `ValueTooLong` で失敗する。実測では `a0WJ200000CDXEmMAP` の本文が 66 MB、Base64 添付が 38.8 MB あり、この ID は取得できない。
- `export` のレートは 2〜4 req/s（既定 3）。バックオフと `Retry-After` に対応する。
- PDF のテキスト抽出は同梱の PDFium（静的リンク）で行う。画像 PDF・スキャン PDF にはテキスト層が無いため抽出できず、`本文なし（画像PDF）` と明示して要約しない。Excel・Word などはそのまま保存する。

## 任意: mise で管理する

mise でバージョンを固定したい場合の任意手順。`ubi` バックエンドを使う。リポジトリが private なため、インストールと更新では GitHub トークン（`GITHUB_TOKEN`）を渡す。

```sh
GITHUB_TOKEN=$(gh auth token) mise use -g "ubi:ozekimasaki/jgrants-cli[exe=jgrants]@0.2.0"
jgrants --version   # 0.2.0
```

`~/.config/mise/config.toml` には次のように書かれる:

```toml
[tools]
"ubi:ozekimasaki/jgrants-cli" = { version = "0.2.0", exe = "jgrants" }
```

更新: `GITHUB_TOKEN=$(gh auth token) mise upgrade ubi:ozekimasaki/jgrants-cli`

`ubi` バックエンドは mise 2027.1.0 で廃止予定で、後継は `github:ozekimasaki/jgrants-cli`（書き方は同じ `[exe=jgrants]@<version>`）。

アンインストール:

```sh
mise unuse -g ubi:ozekimasaki/jgrants-cli
mise uninstall ubi:ozekimasaki/jgrants-cli@0.2.0
```

`unuse` は未使用になったインストールも prune する。設定だけ消してインストールを残すなら `--no-prune` を付ける。

## Qoder スキル

`skill/jgrants/SKILL.md` が CLI の使い方と回答時の注意（API 値のまま表示、UTC→JST、0 件は正常、添付は必要なときだけ読む、補助金番号と公式 URL を添える）をまとめている。`skill/jgrants/references/api.md` にエンドポイント・パラメータ・実測値・制限を置いた。

導入:

```sh
mkdir -p ~/.qoder/skills/jgrants
cp -R skill/jgrants/. ~/.qoder/skills/jgrants/
```

自然文（例:「受付中の補助金を締切順に5件」）からスキルが起動し、`~/.local/bin/jgrants` を呼ぶ。

## 構成

```
src/main.zig      エントリポイント、終了コード
src/args.zig      引数解析（I/O なし）
src/api.zig       HTTP クライアント、検索 JSON の型付きパース
src/detail.zig    詳細ストリーミング、添付の Base64 デコード、manifest
src/cmd.zig       search / get / export
src/pdfium.zig    PDF 本文抽出（PDFium C API、UTF-16LE→UTF-8）
src/output.zig    json / jsonl / csv / table
src/b64.zig       ストリーミング Base64
src/zipx.zig      ZIP 展開（上限付き）
src/ratelimit.zig レート制限・バックオフ
src/sanitize.zig  ファイル名・パスの安全化
src/timefmt.zig   RFC 3339 の解析とタイムゾーン変換
src/tests.zig     テスト集約
vendor/pdfium/    静的 libpdfium.a、ライセンス、出所の記録
```

## ライセンス

このリポジトリ自体のライセンスは定めていない。

同梱する PDFium は BSD-3-Clause（Copyright 2014 The PDFium Authors）。全文は `vendor/pdfium/LICENSE`、依存コンポーネント（ICU、freetype、harfbuzz、libjpeg-turbo、libpng、OpenJPEG、lcms、zlib など）のライセンスは `vendor/pdfium/licenses/`、帰属の要約は `vendor/pdfium/NOTICE` に置く。静的アーカイブの出所・ビルド条件・ハッシュは `vendor/pdfium/README.md` に記録している。

public にする場合は、libviprs-dep の配布アーカイブではなく upstream の PDFium から自前で static ビルドしたものに切り替える。
