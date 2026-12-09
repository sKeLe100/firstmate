#!/usr/bin/env bash
# Behavior tests for bin/fm-resource-index.sh and bin/fm-brief.sh --resource:
# the large-resource threshold, lossless page splitting under the page-size cap,
# the per-page index count check that refuses skipped pages, the refusal exits,
# lookup gating, and the brief hook.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-resource-index)
RI="$ROOT/bin/fm-resource-index.sh"

new_home() {  # <name> -> prints a fresh home path
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state"
  printf '%s\n' "$home"
}

record_all() {  # <home> <slug>
  local home=$1 slug=$2 line page
  while line=$(FM_HOME="$home" "$RI" next "$slug" --count 50); do
    while IFS=$'\t' read -r page _; do
      FM_HOME="$home" "$RI" record "$slug" "$page" --keywords "term$page, Shared" --summary "page $page" >/dev/null \
        || fail "record page $page failed"
    done <<<"$line"
  done
}

hash_tool() {  # the hash command sha256_of will use
  if command -v sha256sum >/dev/null 2>&1; then
    command -v sha256sum
  else
    command -v shasum
  fi
}

test_needs_threshold() {
  local small="$TMP_ROOT/small.txt" big="$TMP_ROOT/big.txt" many="$TMP_ROOT/many-pages.txt"
  local pdf="$TMP_ROOT/needs-doc.pdf" fakebin out rc _
  printf 'tiny\n' > "$small"
  seq 1 20000 > "$big"
  for _ in $(seq 1 21); do printf 'x\f'; done > "$many"
  printf '%%PDF-1.4 fake\n' > "$pdf"
  out=$("$RI" needs "$small"); rc=$?
  expect_code 1 "$rc" "small file"
  assert_contains "$out" "small" "small file verdict"
  out=$("$RI" needs "$big"); rc=$?
  expect_code 0 "$rc" "large file"
  assert_contains "$out" "needs-index" "large file verdict"
  out=$("$RI" needs "$many"); rc=$?
  expect_code 0 "$rc" "form-feed page count above the page threshold"
  assert_contains "$out" "pages=22" "the form-feed page count is reported"
  fakebin=$(fm_fakebin "$TMP_ROOT/needs-pdf")
  cat > "$fakebin/pdfinfo" <<'SH'
#!/usr/bin/env bash
printf 'Title: no page count here\n'
SH
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
for i in $(seq 1 22); do printf 'page %s\n\f' "$i"; done
SH
  chmod +x "$fakebin/pdfinfo" "$fakebin/pdftotext"
  out=$(PATH="$fakebin:$PATH" "$RI" needs "$pdf"); rc=$?
  expect_code 0 "$rc" "pdf whose pdfinfo reports no page count"
  assert_contains "$out" "pages=22" "the pdf page count falls back to pdftotext"
  pass "needs flags files above the byte or page threshold"
}

test_byte_split_is_lossless_and_idempotent() {
  local home src out rc dir n
  home=$(new_home bytes)
  src="$TMP_ROOT/bytes.txt"
  { seq 1 3000; awk 'BEGIN{for(i=0;i<7000;i++) printf "x"; print ""}'; printf 'last line without newline'; } > "$src"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bytes) || fail "ingest refused: $out"
  dir="$home/data/resource-index/bytes"
  cat "$dir"/pages/*.txt | cmp -s - "$src" || fail "concatenated pages differ from the source"
  n=$(find "$dir/pages" -name '*.txt' | wc -l | tr -d ' ')
  [ "$n" -gt 1 ] || fail "a 24KB resource must split into several pages (got $n)"
  for f in "$dir"/pages/*.txt; do
    [ "$(wc -c < "$f")" -le 2500 ] || fail "page $f exceeds the page size"
  done
  assert_grep "path=$src" "$dir/source" "source pointer recorded"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bytes) || fail "re-ingest of same bytes refused"
  assert_contains "$out" "unchanged" "re-ingest is a no-op"
  printf 'changed\n' >> "$src"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bytes 2>&1); rc=$?
  expect_code 2 "$rc" "different bytes under an existing slug"
  assert_contains "$out" "different bytes" "refusal names the conflict"
  pass "byte split reproduces the source exactly and re-ingest is guarded"
}

test_formfeed_split_keeps_empty_and_trailing_pages() {
  local home src big dir n out f
  home=$(new_home ff)
  src="$TMP_ROOT/ff.txt"
  printf 'one\f\fthree\f' > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug ff >/dev/null || fail "form-feed ingest refused"
  dir="$home/data/resource-index/ff"
  n=$(find "$dir/pages" -name '*.txt' | wc -l | tr -d ' ')
  assert_equals 4 "$n" "form-feed page count includes the empty and trailing pages"
  assert_equals three "$(FM_HOME="$home" "$RI" page ff 3)" "page 3 text"
  big="$TMP_ROOT/ff-big.txt"
  { seq 1 10000; printf '\f'; seq 10001 20000; } > "$big"
  FM_HOME="$home" "$RI" ingest "$big" --slug ffb >/dev/null || fail "oversize form-feed ingest refused"
  dir="$home/data/resource-index/ffb"
  n=$(find "$dir/pages" -name '*.txt' | wc -l | tr -d ' ')
  [ "$n" -gt 2 ] || fail "form-feed pages above the page size were not sub-split (got $n pages)"
  for f in "$dir"/pages/*.txt; do
    [ "$(wc -c < "$f")" -le 2500 ] || fail "page $f exceeds the page size"
  done
  record_all "$home" ffb
  out=$(FM_HOME="$home" "$RI" verify ffb) || fail "verify after indexing the sub-split pages: $out"
  assert_contains "$out" "verified" "the sub-split pages still join to the source"
  pass "form-feed split keeps every page, including empty ones, under the page size"
}

test_pdf_split_uses_real_pages() {
  local home src fakebin dir n out
  home=$(new_home pdf)
  src="$TMP_ROOT/doc.pdf"
  printf '%%PDF-1.4 fake\n' > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/pdf")
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
out=${!#}
{
  awk 'BEGIN{for(i=0;i<6000;i++) printf "x"}'
  printf '\n\fpage two\n\fpage three\n\f'
} > "$out"
SH
  chmod +x "$fakebin/pdftotext"
  PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug doc >/dev/null || fail "pdf ingest refused"
  dir="$home/data/resource-index/doc"
  n=$(find "$dir/pages" -name '*.txt' | wc -l | tr -d ' ')
  assert_equals 3 "$n" "pdf page count matches its pages"
  assert_equals 6001 "$(wc -c < "$dir/pages/0001.txt" | tr -d ' ')" "a pdf page above the page size stays one archive page"
  assert_equals "page two" "$(FM_HOME="$home" "$RI" page doc 2)" "real page 2 keeps its number"
  assert_grep "split=pdf" "$dir/source" "pdf split recorded"
  record_all "$home" doc
  out=$(FM_HOME="$home" "$RI" verify doc) || fail "verify after indexing the pdf pages: $out"
  assert_contains "$out" "verified" "the real pdf pages join to the source"
  pass "pdf ingest splits on the document's pages"
}

test_mixed_pdf_blank_pages_are_refused() {
  local home src fakebin out rc
  home=$(new_home mixed)
  src="$TMP_ROOT/mixed.pdf"
  printf '%%PDF-1.4 fake\n' > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/mixed-pdf")
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
out=${!#}
printf 'cover text\n\f\f\f' > "$out"
SH
  chmod +x "$fakebin/pdftotext"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug mixed 2>&1); rc=$?
  expect_code 2 "$rc" "pdf with two scanned pages beside a text page"
  assert_contains "$out" "page(s) 2 3" "the refusal lists the pages with no text"
  assert_contains "$out" "OCR" "the refusal tells firstmate to OCR the document"
  [ ! -e "$home/data/resource-index/mixed" ] || fail "a refused pdf ingest must not publish an archive"
  pass "ingest refuses a PDF whose blank pages sit beside extracted text"
}

test_pdf_without_text_is_refused() {
  local home src fakebin out rc
  home=$(new_home scanned)
  src="$TMP_ROOT/scanned.pdf"
  printf '%%PDF-1.4 fake\n' > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/scanned-pdf")
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
out=${!#}
printf '\f\f\f' > "$out"
SH
  chmod +x "$fakebin/pdftotext"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug scanned 2>&1); rc=$?
  expect_code 2 "$rc" "scanned pdf ingest"
  assert_contains "$out" "page(s) 1 2 3" "the refusal lists every page with no text"
  assert_contains "$out" "OCR" "the refusal tells firstmate to OCR the document"
  [ ! -e "$home/data/resource-index/scanned" ] || fail "a refused pdf ingest must not publish an archive"
  pass "ingest refuses a PDF whose pages extract to no text"
}

test_pdf_ingest_without_pdftotext_is_refused() {
  local home src fakebin out rc tool real
  home=$(new_home nopdftotext)
  src="$TMP_ROOT/nopdftotext.pdf"
  printf '%%PDF-1.4 fake\n' > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/no-pdftotext-bin")
  for tool in bash env dirname basename head tail tr sed awk grep od wc mkdir mktemp rm mv cat date; do
    real=$(command -v "$tool") || continue
    ln -sf "$real" "$fakebin/$tool"
  done
  real=$(hash_tool) || fail "no sha256sum or shasum to stand in for"
  ln -sf "$real" "$fakebin/$(basename -- "$real")"
  out=$(PATH="$fakebin" FM_HOME="$home" "$RI" ingest "$src" --slug nopdf 2>&1); rc=$?
  expect_code 2 "$rc" "pdf ingest without pdftotext"
  assert_contains "$out" "pdftotext is not installed" "the refusal names the missing extractor"
  pass "ingest refuses a PDF when pdftotext is missing"
}

test_split_reproduction_refusal() {
  local home src fakebin tool real out rc
  home=$(new_home reproduce)
  src="$TMP_ROOT/reproduce.txt"
  seq 1 3000 > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/reproduce-bin")
  if command -v sha256sum >/dev/null 2>&1; then tool=sha256sum; else tool=shasum; fi
  real=$(command -v "$tool")
  cat > "$fakebin/$tool" <<SH
#!/usr/bin/env bash
case "\${!#}" in
  */joined) printf '0000000000000000000000000000000000000000000000000000000000000000  %s\\n' "\${!#}" ;;
  *) exec "$real" "\$@" ;;
esac
SH
  chmod +x "$fakebin/$tool"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug broken 2>&1); rc=$?
  expect_code 2 "$rc" "ingest when the pages do not join to the source"
  assert_contains "$out" "does not reproduce" "the refusal names the broken split"
  [ ! -e "$home/data/resource-index/broken" ] || fail "a refused split must not publish an archive"
  pass "ingest refuses a split that does not reproduce the source text"
}

test_verify_refuses_skipped_pages() {
  local home src out rc dir
  home=$(new_home verify)
  src="$TMP_ROOT/verify.txt"
  seq 1 5000 > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug v >/dev/null || fail "ingest refused"
  dir="$home/data/resource-index/v"
  FM_HOME="$home" "$RI" record v 1 --keywords "a" --summary "b" >/dev/null || fail "record page 1"
  out=$(FM_HOME="$home" "$RI" verify v); rc=$?
  expect_code 1 "$rc" "verify with unindexed pages"
  assert_contains "$out" "unindexed page: 2" "verify names a skipped page"
  record_all "$home" v
  out=$(FM_HOME="$home" "$RI" verify v) || fail "verify after full indexing: $out"
  assert_contains "$out" "verified" "verify passes when every page is indexed"
  rm -f "$dir/index/0003.txt"
  out=$(FM_HOME="$home" "$RI" verify v); rc=$?
  expect_code 1 "$rc" "verify after an entry disappears"
  assert_contains "$out" "unindexed page: 3" "verify names the missing entry"
  [ ! -e "$dir/verified" ] || fail "failed verify must clear the verified mark"
  FM_HOME="$home" "$RI" record v 3 --keywords "a" --summary "b" >/dev/null || fail "re-record page 3"
  printf 'tampered' >> "$dir/pages/0002.txt"
  out=$(FM_HOME="$home" "$RI" verify v); rc=$?
  expect_code 1 "$rc" "verify after a page file changes"
  assert_contains "$out" "do not reproduce" "verify detects page text that no longer matches the source"
  pass "verify refuses any skipped, missing, or altered page"
}

test_record_validation_and_lookup_gate() {
  local home src out rc
  home=$(new_home lookup)
  src="$TMP_ROOT/lookup.txt"
  seq 1 3000 > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug l >/dev/null || fail "ingest refused"
  FM_HOME="$home" "$RI" record l 1 --keywords " " --summary "x" >/dev/null 2>&1 && fail "blank keywords accepted"
  FM_HOME="$home" "$RI" record l 1 --keywords $'a\nb' --summary "x" >/dev/null 2>&1 && fail "multi-line keywords accepted"
  FM_HOME="$home" "$RI" record l 99 --keywords "a" --summary "x" >/dev/null 2>&1 && fail "out-of-range page accepted"
  record_all "$home" l
  out=$(FM_HOME="$home" "$RI" lookup l term2 2>&1); rc=$?
  expect_code 3 "$rc" "lookup before verify"
  FM_HOME="$home" "$RI" verify l >/dev/null || fail "verify refused"
  out=$(FM_HOME="$home" "$RI" lookup l TERM2) || fail "lookup found nothing"
  assert_contains "$out" "page 2: term2, Shared | page 2" "case-insensitive lookup hit"
  assert_not_contains "$out" "page 1:" "lookup returns only matching pages"
  out=$(FM_HOME="$home" "$RI" list)
  assert_contains "$out" $'l\tpages=' "list shows the archive"
  assert_contains "$out" "verified=yes" "list shows verification"
  pass "record validates entries and lookup waits for a verified index"
}

test_archive_refusals() {
  local home src out rc
  home=$(new_home refuse)
  src="$TMP_ROOT/refuse.txt"
  seq 1 3000 > "$src"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug 'Bad/Slug' 2>&1); rc=$?
  expect_code 2 "$rc" "ingest with an invalid slug"
  assert_contains "$out" "invalid slug" "ingest names the invalid slug"
  out=$(FM_HOME="$home" "$RI" brief-section nosuch 2>&1); rc=$?
  expect_code 2 "$rc" "brief-section for a missing archive"
  assert_contains "$out" "no resource archive" "brief-section names the missing archive"
  out=$(FM_HOME="$home" "$RI" brief-section 'Bad/Slug' 2>&1); rc=$?
  expect_code 2 "$rc" "brief-section with an invalid slug"
  assert_contains "$out" "invalid slug" "brief-section names the invalid slug"
  FM_HOME="$home" "$RI" ingest "$src" --slug doc >/dev/null || fail "ingest refused"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ri-chart proj --secondmate --resource doc 2>&1); rc=$?
  expect_code 1 "$rc" "brief --resource on a secondmate charter"
  assert_contains "$out" "--resource applies only to crewmate" "brief names the secondmate refusal"
  pass "ingest and brief-section refuse invalid or missing archives"
}

test_brief_resource_hook() {
  local home src out rc brief
  home=$(new_home brief)
  src="$TMP_ROOT/brief.txt"
  seq 1 3000 > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug doc >/dev/null || fail "ingest refused"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ri-early proj --scout --resource doc 2>&1); rc=$?
  expect_code 1 "$rc" "brief with an unverified resource"
  assert_contains "$out" "not verified" "brief refusal names the unverified index"
  [ ! -e "$home/data/ri-early" ] || fail "refused brief must not leave a task directory"
  record_all "$home" doc
  FM_HOME="$home" "$RI" verify doc >/dev/null || fail "verify refused"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ri-ship proj --mode direct-PR --resource doc >/dev/null 2>&1 || fail "brief --resource refused"
  brief="$home/data/ri-ship/brief.md"
  assert_grep "# Resource index" "$brief" "brief carries the resource index section"
  assert_grep " pages of \`$src\`" "$brief" "brief names the archive and its source"
  assert_grep "lookup <slug> <term>" "$brief" "brief tells the worker to look up pages first"
  # shellcheck disable=SC2016 # Backticks match literal generated brief markup.
  out=$(sed -n 's/^Find pages with `\(.*\) lookup <slug>.*/\1/p' "$brief")
  [ -n "$out" ] || fail "brief lookup command missing"
  (cd "$TMP_ROOT" && env -u FM_HOME bash -c "$out lookup doc term1") >/dev/null || fail "the brief's lookup command does not reach the archive"
  pass "brief --resource inserts a working index-first section and refuses unverified archives"
}

test_pdf_empty_or_short_extraction_is_refused() {
  local home src fakebin out rc
  home=$(new_home pdfcount)
  src="$TMP_ROOT/count.pdf"
  printf '%%PDF-1.4 fake\n' > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/pdfcount-empty")
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
: > "${!#}"
SH
  chmod +x "$fakebin/pdftotext"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug empty 2>&1); rc=$?
  expect_code 2 "$rc" "pdf whose extraction is empty"
  assert_contains "$out" "extracted no text" "the refusal names the empty extraction"
  [ ! -e "$home/data/resource-index/empty" ] || fail "an empty pdf extraction must not publish an archive"
  fakebin=$(fm_fakebin "$TMP_ROOT/pdfcount-short")
  cat > "$fakebin/pdfinfo" <<'SH'
#!/usr/bin/env bash
printf 'Pages:          25\n'
SH
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
printf 'only page one\n\f' > "${!#}"
SH
  chmod +x "$fakebin/pdfinfo" "$fakebin/pdftotext"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug short 2>&1); rc=$?
  expect_code 2 "$rc" "pdf whose extraction has fewer pages than pdfinfo reports"
  assert_contains "$out" "25 pages per pdfinfo but 1 extracted" "the refusal names both page counts"
  [ ! -e "$home/data/resource-index/short" ] || fail "a short pdf extraction must not publish an archive"
  pass "ingest refuses a PDF whose extraction is empty or skips pages"
}

test_binary_and_dash_inputs() {
  local home src dash out rc
  home=$(new_home binary)
  src="$TMP_ROOT/doc.docx"
  { printf 'PK\003\004'; printf '\000\000binary'; seq 1 3000; } > "$src"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bin 2>&1); rc=$?
  expect_code 2 "$rc" "ingest of a binary non-pdf file"
  assert_contains "$out" "binary file" "the refusal names the binary input"
  [ ! -e "$home/data/resource-index/bin" ] || fail "a binary ingest must not publish an archive"
  mkdir -p "$TMP_ROOT/dash"
  dash="$TMP_ROOT/dash/-dash.txt"
  seq 1 30000 > "$dash"
  out=$( (cd "$TMP_ROOT/dash" && "$RI" needs -dash.txt) ); rc=$?
  expect_code 0 "$rc" "needs on a leading-dash file name"
  assert_contains "$out" "needs-index" "a leading-dash file is measured"
  out=$( (cd "$TMP_ROOT/dash" && CDPATH="$TMP_ROOT" FM_HOME="$home" "$RI" ingest -- -dash.txt) ) || fail "ingest of a leading-dash file refused: $out"
  assert_contains "$out" "slug=dash.txt" "a leading-dash file gets a valid default slug"
  assert_grep "path=$dash" "$home/data/resource-index/dash.txt/source" "the leading-dash source path is absolute"
  pass "ingest refuses binary files and handles leading-dash names"
}

test_next_and_lookup_edges() {
  local home src dir out rc
  home=$(new_home edges)
  src="$TMP_ROOT/edges.txt"
  seq 1 3000 > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug e >/dev/null || fail "ingest refused"
  dir="$home/data/resource-index/e"
  record_all "$home" e
  printf 'garbage\n' > "$dir/index/0002.txt"
  out=$(FM_HOME="$home" "$RI" next e); rc=$?
  expect_code 0 "$rc" "next with a corrupt entry"
  assert_contains "$out" $'2\t' "next lists the page whose entry verify would reject"
  out=$(FM_HOME="$home" "$RI" next e --count 1 extra 2>&1); rc=$?
  expect_code 2 "$rc" "next with a trailing argument"
  FM_HOME="$home" "$RI" record e 2 --keywords=term2,Shared --summary='page 2' >/dev/null || fail "record with = forms refused"
  FM_HOME="$home" "$RI" verify e >/dev/null || fail "verify refused"
  out=$(FM_HOME="$home" "$RI" lookup e "" 2>&1); rc=$?
  expect_code 2 "$rc" "lookup with an empty term"
  out=$(FM_HOME="$home" "$RI" lookup e shared) || fail "lookup found nothing"
  assert_equals "1 2" "$(printf '%s\n' "$out" | sed -n 's/^page \([0-9]*\):.*/\1/p' | head -n 2 | tr '\n' ' ' | sed 's/ $//')" "lookup lists pages in page order"
  out=$(FM_HOME="$home" "$RI" lookup e nosuchterm); rc=$?
  expect_code 1 "$rc" "lookup with no match"
  assert_contains "$out" "no pages match" "lookup reports no match"
  rm -f "$dir/seps"
  out=$(FM_HOME="$home" "$RI" verify e); rc=$?
  expect_code 1 "$rc" "verify without the separator record"
  [ ! -e "$dir/verified" ] || fail "a verify missing separators must clear the verified mark"
  pass "next, record, lookup, and verify handle their edge inputs"
}

fm_test_run \
  test_needs_threshold \
  test_byte_split_is_lossless_and_idempotent \
  test_formfeed_split_keeps_empty_and_trailing_pages \
  test_pdf_split_uses_real_pages \
  test_pdf_without_text_is_refused \
  test_mixed_pdf_blank_pages_are_refused \
  test_pdf_ingest_without_pdftotext_is_refused \
  test_split_reproduction_refusal \
  test_verify_refuses_skipped_pages \
  test_record_validation_and_lookup_gate \
  test_archive_refusals \
  test_brief_resource_hook \
  test_pdf_empty_or_short_extraction_is_refused \
  test_binary_and_dash_inputs \
  test_next_and_lookup_edges
