#!/usr/bin/env bash
# Behavior tests for bin/fm-resource-index.sh and bin/fm-brief.sh --resource:
# the large-resource threshold, lossless page splitting, the per-page index
# count check that refuses skipped pages, lookup gating, and the brief hook.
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

test_needs_threshold() {
  local small="$TMP_ROOT/small.txt" big="$TMP_ROOT/big.txt" out rc
  printf 'tiny\n' > "$small"
  seq 1 20000 > "$big"
  out=$("$RI" needs "$small"); rc=$?
  expect_code 1 "$rc" "small file"
  assert_contains "$out" "small" "small file verdict"
  out=$("$RI" needs "$big"); rc=$?
  expect_code 0 "$rc" "large file"
  assert_contains "$out" "needs-index" "large file verdict"
  printf 'a\fb\fc\n' > "$small"
  out=$(FM_RESOURCE_INDEX_MAX_PAGES=2 "$RI" needs "$small"); rc=$?
  expect_code 0 "$rc" "form-feed page count above the page threshold"
  pass "needs flags files above the byte or page threshold"
}

test_byte_split_is_lossless_and_idempotent() {
  local home src out rc dir
  home=$(new_home bytes)
  src="$TMP_ROOT/bytes.txt"
  { seq 1 3000; awk 'BEGIN{for(i=0;i<7000;i++) printf "x"; print ""}'; printf 'last line without newline'; } > "$src"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bytes --page-bytes 1000) || fail "ingest refused: $out"
  dir="$home/data/resource-index/bytes"
  cat "$dir"/pages/*.txt | cmp -s - "$src" || fail "concatenated pages differ from the source"
  for f in "$dir"/pages/*.txt; do
    [ "$(wc -c < "$f")" -le 1000 ] || fail "page $f exceeds the page size"
  done
  assert_grep "path=$src" "$dir/source" "source pointer recorded"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bytes --page-bytes 1000) || fail "re-ingest of same bytes refused"
  assert_contains "$out" "unchanged" "re-ingest is a no-op"
  printf 'changed\n' >> "$src"
  out=$(FM_HOME="$home" "$RI" ingest "$src" --slug bytes 2>&1); rc=$?
  expect_code 2 "$rc" "different bytes under an existing slug"
  assert_contains "$out" "different bytes" "refusal names the conflict"
  pass "byte split reproduces the source exactly and re-ingest is guarded"
}

test_formfeed_split_keeps_empty_and_trailing_pages() {
  local home src dir n
  home=$(new_home ff)
  src="$TMP_ROOT/ff.txt"
  printf 'one\f\fthree\f' > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug ff >/dev/null || fail "form-feed ingest refused"
  dir="$home/data/resource-index/ff"
  n=$(find "$dir/pages" -name '*.txt' | wc -l | tr -d ' ')
  assert_equals 4 "$n" "form-feed page count includes the empty and trailing pages"
  assert_equals three "$(FM_HOME="$home" "$RI" page ff 3)" "page 3 text"
  pass "form-feed split keeps every page, including empty ones"
}

test_pdf_split_uses_real_pages() {
  local home src fakebin dir n
  home=$(new_home pdf)
  src="$TMP_ROOT/doc.pdf"
  printf '%%PDF-1.4 fake\n' > "$src"
  fakebin=$(fm_fakebin "$TMP_ROOT/pdf")
  cat > "$fakebin/pdftotext" <<'SH'
#!/usr/bin/env bash
out=${!#}
printf 'page one\n\fpage two\n\fpage three\n\f' > "$out"
SH
  chmod +x "$fakebin/pdftotext"
  PATH="$fakebin:$PATH" FM_HOME="$home" "$RI" ingest "$src" --slug doc >/dev/null || fail "pdf ingest refused"
  dir="$home/data/resource-index/doc"
  n=$(find "$dir/pages" -name '*.txt' | wc -l | tr -d ' ')
  assert_equals 3 "$n" "pdf page count matches its pages"
  assert_grep "split=pdf" "$dir/source" "pdf split recorded"
  pass "pdf ingest splits on the document's pages"
}

test_verify_refuses_skipped_pages() {
  local home src out rc dir
  home=$(new_home verify)
  src="$TMP_ROOT/verify.txt"
  seq 1 5000 > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug v --page-bytes 2000 >/dev/null || fail "ingest refused"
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
  FM_HOME="$home" "$RI" ingest "$src" --slug l --page-bytes 4000 >/dev/null || fail "ingest refused"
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

test_brief_resource_hook() {
  local home src out rc brief
  home=$(new_home brief)
  src="$TMP_ROOT/brief.txt"
  seq 1 3000 > "$src"
  FM_HOME="$home" "$RI" ingest "$src" --slug doc --page-bytes 4000 >/dev/null || fail "ingest refused"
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

fm_test_run \
  test_needs_threshold \
  test_byte_split_is_lossless_and_idempotent \
  test_formfeed_split_keeps_empty_and_trailing_pages \
  test_pdf_split_uses_real_pages \
  test_verify_refuses_skipped_pages \
  test_record_validation_and_lookup_gate \
  test_brief_resource_hook
