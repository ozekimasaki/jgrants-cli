# jGrants API and CLI reference

Measured against the live API on 2026-12-07 (JST). Counts and sizes drift as listings open and close.

## Base URL

`https://api.jgrants-portal.go.jp/exp`

Public API: no key, no authentication, HTTPS only.

## Endpoints

| Purpose | Request |
| --- | --- |
| List / search | `GET /v1/public/subsidies` |
| Detail | `GET /v2/public/subsidies/id/{id}` |

Response envelope (both endpoints):

```json
{
  "metadata": { "type": "https://developers.digital.go.jp/documents/jgrants/api/",
                "resultset": { "count": 135 } },
  "result": [ ... ]
}
```

`result` is an array for search and an object for detail.

## Query parameters (search)

| Parameter | Required | Value | CLI flag |
| --- | --- | --- | --- |
| `keyword` | yes | 2–255 characters; 1 character → HTTP 400 | `--keyword` / `-k` |
| `acceptance` | yes | `1` = currently accepting, `0` = closed | `--acceptance` |
| `sort` | yes | only `acceptance_end_datetime` or `acceptance_start_datetime`; anything else (or omitting it) → HTTP 400 | `--sort` (client-side) |
| `order` | yes | `ASC` / `DESC`, default `ASC` | `--order` (client-side) |
| `use_purpose` | no | API value, e.g. `設備整備・IT導入をしたい` | `--use-purpose` |
| `industry` | no | API value, e.g. `医療、福祉` | `--industry` |
| `target_number_of_employees` | no | API value, e.g. `従業員数の制約なし` | `--employees` |
| `target_area_search` | no | e.g. `東京都`, `全国` | `--area` |
| `institution_name` | no | exact-ish institution name | `--institution-name` |

The CLI passes filter values through unchanged; it does not validate the value vocabulary. Values must come from the API (a result record shows valid examples), never be guessed.

The endpoint accepts `sort`/`order` but returns records in an arbitrary order (verified 2026-12-07: `acceptance_end_datetime&order=ASC` still starts at 2027-05-31). The CLI therefore sorts all fetched records client-side; the API request always carries `acceptance_end_datetime` unless `--sort acceptance_start_datetime` is given. Supported client-side fields: `id`, `title`, `name`, `institution_name`, `acceptance_start_datetime`, `acceptance_end_datetime`, `subsidy_max_limit`, `target_area_search`, `target_number_of_employees`. Null/empty/unparseable values sort last in both directions; ties break by `id` ascending.

No pagination: one request returns every match.

## Record fields (search)

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Salesforce-style ID; used by detail and the official page |
| `name` | string | 補助金番号, e.g. `S-00001291` |
| `title` | string | subsidy title |
| `institution_name` | string / null | often null in list results |
| `acceptance_start_datetime` | string / null | RFC 3339, UTC (`...Z`) |
| `acceptance_end_datetime` | string / null | RFC 3339, UTC |
| `subsidy_max_limit` | number / null | yen; `0` is a real value |
| `target_area_search` | string / null | e.g. `東京都`, `全国` |
| `target_number_of_employees` | string / null | e.g. `従業員数の制約なし` |
| `use_purpose`, `industry` | string / null | only on some records |

## Detail fields

`result` object: `id`, `title`, `detail` (HTML), `use_purpose`, `industry`, `target_number_of_employees`, `target_area_search`, `institution_name`, `subsidy_max_limit`, `front_subsidy_detail_page_url`, plus attachment arrays:

- `application_guidelines` — 実施要綱 / guidelines
- `outline_of_grant` — 交付要綱
- `application_form` — 申請様式 and related forms

Each entry is `{ "name": "<filename>", "data": "<Base64>" }`; `data` may be null.

Official page URL: `https://www.jgrants-portal.go.jp/subsidy/{id}` — verified HTTP 200 for an existing ID, and equal to `front_subsidy_detail_page_url`.

## Quirks

- **Nonexistent ID:** HTTP 200 with `"result": []` and `resultset.count: 0`. Not a 404.
- **Keyword with no matches:** HTTP 200 with an empty array. Exit code 3 in the CLI — a normal answer.
- **1-character keyword:** HTTP 400 `{"message":"Bad request"}`. The CLI rejects it first (exit 2).
- **Times:** always UTC strings; the CLI converts for display with `--tz Asia/Tokyo` (or `UTC`, `+HH:MM`).
- **`subsidy_max_limit: 0`:** keep as 0; don't reinterpret.
- **`institution_name`:** null for many list records; the detail/meta usually has it.
- **HTML detail:** `detail` is rich HTML, not Markdown.

## CLI output shapes

`search -f jsonl` (one line per record, times in the requested zone):

```json
{"id":"a0W2x000005iqyXEAQ","title":"EMPの普及促進に係る補助金（新）","name":"S-00001291","institution_name":null,"acceptance_start_datetime":"2026-03-31T15:00:00+00:00","acceptance_end_datetime":"2027-05-31T14:59:00+00:00","subsidy_max_limit":51900000,"target_area_search":"東京都","target_number_of_employees":"従業員数の制約なし"}
```

`table` columns: `ID  ACCEPTANCE_END  MAX  AREA  TITLE` (title truncated at 56 display columns; East Asian wide characters count as 2).

`get` directory:

```
<out-dir>/<id>/
  manifest.json
  <sanitized attachment filenames>
  <name>.md          (with --markdown, only when the PDF has a text layer)
```

`manifest.json` keys: `status` (`complete`), `id`, `url` (detail API URL), `fetched_at`, `title`, `detail` (HTML), `meta` (`use_purpose`, `industry`, `target_number_of_employees`, `target_area_search`, `institution_name`, `front_subsidy_detail_page_url`, `subsidy_max_limit`), `attachments[]` (`field`, `name`, `file`, `bytes`, `sha256`, optional `note`).

`export` writes the same per-ID directories plus `list.jsonl` (the search records).

## Measured performance (2026-12-07)

| Operation | Result |
| --- | --- |
| `search --keyword 補助金 --acceptance 1` | 135 records, 69,009 bytes, ~1.0 s |
| same, earlier same day | 146 records, 67,682 bytes, ~1.4 s |
| `search --keyword DX --acceptance 1` | 9 records |
| `search --keyword 量子` / `宇宙` / `ドローン` | 1 / 4 / 0 records |
| `get` typical record | 14 attachments, 1,270,077 bytes, ~1.07 s |
| `export --keyword DX --acceptance 1 --jobs 4 --rate 3` | 8 fetched + 1 failed (ValueTooLong) in 10.7 s |
| `export --resume` on the same directory | 0 fetched, 8 skipped, 1 failed (ValueTooLong) in 7.8 s |
| largest detail seen | 66,324,695 bytes; one Base64 token of 38,791,324 chars (`a0WJ200000CDXEmMAP`) |

### PDF text extraction (`get --markdown`)

PDFium (static, chromium branch 8085) extracts the text layer with the six-call C API; text arrives as UTF-16LE and is converted to UTF-8. Measured on `a0WJ20000087jeOMAQ` (2026-12-07):

| File | Pages | Extracted chars (UTF-16 units) | `.md` bytes |
| --- | --- | --- | --- |
| 実施要綱.pdf | 1 | 825 | 2,257 |
| 補助金交付要綱.pdf | 10 | 8,107 | 22,440 |
| 仕入控除税額報告の手引き…pdf | 26 | 13,195 | 29,103 |

- The `attachments[].note` becomes `markdown: <name>.md (<chars> chars, <pages> pages)`.
- An image-only/scanned PDF has no text layer: no `.md` is written, the note is `本文なし（画像PDF）`, and stderr says `no text layer in <file> (image-only PDF)`.
- A PDF that fails to load or extract gets `markdown failed: <error>`; the raw PDF is kept.
- No external `pdftotext`, pypdf, or installer is involved.

## Limits and failure modes

- **Per-token JSON cap: 32 MiB** (`max_value_len`). Some detail records exceed it, fail with `ValueTooLong`, and are not saved. This is a deliberate memory bound, not an API error. When this happens, answer that the ID cannot be fetched because the body exceeds 32 MiB (`ValueTooLong`), give `https://www.jgrants-portal.go.jp/subsidy/<id>`, and do not retry or claim attachments were saved.
- **Invocation:** `~/.local/bin/jgrants`; `~/.local/bin` is not on PATH on this machine.
- **PDFs without a text layer:** image-only and scanned PDFs extract zero characters. They are not summarized and get the explicit note `本文なし（画像PDF）`; only the raw PDF is saved.
- **Binary size:** ReleaseSafe 5,530,888 bytes, stripped 5,082,712 bytes. PDFium is statically linked (`vendor/pdfium/lib/libpdfium.a`, 16,785,640 bytes after `strip -S`); `otool -L` shows only system frameworks and libSystem.
- **ZIP extraction caps:** 200 entries, 256 MiB total, 64 MiB per entry; extracted only with `--unzip`.
- **Filenames** are sanitized (path separators/control characters → `_`) and de-duplicated; writes stay under `--out-dir`.
- **Rate:** `export` stays between 2 and 4 requests/second (`--rate`), with exponential backoff and `Retry-After` support.
- **Exit codes:** 0 success, 2 invalid arguments, 3 zero results, 4 network failure, 5 partial failure (some IDs failed; per-ID errors on stderr).

## Toolchain

Built with Zig 0.17.1 against the macOS SDK, minimum macOS 15.0. `zig build`, `zig build test` (43 tests), `zig build -Doptimize=ReleaseSafe [-Dstrip=true]`. PDFium is vendored as a static archive and linked with libc++ and the CoreFoundation/CoreGraphics/Foundation/AppKit frameworks; the build does not need network access or `pdftotext`.
