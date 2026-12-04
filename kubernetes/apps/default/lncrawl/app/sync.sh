#!/usr/bin/env bash
# Copies EPUBs from two lncrawl libraries to the BookOrbit share. Needs bash, curl and jq.
#   complete:    one EPUB per novel, rewritten when its size changes.
#   in-progress: one EPUB per FINISHED volume (a higher volume exists). A written file is final.
# A novel in both libraries follows the "complete" rule only. The script never deletes a file.
# Env: LNCRAWL_URL, LNCRAWL_EMAIL, LNCRAWL_PASSWORD, COMPLETE_LIBRARY, INPROGRESS_LIBRARY,
#      COMPLETE_DIR, INPROGRESS_DIR.
# Optional: DRY_RUN=1 (read only: no jobs, no writes), POLL_SECONDS, JOB_TIMEOUT_SECONDS.
set -u -o pipefail

: "${LNCRAWL_URL:?}" "${LNCRAWL_EMAIL:?}" "${LNCRAWL_PASSWORD:?}"
COMPLETE_LIBRARY=${COMPLETE_LIBRARY:-complete}
INPROGRESS_LIBRARY=${INPROGRESS_LIBRARY:-in-progress}
COMPLETE_DIR=${COMPLETE_DIR:-/books/novels/complete}
INPROGRESS_DIR=${INPROGRESS_DIR:-/books/novels/in-progress}
DRY_RUN=${DRY_RUN:-0}
POLL_SECONDS=${POLL_SECONDS:-10}
JOB_TIMEOUT_SECONDS=${JOB_TIMEOUT_SECONDS:-7200}

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

umask 077
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
HEADER_FILE=$WORK/auth-header

# api METHOD PATH [JSON_BODY]
api() {
  local method=$1 path=$2 body=${3-}
  if [ -n "$body" ]; then
    curl -sS --fail-with-body --connect-timeout 10 --max-time 120 -X "$method" \
      -H "@$HEADER_FILE" -H 'Content-Type: application/json' -d "$body" "$LNCRAWL_URL$path"
  else
    curl -sS --fail-with-body --connect-timeout 10 --max-time 120 -X "$method" \
      -H "@$HEADER_FILE" "$LNCRAWL_URL$path"
  fi
}

login() {
  local response
  response=$(jq -n --arg e "$LNCRAWL_EMAIL" --arg p "$LNCRAWL_PASSWORD" '{email: $e, password: $p}' |
    curl -sS --fail-with-body --connect-timeout 10 --max-time 60 -X POST \
      -H 'Content-Type: application/json' -d @- "$LNCRAWL_URL/api/auth/login") || {
    log "login failed: $response"
    return 1
  }
  TOKEN=$(jq -er .token <<<"$response") || return 1
  printf 'Authorization: Bearer %s\n' "$TOKEN" >"$HEADER_FILE"
}

# wait_job JOB_ID: returns 0 only when the job ends with status SUCCESS (2).
wait_job() {
  local id=$1 job status deadline
  deadline=$(($(date +%s) + JOB_TIMEOUT_SECONDS))
  while :; do
    job=$(api GET "/api/job/$id") || return 1
    if [ "$(jq -r .is_done <<<"$job")" = true ]; then
      status=$(jq -r .status <<<"$job")
      [ "$status" = 2 ] && return 0
      log "job $id ended with status $status: $(jq -r '.error // ""' <<<"$job")"
      return 1
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "job $id did not finish in ${JOB_TIMEOUT_SECONDS}s"
      return 1
    fi
    sleep "$POLL_SECONDS"
  done
}

# run_job CREATE_PATH JSON_BODY: starts a job and waits for it.
run_job() {
  local job_id
  job_id=$(api POST "$1" "$2" | jq -er .id) || return 1
  wait_job "$job_id"
}

fetch_latest() {
  run_job /api/job/create/fetch-latest "$(jq -n --arg id "$1" '{novel_id: $id}')"
}

# make_epub NOVEL_ID [VOLUME_SERIAL]: without a serial it builds the whole novel.
make_epub() {
  run_job /api/job/create/make-artifacts \
    "$(jq -n --arg id "$1" --arg v "${2-}" '{novel_id: $id, formats: ["epub"]} + (if $v == "" then {} else {volume: ($v | tonumber)} end)')"
}

# latest_epub NOVEL_ID [VOLUME_SERIAL]: prints the newest available EPUB artifact.
latest_epub() {
  local query=
  [ -n "${2-}" ] && query="?volume=$2"
  api GET "/api/novel/$1/artifacts$query" |
    jq -ec '[.[] | select(.format == "epub" and .is_available)] | first // empty'
}

# safe_name TITLE: a name that is valid on SMB and has no path parts.
safe_name() {
  local name
  name=$(printf '%s' "$1" | tr '/\\:*?"<>|' '_' | tr -s ' ' | sed -e 's/^[ .]*//' -e 's/[ .]*$//')
  printf '%s' "${name:0:150}"
}

# write_epub NOVEL_ID ARTIFACT_JSON DEST: download to a hidden temp name, check the size, then mv.
write_epub() {
  local id=$1 artifact=$2 dest=$3 file_name size dir part
  file_name=$(jq -r .file_name <<<"$artifact")
  size=$(jq -r .file_size <<<"$artifact")
  dir=$(dirname "$dest")
  part=$dir/.$(basename "$dest").part
  mkdir -p "$dir" || return 1
  # The static file route takes the token as a query parameter.
  if ! curl -sS --fail --connect-timeout 10 --max-time 1800 -o "$part" \
    "$LNCRAWL_URL/static/novels/$id/artifacts/$(jq -rn --arg f "$file_name" '$f | @uri')?token=$TOKEN"; then
    rm -f "$part"
    log "download failed for $dest"
    return 1
  fi
  if [ "$(stat -c %s "$part")" != "$size" ]; then
    rm -f "$part"
    log "size mismatch for $dest: expected $size bytes"
    return 1
  fi
  mv -f "$part" "$dest" || return 1
  log "wrote $dest ($size bytes)"
}

# sync_complete NOVEL_ID TITLE
sync_complete() {
  local id=$1 title=$2 name artifact size dest
  name=$(safe_name "$title")
  [ -n "$name" ] || name=$id
  dest=$COMPLETE_DIR/$name/$name.epub

  if [ "$DRY_RUN" != 1 ]; then
    fetch_latest "$id" && make_epub "$id" || return 1
  fi
  if ! artifact=$(latest_epub "$id"); then
    if [ "$DRY_RUN" = 1 ]; then
      log "dry run: would build and write $dest"
      return 0
    fi
    log "no EPUB for '$title'"
    return 1
  fi
  size=$(jq -r .file_size <<<"$artifact")
  if [ -f "$dest" ] && [ "$(stat -c %s "$dest")" = "$size" ]; then
    log "unchanged: $dest ($size bytes)"
    return 0
  fi
  if [ "$DRY_RUN" = 1 ]; then
    log "dry run: would write $dest ($size bytes)"
    return 0
  fi
  write_epub "$id" "$artifact" "$dest"
}

# sync_inprogress NOVEL_ID TITLE
sync_inprogress() {
  local id=$1 title=$2 name volumes serial dest artifact failed=0
  name=$(safe_name "$title")
  [ -n "$name" ] || name=$id

  # Fetch first, so new chapters and new volumes are known before the volume list is read.
  if [ "$DRY_RUN" != 1 ]; then
    fetch_latest "$id" || return 1
  fi
  volumes=$(api GET "/api/novel/$id/volumes" |
    jq -r '(map(.serial) | max) as $last | .[] | select(.serial < $last and .chapter_count > 0) | .serial' |
    sort -n) || return 1

  while IFS= read -r serial; do
    [ -n "$serial" ] || continue
    dest=$INPROGRESS_DIR/$name/$(printf '%s - Vol %02d.epub' "$name" "$serial")
    # A written volume is final. Never overwrite it, even when the size differs.
    [ -e "$dest" ] && continue
    if [ "$DRY_RUN" = 1 ]; then
      log "dry run: would build and write $dest"
      continue
    fi
    if make_epub "$id" "$serial" &&
      artifact=$(latest_epub "$id" "$serial") &&
      write_epub "$id" "$artifact" "$dest"; then
      continue
    fi
    log "FAILED: volume $serial of '$title'"
    failed=1
  done <<<"$volumes"
  [ "$failed" -eq 0 ]
}

# load_novels LIBRARY_NAME OUTPUT_FILE: writes one {"id","title"} JSON line per novel.
# Returns 2 when the library does not exist, 1 on another error.
load_novels() {
  local name=$1 out=$2 library_id page count offset=0
  library_id=$(api GET "/api/library/public?limit=100&query=$(jq -rn --arg q "$name" '$q | @uri')" |
    jq -er --arg n "$name" '[.items[] | select(.name == $n)] | first | .id') || return 2
  : >"$out"
  while :; do
    page=$(api GET "/api/library/$library_id/novels?offset=$offset&limit=100") || return 1
    jq -c '.items[] | {id, title}' <<<"$page" >>"$out" || return 1
    count=$(jq '.items | length' <<<"$page")
    offset=$((offset + count))
    [ "$count" -gt 0 ] && [ "$offset" -lt "$(jq .total <<<"$page")" ] || break
  done
}

login || exit 1

failed=0
missing=0
complete_novels=$WORK/complete
inprogress_novels=$WORK/inprogress
: >"$complete_novels"
: >"$inprogress_novels"

for kind in complete inprogress; do
  if [ "$kind" = complete ]; then
    library=$COMPLETE_LIBRARY
    file=$complete_novels
  else
    library=$INPROGRESS_LIBRARY
    file=$inprogress_novels
  fi
  load_novels "$library" "$file"
  case $? in
    0) log "library '$library' has $(wc -l <"$file") novels" ;;
    2)
      log "WARNING: library '$library' not found or not public. Skipping it."
      missing=$((missing + 1))
      ;;
    *)
      log "FAILED: cannot read library '$library'"
      failed=$((failed + 1))
      ;;
  esac
done

if [ "$missing" -eq 2 ]; then
  log "both libraries are missing"
  exit 1
fi

while IFS= read -r novel; do
  title=$(jq -r .title <<<"$novel")
  log "complete: '$title'"
  sync_complete "$(jq -r .id <<<"$novel")" "$title" || {
    failed=$((failed + 1))
    log "FAILED: '$title'"
  }
done <"$complete_novels"

while IFS= read -r novel; do
  id=$(jq -r .id <<<"$novel")
  title=$(jq -r .title <<<"$novel")
  if jq -e --arg id "$id" 'select(.id == $id)' "$complete_novels" >/dev/null; then
    log "in both libraries, only the complete rule applies: '$title'"
    continue
  fi
  log "in-progress: '$title'"
  sync_inprogress "$id" "$title" || {
    failed=$((failed + 1))
    log "FAILED: '$title'"
  }
done <"$inprogress_novels"

[ "$failed" -eq 0 ] || {
  log "$failed failure(s)"
  exit 1
}
log "sync finished"
