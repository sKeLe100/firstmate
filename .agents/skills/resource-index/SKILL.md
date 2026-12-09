---
name: resource-index
description: >-
  Load before firstmate or any worker uses a large resource (a document, spec, log, export, or PDF of more than about 20 pages or 50KB), when a brief or task names one, or when an indexing worker reports done.
user-invocable: false
metadata:
  internal: true
---

# resource-index

A large resource is indexed page by page into a durable archive before anyone uses it, and no page is ever skipped.
[`bin/fm-resource-index.sh`](../../../bin/fm-resource-index.sh) owns the archive format, the size threshold, and every command's exact behavior; read its header before first use.

## 1. Decide whether the resource needs an index

Run `bin/fm-resource-index.sh needs <file>`; `needs-index` means index it first, `small` means use it directly.
For a URL, save the content under the task's `data/<task>/` directory first and run the check on that file.
If `bin/fm-resource-index.sh list` already shows a verified archive whose source is the same file, run `bin/fm-resource-index.sh ingest <file> --slug <slug>` and reuse that archive only when it prints `unchanged`; the path may now hold different bytes, so when ingest refuses, ingest the file under a new slug.

## 2. Ingest

Run `bin/fm-resource-index.sh ingest <file> [--slug <slug>]`.
Ingest refuses rather than archive a split that does not reproduce the source text, a binary non-PDF file, or a PDF whose pages cannot all be extracted as text (the script header lists each case); on that refusal, OCR or convert the document to text and ingest the result.

## 3. Dispatch a cheap indexing worker

The indexing is mechanical work for the cheapest capable worker, not for firstmate or the worker that will use the resource.
Scaffold a scout brief and dispatch it under the ordinary intake rules with purpose class `summarize` and low effort.
Fill `## Captain's intent` with the captain's words that asked for the resource to be used, and fill `## Firstmate spec` with the loop below, naming the slug and the absolute script path, and prefix every command in the spec with `FM_HOME=<home>`, firstmate's own resolved operational home, or with `FM_DATA_OVERRIDE=<data-dir>` when that is set, so the worker finds the archive whatever its own environment.
The scout's generated rule 2 permits outside-worktree writes only for the report, the mistake receipt, the status file, and the browser registry, so amend that rule in the brief to add the home's `data/resource-index/<slug>/` archive, written by its `record` and `verify` commands, as an allowed outside-worktree write; `AGENTS.md` section 11 allows altering a generated section when the task genuinely differs.

- Run `next <slug> --count 5`, read each listed page file in full, and run `record <slug> <page> --keywords "<terms>" --summary "<one line>"` for every page, including blank or boilerplate pages.
- Keywords are the specific names, identifiers, terms, numbers, and topics a later reader would search for on that page.
- Repeat until `next` reports all pages recorded, then run `verify <slug>` and fix every page it lists until it prints `verified`.
- Write the ordinary scout report at `data/<task-id>/report.md` with the `verified pages=<n> indexed=<n>` line as its result; cleanup requires that report.

## 4. Confirm completion

When the indexing worker reports done, run `bin/fm-resource-index.sh verify <slug>` yourself and accept the index only when it prints `verified` with `indexed` equal to `pages`.
Anything else means pages were skipped: send the worker the listed pages, and do not brief a consumer until it passes.

## 5. Use the index

Brief every worker that will use the resource with `bin/fm-brief.sh ... --resource <slug>`, which inserts the consult-the-index-first section and refuses an unverified archive.
Firstmate answering from the resource itself uses the same `lookup` and `page` commands rather than reading the source whole.
