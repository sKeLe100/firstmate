#!/usr/bin/env bash
# Page-level index archive for large resources (more than about 20 pages or
# 50KB): split a document into pages, let a cheap worker record keywords and a
# one-line summary for every page, verify that no page was skipped, and let
# later workers look up pages instead of reading the whole resource.
# The resource-index skill owns when to use this and how to dispatch the
# indexing worker; this header owns the archive format and commands.
#
# Usage:
#   fm-resource-index.sh needs <file>
#       Exit 0 and print "needs-index bytes=<n> pages=<n>" when the file is
#       large (more than 51200 bytes or more than 20 pages); exit 1 and print
#       "small ..." otherwise. A PDF whose page count cannot be determined (no
#       pdfinfo or pdftotext) prints pages=unknown and needs an index.
#   fm-resource-index.sh ingest <file> [--slug <slug>]
#       Copy the document's text into a new archive as numbered pages.
#       Page boundaries: a PDF splits on its real pages (needs pdftotext) and
#       never splits further, so its archive page numbers are its real page
#       numbers even when a page is larger than 2500 bytes; text containing
#       form feeds splits on them, and such a page larger than 2500 bytes is
#       split further at line boundaries; other text splits at line boundaries
#       into pages of at most 2500 bytes. Beyond those line boundaries, only a
#       single line longer than 2500 bytes is hard-split.
#       A PDF with any page that extracts to no text (a scanned image) is
#       refused, listing those pages, so firstmate OCRs or converts the
#       document first; so is a PDF whose extracted page count differs from
#       the page count pdfinfo reports. A non-PDF file containing NUL bytes (a
#       binary format such as .docx) is refused; convert it to text first.
#       The slug defaults to the file name lowercased with other characters
#       turned into dashes. Re-ingesting the same bytes under the same slug is a
#       no-op; different bytes under an existing slug are refused.
#   fm-resource-index.sh next <slug> [--count <n>]
#       Print up to <n> (default 1) unindexed pages as "<page>\t<page-file>";
#       exit 1 with "all pages recorded" when none remain.
#   fm-resource-index.sh record <slug> <page> --keywords <text> --summary <text>
#       Write one page's index entry; both values must be non-empty single
#       lines (--keywords=<text> and --summary=<text> also work). Re-recording
#       a page replaces its entry and clears verification.
#   fm-resource-index.sh verify <slug>
#       Count check: the page files must be exactly 1..pages, their joined text
#       must reproduce the ingested text byte for byte, and every page must have
#       a non-empty entry. Prints "verified pages=<n> indexed=<n>" and marks the
#       archive verified, or exits 1 listing every missing or bad page.
#   fm-resource-index.sh lookup <slug> <term>...
#       Print entries, in page order, whose keywords or summary contain any
#       term (case-insensitive) as "page <n>: <keywords> | <summary>". Terms
#       must be non-empty. Refuses (exit 3) until the archive is verified.
#   fm-resource-index.sh page <slug> <page>
#       Print one page's text.
#   fm-resource-index.sh list
#       Print one line per archive: slug, pages, indexed, verified, source path.
#   fm-resource-index.sh brief-section <slug>...
#       Print the "# Resource index" brief section bin/fm-brief.sh --resource
#       inserts. Refuses unless every named archive is verified.
#
# Archive layout, under $FM_HOME/data/resource-index/<slug>/ (FM_DATA_OVERRIDE
# replaces $FM_HOME/data):
#   source         key=value lines: path, sha256 (of the original file),
#                  text_sha256 (of the joined page text), bytes, pages, split
#                  (pdf, formfeed, or bytes), ingested (epoch seconds)
#   pages/NNNN.txt page text, 1-based, zero-padded to four digits; an archive
#                  always has at least one page
#   seps           one line per page, the separator joining it to the page
#                  before it: "ff" (one form feed) or "none"
#   index/NNNN.txt two lines, "keywords: ..." and "summary: ..."
#   verified       written by a passing verify: "pages=<n> at=<epoch>"
# Joining the pages in order with their recorded separators reproduces the
# ingested text byte for byte.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
ARCHIVE_ROOT="$DATA/resource-index"
PAGE_BYTES=2500
MAX_BYTES=51200
MAX_PAGES=20
SELF="$SCRIPT_DIR/fm-resource-index.sh"

die() { echo "error: $*" >&2; exit 2; }

usage() {
  sed -n '/^# Usage:/,/^# Archive layout/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

is_pdf() {
  [ "$(head -c 5 "$1" 2>/dev/null)" = "%PDF-" ]
}

slug_valid() {
  case "$1" in
    ''|-*|*[!a-z0-9._-]*|.|..) return 1 ;;
  esac
  return 0
}

archive_dir() {  # <slug>
  slug_valid "$1" || die "invalid slug '$1' (lowercase letters, digits, dot, dash, underscore)"
  printf '%s/%s' "$ARCHIVE_ROOT" "$1"
}

require_archive() {  # <slug> -> sets DIR
  DIR=$(archive_dir "$1") || exit 2
  [ -f "$DIR/source" ] || die "no resource archive '$1' under $ARCHIVE_ROOT"
}

source_field() {  # <dir> <key>
  sed -n "s/^$2=//p" "$1/source" | head -n 1
}

page_name() { printf '%04d' "$1"; }

# Prefix a leading-dash path with ./ so no tool reads it as an option.
safe_path() {  # <path>
  case "$1" in -*) printf './%s' "$1" ;; *) printf '%s' "$1" ;; esac
}

# The page count pdfinfo reports, or nothing when it is absent or unusable.
pdfinfo_pages() {  # <file>
  local pages=''
  if command -v pdfinfo >/dev/null 2>&1; then
    pages=$(pdfinfo "$1" 2>/dev/null | awk '/^Pages:/{print $2; exit}')
  fi
  case "$pages" in ''|*[!0-9]*|0*) pages='' ;; esac
  printf '%s' "$pages"
}

has_nul() {  # <file>
  [ "$(LC_ALL=C tr -d '\000' < "$1" | wc -c | tr -d ' ')" != "$(wc -c < "$1" | tr -d ' ')" ]
}

# Extract the document's text to <out>; prints the split kind.
extract_text() {  # <file> <out>
  if is_pdf "$1"; then
    command -v pdftotext >/dev/null 2>&1 \
      || die "'$1' is a PDF and pdftotext is not installed; install poppler-utils or convert it to text first"
    pdftotext -layout "$1" "$2" || die "pdftotext failed on '$1'"
    [ -s "$2" ] \
      || die "pdftotext extracted no text from '$1' (probably scanned images); OCR it or convert it to text first"
    local blank
    blank=$(LC_ALL=C awk 'BEGIN { RS = "\f"; blank = "" }
      { if ($0 !~ /[^[:space:]]/) blank = blank (blank == "" ? "" : " ") NR }
      END { print blank }' "$2")
    [ -z "$blank" ] \
      || die "'$1' is a PDF with no extractable text on page(s) $blank (probably scanned images); OCR it or convert it to text first"
    # pdftotext ends every page, including the last, with a form feed; drop the
    # final one so pages join with exactly one form feed between them.
    if [ "$(tail -c 1 "$2" | od -An -c | tr -d ' ')" = '\f' ]; then
      head -c "$(( $(wc -c < "$2") - 1 ))" "$2" > "$2.tmp" && mv -f "$2.tmp" "$2"
    fi
    echo pdf
  elif has_nul "$1"; then
    die "'$1' is a binary file (it contains NUL bytes); convert it to text first"
  elif LC_ALL=C grep -q $'\f' "$1"; then
    cp -- "$1" "$2"
    echo formfeed
  else
    cp -- "$1" "$2"
    echo bytes
  fi
}

page_count_of() {  # <file>; prints the page count, or "unknown" when it cannot be determined
  if is_pdf "$1"; then
    local pages
    pages=$(pdfinfo_pages "$1")
    if [ -z "$pages" ] && command -v pdftotext >/dev/null 2>&1; then
      # pdftotext ends every page, including the last, with one form feed.
      pages=$(pdftotext "$1" - 2>/dev/null | LC_ALL=C tr -cd '\f' | wc -c | tr -d ' ')
      case "$pages" in ''|*[!0-9]*|0) pages='' ;; esac
    fi
    echo "${pages:-unknown}"
  elif LC_ALL=C grep -q $'\f' "$1"; then
    echo $(( $(LC_ALL=C tr -cd '\f' < "$1" | wc -c) + 1 ))
  else
    local bytes
    bytes=$(wc -c < "$1" | tr -d ' ')
    echo $(( (bytes + PAGE_BYTES - 1) / PAGE_BYTES ))
  fi
}

cmd_needs() {
  [ "$#" -eq 1 ] || die "usage: needs <file>"
  [ -f "$1" ] || die "no such file '$1'"
  local file bytes pages
  file=$(safe_path "$1")
  bytes=$(wc -c < "$file" | tr -d ' ')
  pages=$(page_count_of "$file")
  case "$pages" in
    ''|*[!0-9]*)
      echo "needs-index bytes=$bytes pages=$pages"
      return 0
      ;;
  esac
  if [ "$bytes" -gt "$MAX_BYTES" ] || [ "$pages" -gt "$MAX_PAGES" ]; then
    echo "needs-index bytes=$bytes pages=$pages"
    return 0
  fi
  echo "small bytes=$bytes pages=$pages"
  return 1
}

# Split <text> into <pagesdir>/NNNN.txt, recording in <seps> the separator
# ("ff" or "none") that joins each page to the page before it; prints the page
# count. Byte and form-feed pages hold at most 2500 bytes; a PDF page keeps the
# document's own page boundary and may be larger.
split_pages() {  # <text> <pagesdir> <kind> <seps>
  local text=$1 out=$2 kind=$3 seps=$4 endnl=0 endff=0 n i=0 size=$PAGE_BYTES
  if [ "$kind" = bytes ]; then
    [ "$(tail -c 1 "$text" | od -An -c | tr -d ' ')" != '\n' ] || endnl=1
    # Portable awk (no RT): hold each line until the next one proves it ended
    # in a newline; the last line gets one only when the file ended with one.
    n=$(LC_ALL=C awk -v dir="$out" -v size="$PAGE_BYTES" -v endnl="$endnl" '
      function flush() { if (buf != "") { n++; f = sprintf("%s/%04d.txt", dir, n); printf "%s", buf > f; close(f); buf = "" } }
      function add(line) {
        while (length(line) > size) {
          flush()
          buf = substr(line, 1, size); flush()
          line = substr(line, size + 1)
        }
        if (buf != "" && length(buf) + length(line) > size) flush()
        buf = buf line
      }
      BEGIN { n = 0; buf = ""; held = 0 }
      { if (held) add(prev "\n"); prev = $0; held = 1 }
      END { if (held) add(prev (endnl ? "\n" : "")); flush(); print n }' "$text") || return 1
    : > "$seps"
    while [ "$i" -lt "$n" ]; do
      printf 'none\n' >> "$seps"
      i=$((i + 1))
    done
    echo "$n"
    return 0
  fi
  [ "$(tail -c 1 "$text" | od -An -c | tr -d ' ')" = '\f' ] && endff=1
  [ "$kind" != pdf ] || size=0
  # Split on form feeds; cap each form-feed page at the page size at line
  # boundaries (a PDF page keeps its own boundary), and the separators keep the
  # join exact. awk drops a trailing empty page, so append it here when the text
  # ends with a form feed.
  LC_ALL=C awk -v dir="$out" -v seps="$seps" -v size="$size" -v endff="$endff" '
    function emit(piece, sep) {
      n++
      f = sprintf("%s/%04d.txt", dir, n)
      printf "%s", piece > f
      close(f)
      printf "%s\n", sep >> seps
    }
    function chunk(s, sep,   first, pos, rem, head, cut) {
      first = 1
      pos = 1
      rem = length(s)
      while (size > 0 && rem > size) {
        head = substr(s, pos, size)
        cut = match(head, /\n[^\n]*$/) ? RSTART : size
        emit(substr(s, pos, cut), first ? sep : "none")
        first = 0
        pos += cut
        rem -= cut
      }
      if (rem > 0 || first) emit(substr(s, pos, rem), first ? sep : "none")
    }
    BEGIN { n = 0; RS = "\f" }
    { chunk($0, (NR == 1 ? "none" : "ff")) }
    END { if (endff) emit("", "ff"); print n }' "$text"
}

# Join the archive's pages back into one stream on stdout.
join_pages() {  # <dir> <pages>
  local dir=$1 pages=$2 i=1 tok
  local -a seps=()
  [ -f "$dir/seps" ] || return 1
  while IFS= read -r tok; do
    seps+=("$tok")
  done < "$dir/seps"
  while [ "$i" -le "$pages" ]; do
    [ "${seps[$((i - 1))]:-none}" = ff ] && printf '\f'
    cat -- "$dir/pages/$(page_name "$i").txt" 2>/dev/null
    i=$((i + 1))
  done
}

cmd_ingest() {
  local file='' slug=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --slug) [ "$#" -ge 2 ] || die "--slug requires a value"; slug=$2; shift 2 ;;
      --slug=*) slug=${1#--slug=}; shift ;;
      --) shift; [ "$#" -le 1 ] && [ -z "$file" ] || die "ingest takes one file"; file=${1:-}; shift "$#" ;;
      -*) die "unknown ingest option '$1'" ;;
      *) [ -z "$file" ] || die "ingest takes one file"; file=$1; shift ;;
    esac
  done
  [ -n "$file" ] || die "usage: ingest <file> [--slug <slug>]"
  [ -f "$file" ] && [ -s "$file" ] || die "no such non-empty file '$file'"
  file=$(safe_path "$file")
  if [ -z "$slug" ]; then
    slug=$(basename -- "$file" | tr '[:upper:]' '[:lower:]' | LC_ALL=C sed 's/[^a-z0-9._-]/-/g; s/^[-.]*//')
  fi
  local dir sha abs
  dir=$(archive_dir "$slug") || exit 2
  sha=$(sha256_of "$file")
  abs=$(CDPATH='' cd -- "$(dirname -- "$file")" && printf '%s/%s' "$(pwd -P)" "$(basename -- "$file")")
  if [ -f "$dir/source" ]; then
    [ "$(source_field "$dir" sha256)" = "$sha" ] \
      || die "archive '$slug' already holds different bytes; ingest under a new --slug"
    echo "unchanged slug=$slug pages=$(source_field "$dir" pages) archive=$dir"
    return 0
  fi
  [ ! -e "$dir" ] || die "'$dir' exists without a source record; inspect it before reusing the slug"
  mkdir -p "$ARCHIVE_ROOT" || die "cannot create $ARCHIVE_ROOT"
  local tmp kind pages text_sha
  tmp=$(mktemp -d "$ARCHIVE_ROOT/.ingest-$slug.XXXXXX") || die "cannot create a staging directory"
  trap 'rm -rf -- "$tmp"' EXIT
  mkdir -p "$tmp/pages" "$tmp/index"
  kind=$(extract_text "$file" "$tmp/text") || exit 2
  pages=$(split_pages "$tmp/text" "$tmp/pages" "$kind" "$tmp/seps") || die "page split failed"
  case "$pages" in ''|*[!0-9]*|0*) die "page split produced no pages; refusing to archive" ;; esac
  if [ "$kind" = pdf ]; then
    local info_pages
    info_pages=$(pdfinfo_pages "$file")
    [ -z "$info_pages" ] || [ "$info_pages" = "$pages" ] \
      || die "'$file' has $info_pages pages per pdfinfo but $pages extracted pages; refusing to archive a PDF with skipped pages"
  fi
  text_sha=$(sha256_of "$tmp/text")
  join_pages "$tmp" "$pages" > "$tmp/joined" || die "cannot join the split pages"
  [ "$(sha256_of "$tmp/joined")" = "$text_sha" ] \
    || die "page split does not reproduce the source text; refusing to archive"
  rm -f -- "$tmp/text" "$tmp/joined"
  {
    printf 'path=%s\n' "$abs"
    printf 'sha256=%s\n' "$sha"
    printf 'text_sha256=%s\n' "$text_sha"
    printf 'bytes=%s\n' "$(wc -c < "$file" | tr -d ' ')"
    printf 'pages=%s\n' "$pages"
    printf 'split=%s\n' "$kind"
    printf 'ingested=%s\n' "$(date +%s)"
  } > "$tmp/source"
  mv -- "$tmp" "$dir" || die "cannot publish archive '$dir'"
  trap - EXIT
  echo "ingested slug=$slug pages=$pages archive=$dir"
}

cmd_next() {
  [ "$#" -ge 1 ] || die "usage: next <slug> [--count <n>]"
  local slug=$1 count=1 pages i shown=0
  shift
  case "${1:-}" in
    --count) count=${2:-}; [ "$#" -le 2 ] || die "next takes at most one --count" ;;
    --count=*) count=${1#--count=}; [ "$#" -le 1 ] || die "next takes at most one --count" ;;
    '') ;;
    *) die "unknown next option '$1'" ;;
  esac
  case "$count" in ''|*[!0-9]*|0*) die "--count must be a positive integer" ;; esac
  require_archive "$slug"
  pages=$(source_field "$DIR" pages)
  i=1
  while [ "$i" -le "$pages" ] && [ "$shown" -lt "$count" ]; do
    if ! entry_ok "$DIR/index/$(page_name "$i").txt"; then
      printf '%s\t%s\n' "$i" "$DIR/pages/$(page_name "$i").txt"
      shown=$((shown + 1))
    fi
    i=$((i + 1))
  done
  if [ "$shown" -eq 0 ]; then
    echo "all pages recorded; run: $SELF verify $slug"
    return 1
  fi
}

single_line() {
  case "$1" in *$'\n'*|*$'\r'*) return 1 ;; esac
  [ -n "$(printf '%s' "$1" | tr -d '[:space:]')" ]
}

cmd_record() {
  [ "$#" -ge 2 ] || die "usage: record <slug> <page> --keywords <text> --summary <text>"
  local slug=$1 page=$2 keywords='' summary='' have_k=0 have_s=0
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keywords) [ "$#" -ge 2 ] || die "--keywords requires a value"; keywords=$2; have_k=1; shift 2 ;;
      --summary) [ "$#" -ge 2 ] || die "--summary requires a value"; summary=$2; have_s=1; shift 2 ;;
      --keywords=*) keywords=${1#--keywords=}; have_k=1; shift ;;
      --summary=*) summary=${1#--summary=}; have_s=1; shift ;;
      *) die "unknown record option '$1'" ;;
    esac
  done
  [ "$have_k" -eq 1 ] && [ "$have_s" -eq 1 ] || die "record needs both --keywords and --summary"
  single_line "$keywords" || die "--keywords must be one non-empty line"
  single_line "$summary" || die "--summary must be one non-empty line"
  require_archive "$slug"
  case "$page" in ''|*[!0-9]*|0*) die "page must be a positive integer" ;; esac
  local pages
  pages=$(source_field "$DIR" pages)
  [ "$page" -le "$pages" ] || die "page $page is beyond the archive's $pages pages"
  local entry tmp
  entry="$DIR/index/$(page_name "$page").txt"
  tmp=$(mktemp "$DIR/index/.record.XXXXXX") || die "cannot write index entry"
  printf 'keywords: %s\nsummary: %s\n' "$keywords" "$summary" > "$tmp"
  mv -f -- "$tmp" "$entry" || die "cannot write index entry"
  rm -f -- "$DIR/verified"
  echo "recorded slug=$slug page=$page"
}

entry_ok() {  # <entry-file>
  [ -f "$1" ] || return 1
  grep -Eq '^keywords: *[^ ]' "$1" && grep -Eq '^summary: *[^ ]' "$1"
}

cmd_verify() {
  [ "$#" -eq 1 ] || die "usage: verify <slug>"
  require_archive "$1"
  local pages expect_sha i missing=0 indexed=0 actual extra tmp
  pages=$(source_field "$DIR" pages)
  expect_sha=$(source_field "$DIR" text_sha256)
  case "$pages" in ''|*[!0-9]*|0*) die "archive '$1' has no valid page count" ;; esac
  i=1
  while [ "$i" -le "$pages" ]; do
    if [ ! -f "$DIR/pages/$(page_name "$i").txt" ]; then
      echo "missing page file: $i"
      missing=$((missing + 1))
    elif entry_ok "$DIR/index/$(page_name "$i").txt"; then
      indexed=$((indexed + 1))
    else
      echo "unindexed page: $i"
      missing=$((missing + 1))
    fi
    i=$((i + 1))
  done
  actual=$(find "$DIR/pages" -maxdepth 1 -name '*.txt' | wc -l | tr -d ' ')
  extra=$(find "$DIR/index" -maxdepth 1 -name '*.txt' | wc -l | tr -d ' ')
  if [ "$actual" -ne "$pages" ]; then
    echo "page file count $actual does not match recorded pages=$pages"
    missing=$((missing + 1))
  fi
  if [ "$extra" -gt "$pages" ]; then
    echo "index entry count $extra exceeds recorded pages=$pages"
    missing=$((missing + 1))
  fi
  tmp=$(mktemp) || die "cannot create a temporary file"
  if ! join_pages "$DIR" "$pages" > "$tmp"; then
    echo "missing page separator record: $DIR/seps"
    missing=$((missing + 1))
  elif [ "$(sha256_of "$tmp")" != "$expect_sha" ]; then
    echo "joined pages do not reproduce the ingested text"
    missing=$((missing + 1))
  fi
  rm -f -- "$tmp"
  if [ "$missing" -ne 0 ]; then
    rm -f -- "$DIR/verified"
    echo "incomplete pages=$pages indexed=$indexed problems=$missing"
    return 1
  fi
  tmp=$(mktemp "$DIR/.verified.XXXXXX") || die "cannot write the verified mark"
  printf 'pages=%s at=%s\n' "$pages" "$(date +%s)" > "$tmp"
  mv -f -- "$tmp" "$DIR/verified" || die "cannot write the verified mark"
  echo "verified pages=$pages indexed=$indexed"
}

require_verified() {  # <slug>
  require_archive "$1"
  [ -f "$DIR/verified" ] || { echo "error: archive '$1' is not verified; finish indexing and run: $SELF verify $1" >&2; exit 3; }
}

cmd_lookup() {
  [ "$#" -ge 2 ] || die "usage: lookup <slug> <term>..."
  local slug=$1 term terms=''
  shift
  for term in "$@"; do
    single_line "$term" || die "lookup terms must be non-empty single lines"
    terms="$terms$term
"
  done
  require_verified "$slug"
  # One pass over the entries in page order; plain substring match, no regex.
  RI_TERMS=$terms LC_ALL=C awk -v dir="$DIR/index" -v pages="$(source_field "$DIR" pages)" '
    BEGIN {
      nt = split(tolower(ENVIRON["RI_TERMS"]), t, "\n")
      found = 0
      for (i = 1; i <= pages; i++) {
        f = sprintf("%s/%04d.txt", dir, i)
        k = ""; s = ""; hk = 0; hs = 0
        while ((getline line < f) > 0) {
          if (!hk && line ~ /^keywords:/) { k = line; sub(/^keywords: */, "", k); hk = 1 }
          else if (!hs && line ~ /^summary:/) { s = line; sub(/^summary: */, "", s); hs = 1 }
        }
        close(f)
        lc = tolower(k " " s)
        for (j = 1; j <= nt; j++) {
          if (t[j] != "" && index(lc, t[j])) { printf "page %d: %s | %s\n", i, k, s; found++; break }
        }
      }
      exit (found ? 0 : 1)
    }' && return 0
  echo "no pages match; source: $(source_field "$DIR" path)"
  return 1
}

cmd_page() {
  [ "$#" -eq 2 ] || die "usage: page <slug> <page>"
  require_archive "$1"
  case "$2" in ''|*[!0-9]*|0*) die "page must be a positive integer" ;; esac
  local f
  f="$DIR/pages/$(page_name "$2").txt"
  [ -f "$f" ] || die "archive '$1' has no page $2"
  cat -- "$f"
}

cmd_list() {
  [ -d "$ARCHIVE_ROOT" ] || return 0
  local d slug pages indexed verified i
  for d in "$ARCHIVE_ROOT"/*/; do
    [ -f "$d/source" ] || continue
    d=${d%/}
    slug=$(basename -- "$d")
    pages=$(source_field "$d" pages)
    indexed=0; i=1
    while [ "$i" -le "${pages:-0}" ]; do
      entry_ok "$d/index/$(page_name "$i").txt" && indexed=$((indexed + 1))
      i=$((i + 1))
    done
    verified=no; [ -f "$d/verified" ] && verified=yes
    printf '%s\tpages=%s\tindexed=%s\tverified=%s\tsource=%s\n' "$slug" "$pages" "$indexed" "$verified" "$(source_field "$d" path)"
  done
}

cmd_brief_section() {
  [ "$#" -ge 1 ] || die "usage: brief-section <slug>..."
  local slug lines=''
  for slug in "$@"; do
    require_verified "$slug"
    lines="$lines- \`$slug\`: $(source_field "$DIR" pages) pages of \`$(source_field "$DIR" path)\`
"
  done
  printf '%s\n' '# Resource index' \
    'These large resources are indexed page by page; consult the index before reading them, and never read one whole.'
  printf '%s' "$lines"
  local env cmd
  if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
    env="FM_DATA_OVERRIDE=$(printf '%q' "$DATA")"
  else
    env="FM_HOME=$(printf '%q' "$FM_HOME")"
  fi
  cmd="$env $(printf '%q' "$SELF")"
  printf '%s\n' \
    "Find pages with \`$cmd lookup <slug> <term>...\` and read each one with \`$cmd page <slug> <page>\`." \
    'If a lookup finds nothing relevant, try other terms, then read pages in order rather than skipping any; say in your report which pages you read.'
}

[ "$#" -ge 1 ] || { usage >&2; exit 2; }
command=$1
shift
case "$command" in
  needs) cmd_needs "$@" ;;
  ingest) cmd_ingest "$@" ;;
  next) cmd_next "$@" ;;
  record) cmd_record "$@" ;;
  verify) cmd_verify "$@" ;;
  lookup) cmd_lookup "$@" ;;
  page) cmd_page "$@" ;;
  list) cmd_list "$@" ;;
  brief-section) cmd_brief_section "$@" ;;
  -h|--help|help) usage ;;
  *) die "unknown command '$command' (see --help)" ;;
esac
