#!/usr/bin/env bash
# Copies the EPUB of every novel in one lncrawl library to a folder on the BookOrbit share.
# Needs bash, curl and jq. Env: LNCRAWL_URL, LNCRAWL_EMAIL, LNCRAWL_PASSWORD, LIBRARY_NAME, OUT_DIR.
# Optional: DRY_RUN=1 (read only: no jobs, no writes), POLL_SECONDS, JOB_TIMEOUT_SECONDS.
set -u -o pipefail

: "${LNCRAWL_URL:?}" "${LNCRAWL_EMAIL:?}" "${LNCRAWL_PASSWORD:?}"
LIBRARY_NAME=${LIBRARY_NAME:-sync}
OUT_DIR=${OUT_DIR:-/books/novels}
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

# safe_name TITLE: a name that is valid on SMB and has no path parts.
safe_name() {
  local name
  name=$(printf '%s' "$1" | tr '/\\:*?"<>|' '_' | tr -s ' ' | sed -e 's/^[ .]*//' -e 's/[ .]*$//')
  printf '%s' "${name:0:150}"
}

# sync_novel NOVEL_ID TITLE
sync_novel() {
  local id=$1 title=$2 name artifact file_name size dir dest part
  name=$(safe_name "$title")
  [ -n "$name" ] || name=$id

  if [ "$DRY_RUN" != 1 ]; then
    run_job /api/job/create/fetch-latest "$(jq -n --arg id "$id" '{novel_id: $id}')" || return 1
    run_job /api/job/create/make-artifacts "$(jq -n --arg id "$id" '{novel_id: $id, formats: ["epub"]}')" || return 1
  fi

  artifact=$(api GET "/api/novel/$id/artifacts" |
    jq -ec '[.[] | select(.format == "epub" and .is_available)] | first // empty') || {
    log "no EPUB for '$title'"
    return 1
  }
  file_name=$(jq -r .file_name <<<"$artifact")
  size=$(jq -r .file_size <<<"$artifact")

  dir=$OUT_DIR/$name
  dest=$dir/$name.epub
  if [ -f "$dest" ] && [ "$(stat -c %s "$dest")" = "$size" ]; then
    log "unchanged: '$title' ($size bytes)"
    return 0
  fi
  if [ "$DRY_RUN" = 1 ]; then
    log "dry run: would write $dest ($size bytes)"
    return 0
  fi

  mkdir -p "$dir" || return 1
  part=$dir/.$name.epub.part
  # The static file route takes the token as a query parameter.
  if ! curl -sS --fail --connect-timeout 10 --max-time 1800 -o "$part" \
    "$LNCRAWL_URL/static/novels/$id/artifacts/$(jq -rn --arg f "$file_name" '$f | @uri')?token=$TOKEN"; then
    rm -f "$part"
    log "download failed for '$title'"
    return 1
  fi
  if [ "$(stat -c %s "$part")" != "$size" ]; then
    rm -f "$part"
    log "size mismatch for '$title': expected $size bytes"
    return 1
  fi
  mv -f "$part" "$dest" || return 1
  log "wrote $dest ($size bytes)"
}

login || exit 1

library_id=$(api GET "/api/library/my?limit=100&query=$(jq -rn --arg q "$LIBRARY_NAME" '$q | @uri')" |
  jq -er --arg n "$LIBRARY_NAME" '[.items[] | select(.name == $n)] | first | .id') || {
  log "library '$LIBRARY_NAME' not found for this user"
  exit 1
}

novels=$WORK/novels
: >"$novels"
offset=0
while :; do
  page=$(api GET "/api/library/$library_id/novels?offset=$offset&limit=100") || exit 1
  jq -c '.items[] | {id, title}' <<<"$page" >>"$novels"
  count=$(jq '.items | length' <<<"$page")
  offset=$((offset + count))
  [ "$count" -gt 0 ] && [ "$offset" -lt "$(jq .total <<<"$page")" ] || break
done
log "library '$LIBRARY_NAME' has $(wc -l <"$novels") novels"

failed=0
while IFS= read -r novel; do
  id=$(jq -r .id <<<"$novel")
  title=$(jq -r .title <<<"$novel")
  log "syncing '$title'"
  sync_novel "$id" "$title" || {
    failed=$((failed + 1))
    log "FAILED: '$title'"
  }
done <"$novels"

[ "$failed" -eq 0 ] || {
  log "$failed novel(s) failed"
  exit 1
}
log "sync finished"
