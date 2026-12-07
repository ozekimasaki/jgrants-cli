---
name: jgrants
description: Search Japanese public subsidies and download their application documents with the jgrants CLI (jGrants / JST 補助金ポータル). Use when the user asks about 補助金・助成金・公募, which subsidies are 受付中 or their 締切, a 補助金番号, or wants 交付要綱・申請様式 downloaded or summarized — e.g. 「受付中の補助金を締切順に5件」「このIDの添付を取って要約」.
compatibility: Requires the jgrants CLI (installed with mise as ubi:ozekimasaki/jgrants-cli, or built from github.com/ozekimasaki/jgrants-cli with Zig 0.17.1) and network access to api.jgrants-portal.go.jp.
metadata:
  author: Masaki Ozeki
  homepage: https://github.com/ozekimasaki/jgrants-cli
  version: "1.0.0"
---

# jgrants

Search the jGrants API and fetch subsidy attachments. Endpoints, field types, measured sizes/timings and limits: [references/api.md](references/api.md).

## Locate the binary

`jgrants` is installed with mise (`ubi:ozekimasaki/jgrants-cli`, version pinned in `~/.config/mise/config.toml`). The shim `~/.local/share/mise/shims/jgrants` is on PATH once `eval "$(mise activate zsh)"` has run (it is in `~/.zshrc`). Run the bare `jgrants`. If it is missing:

1. `GITHUB_TOKEN=$(gh auth token) mise install` — the repository is private, so the release download needs the token.
2. A checkout: `cd ~/lab/jgrants-cli && zig build -Doptimize=ReleaseSafe`, then `~/lab/jgrants-cli/zig-out/bin/jgrants` (or `./zig-out/bin/jgrants` from that directory).

## Commands

| Task | Command |
| --- | --- |
| Open subsidies, soonest deadline first | `jgrants search --keyword 補助金 --acceptance 1 --sort acceptance_end_datetime --order ASC --tz Asia/Tokyo -f table` |
| All fields (machine-readable) | `-f jsonl` (one record per line) or `-f json` |
| CSV for a spreadsheet | `-f csv -o out.csv` |
| Filter area / industry / employees | `--area 東京都 --industry 医療、福祉 --employees 従業員数の制約なし` |
| Download one subsidy's attachments | `jgrants get <id> --out-dir <dir> [--markdown] [--unzip]` |
| Bulk download a keyword's results | `jgrants export --keyword <kw> --acceptance 1 --out-dir <dir> --jobs 4 --rate 3 [--resume]` |

`get` writes `<out-dir>/<id>/<attachments>` plus `manifest.json` (title, detail HTML, meta, attachment SHA-256). `export` additionally writes `list.jsonl` (the search records) and one directory per ID.

## Argument mapping (Japanese request → flag)

| Request | Flag |
| --- | --- |
| 受付中 / 募集中 / 今申し込める | `--acceptance 1` (required; `0` = closed) |
| 締切が近い順 / 締切順 | `--sort acceptance_end_datetime --order ASC` (sorted by the CLI; null deadlines last) |
| 締切が遅い順 | `--sort acceptance_end_datetime --order DESC` |
| 上限額が大きい順 | `--sort subsidy_max_limit --order DESC` |
| 5件 / 10件 | fetch all, then take the first N (`head -n 5`) |
| 東京都 / 全国 | `--area 東京都` / `--area 全国` |
| 業種 | `--industry <API value>`, e.g. `医療、福祉` |
| 従業員数 | `--employees <API value>`, e.g. `従業員数の制約なし` |
| 用途 | `--use-purpose <API value>`, e.g. `設備整備・IT導入をしたい` |
| 実施機関 | `--institution-name <name>` |
| 日本時間で表示 | `--tz Asia/Tokyo` (default is UTC) |
| 補助金番号（S-00001291）で探す | search a distinctive word from the title, then match the `name` field |

`--keyword` is required and must be 2–255 characters. When the user gives no keyword, use `補助金` (or `助成金`) as the broad term.

## Reading the output

- `name` is the 補助金番号 (`S-00001291`), not the `id`. Keep both: `id` addresses the API and the official page; `name` identifies the subsidy in prose.
- `subsidy_max_limit` is in yen. `0` is an API value — show `0`, don't infer "no limit".
- Times are UTC unless `--tz` is given. Always pass `--tz Asia/Tokyo` and label results JST.
- Table columns: ID, ACCEPTANCE_END, MAX, AREA, TITLE. Titles are truncated at 56 display columns; switch to jsonl when the full title matters.
- Exit codes: `0` OK, `2` invalid arguments, `3` zero results, `4` network failure, `5` partial failure. `3` is a normal answer, not an error.
- Progress goes to stderr; stdout carries only the data.

## Cautions

1. **Never invent values.** Amounts, deadlines and subsidy numbers must be exactly the API values. If a field is missing or `0`, say so; do not fill it from memory or from a web summary.
2. **UTC → JST for display.** Use `--tz Asia/Tokyo` and mark times as JST (e.g. `2026-12-28T17:00:00+09:00`).
3. **Zero results are normal.** The API returns HTTP 200 with an empty `result` array for a keyword with no matches *and* for a nonexistent ID. Report "0件" / "該当なし"; never call it an API error.
4. **Attachments: download first, read only what is needed.** `manifest.json` already holds the detail HTML. `--markdown` extracts each PDF's text layer with the bundled PDFium and writes `<name>.md` next to the PDF; read those `.md` files and never paste whole documents into the reply. A PDF whose manifest `note` is `本文なし（画像PDF）` has no text layer: say so and do not summarize it. Extraction is built in; do not run `pip`, `brew install`, or any other installer.
5. **Cite the subsidy number and official page.** Every subsidy answer includes its `name` and a URL: `meta.front_subsidy_detail_page_url` from `manifest.json` when present, otherwise `https://www.jgrants-portal.go.jp/subsidy/<id>`. Do not use another URL shape.
6. **A few records are too large.** A per-token 32 MiB cap rejects very large detail records (e.g. `a0WJ200000CDXEmMAP`, 66 MB body) with `ValueTooLong`. Return exactly this: 「このIDは本文が約66MBで32MiBの上限を超えるため取得できません（ValueTooLong）。公式ページで確認してください」 followed by `https://www.jgrants-portal.go.jp/subsidy/<id>`. Do not retry, do not claim attachments were saved.
7. **No paging.** The API returns every match in one response (135 for `補助金` on 2026-12-07; the count changes over time). Take the first N locally; don't loop pages.
8. **Sorting happens in the CLI.** The endpoint ignores `sort`/`order` and rejects any field except the two datetime fields with HTTP 400, so the CLI fetches every match and sorts locally. `--sort` accepts `id`, `title`, `name`, `institution_name`, `acceptance_start_datetime`, `acceptance_end_datetime`, `subsidy_max_limit`, `target_area_search`, `target_number_of_employees`; anything else exits 2. Null/empty/unparseable values sort last in both directions, and ties break by `id` ascending.

## Workflows

**「受付中の補助金を締切順に5件」**

1. `jgrants search --keyword 補助金 --acceptance 1 --sort acceptance_end_datetime --order ASC --tz Asia/Tokyo -f jsonl | head -n 5`
2. Answer as a short list or table: 補助金番号 (`name`), title, deadline (JST), max amount (yen, verbatim), area, official URL.

**「このIDの添付を取って要約」**

1. `jgrants get <id> --out-dir /tmp/jgrants/<id> --markdown` (or the full path from "Locate the binary" if `jgrants` is missing).
2. Read `manifest.json` (title, detail, meta, attachments) and the `<name>.md` files that `get` wrote next to the PDFs.
3. Summarize purpose, eligibility, amount and deadline from the detail HTML and the extracted `.md` text. List the saved files; for a PDF noted `本文なし（画像PDF）`, say it has no text layer and leave it out of the summary. Include the official URL.
4. `manifest.json` has the `id` but no `name` (補助金番号). When the answer needs the number, run `search --keyword <a distinctive word from the title> --acceptance 1 -f jsonl` and match the record whose `id` equals it; if no record matches, quote the `id` and say the number was not found.
