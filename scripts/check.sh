#!/usr/bin/env bash
# Health check for Cape Town Window: site uptime + YouTube liveness per camera.
# Writes a failure report to $REPORT_FILE (one line per problem) and exits 0;
# the workflow decides whether to open/close the alert issue.
#
# An empty report only means "healthy" if the cameras were actually checked.
# When they could not be (Data API down, quota spent, key missing), the report
# is empty too, so $STATUS_FILE (optional) records which it was: "checked", or
# "not checked: <reason>". The watcher uses it so that a run of skipped checks
# fails loudly instead of logging "all clear" (2026-11-06).
set -u

# The canonical address. The apex 301-redirects here, so check this one
# directly rather than relying on a redirect hop.
SITE_URL="https://www.capetownwindow.com"
APEX_URL="https://capetownwindow.com"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0 Safari/537.36"
REPORT_FILE="${REPORT_FILE:-report.txt}"
STATUS_FILE="${STATUS_FILE:-/dev/null}"
: > "$REPORT_FILE"
cameras_status="not checked: unknown reason"

# --- 1. Site uptime -----------------------------------------------------------
# -L follows redirects. Without it this check reported SITE DOWN for two runs on
# 2026-09-12, when the apex started 301-redirecting to www: curl returned
# Cloudflare's redirect page, which does not contain "Cape Town Window".
site_ok=true
if ! curl -fsSL --max-time 20 "$SITE_URL" | grep -q "Cape Town Window"; then
  sleep 5
  if ! curl -fsSL --max-time 20 "$SITE_URL" | grep -q "Cape Town Window"; then
    site_ok=false
    echo "SITE DOWN: $SITE_URL did not return the app (checked twice)" >> "$REPORT_FILE"
  fi
fi

# --- 1b. Apex still redirects to the canonical host ----------------------------
# Load-bearing for search: if the apex stops redirecting, the same site answers
# on two addresses again and Google splits the ranking between them. Silent
# otherwise, so check it here rather than find out months later.
if [ "$site_ok" = true ]; then
  apex_target=$(curl -fsS --max-time 20 -o /dev/null -w '%{redirect_url}' "$APEX_URL" 2>/dev/null || true)
  case "$apex_target" in
    https://www.capetownwindow.com*) ;;
    *) echo "APEX NOT REDIRECTING: $APEX_URL should 301 to $SITE_URL but returned '${apex_target:-no redirect}'. Check Rules > Redirect Rules in Cloudflare." >> "$REPORT_FILE" ;;
  esac
fi

# --- 2. Camera liveness (YouTube-aware: isLive, not URL reachability) ----------
# Uses the innertube player endpoint: videoDetails.isLive is true only while a
# stream is actually live, and the endpoint is not consent/bot-walled the way
# watch pages are for datacenter IPs. Falls back to the watch page if needed.
check_camera() {
  local id="$1" name="$2" video_id="$3"
  local resp
  resp=$(curl -fsS --max-time 20 -A "$UA" \
    -H "Content-Type: application/json" \
    -X POST "https://www.youtube.com/youtubei/v1/player" \
    -d "{\"context\":{\"client\":{\"clientName\":\"WEB\",\"clientVersion\":\"2.20240101.00.00\"}},\"videoId\":\"${video_id}\"}" \
    2>/dev/null)
  if [ -n "$resp" ] && echo "$resp" | jq -e '.videoDetails != null' >/dev/null 2>&1; then
    if echo "$resp" | jq -e '.videoDetails.isLive == true' >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  # Fallback: watch-page scrape (works from residential IPs, often bot-walled in CI)
  local html
  html=$(curl -fsS --max-time 20 -A "$UA" -H "Accept-Language: en" \
    "https://www.youtube.com/watch?v=${video_id}" 2>/dev/null) || return 2
  if echo "$html" | grep -q '"isLiveNow":true'; then
    return 0
  fi
  return 1
}

total=0
failed_ids=()

if [ -n "${YT_API_KEY:-}" ]; then
  # Preferred path: official YouTube Data API. One batched call; reliable from
  # CI (unlike scraping, which YouTube bot-walls for datacenter IPs).
  # snippet.liveBroadcastContent is "live" while streaming, "none" once ended.
  # status.embeddable is false when the owner has disabled embedding, in which
  # case the stream plays on YouTube but not inside the site's iframe.
  mapfile -t rows < <(jq -r '.cameras[] | select(.enabled) | [.id, .name, .streamUrl] | @tsv' cameras.json)
  ids=""
  for row in "${rows[@]}"; do
    url=$(echo "$row" | cut -f3)
    vid=$(echo "$url" | sed -E 's#.*/embed/([A-Za-z0-9_-]{11}).*#\1#')
    ids="${ids:+$ids,}$vid"
  done
  total=${#rows[@]}
  api_resp=$(curl -fsS --max-time 20 \
    "https://www.googleapis.com/youtube/v3/videos?part=snippet,status,liveStreamingDetails&id=${ids}&key=${YT_API_KEY}" 2>/dev/null)
  if [ -z "$api_resp" ]; then
    echo "YouTube Data API call failed — skipping camera checks this run." >&2
    cameras_status="not checked: the YouTube Data API call failed (outage, spent quota or a bad key)"
  else
    for row in "${rows[@]}"; do
      id=$(echo "$row" | cut -f1); name=$(echo "$row" | cut -f2); url=$(echo "$row" | cut -f3)
      vid=$(echo "$url" | sed -E 's#.*/embed/([A-Za-z0-9_-]{11}).*#\1#')
      state=$(echo "$api_resp" | jq -r --arg v "$vid" '.items[] | select(.id == $v) | .snippet.liveBroadcastContent // "missing"')
      embeddable=$(echo "$api_resp" | jq -r --arg v "$vid" '.items[] | select(.id == $v) | .status.embeddable')
      ended_at=$(echo "$api_resp" | jq -r --arg v "$vid" '.items[] | select(.id == $v) | .liveStreamingDetails.actualEndTime // empty')
      title=$(echo "$api_resp" | jq -r --arg v "$vid" '.items[] | select(.id == $v) | .snippet.title // empty')
      # When the stream began: the date on the picture. An ended stream's
      # recording plays from here, which is how a camera ends up a day behind.
      started_at=$(echo "$api_resp" | jq -r --arg v "$vid" '.items[] | select(.id == $v) | .liveStreamingDetails.actualStartTime // empty')
      [ -n "$state" ] && echo "${name}: video ${vid}, ${state}, started ${started_at:-unknown}${ended_at:+, ended $ended_at}" >&2
      if [ -z "$state" ]; then
        failed_ids+=("CAMERA REMOVED: ${name} (${id}, video ${vid}) — video no longer exists or is private")
      elif [ "$state" != "live" ]; then
        failed_ids+=("CAMERA NOT LIVE: ${name} (${id}, video ${vid}) — liveBroadcastContent=${state}${started_at:+; visitors see the recording from ${started_at}}")
      # liveBroadcastContent can still say "live" after a stream has ended,
      # while visitors see its recording (2026-10-15). actualEndTime settles
      # it. Same rule as auto-repoint.sh, so the repair job agrees it is dead.
      elif [ -n "$ended_at" ]; then
        failed_ids+=("CAMERA NOT LIVE: ${name} (${id}, video ${vid}) — stream ended at ${ended_at}; visitors see its recording from ${started_at:-its start}")
      elif echo "$title" | grep -qi 'replay'; then
        failed_ids+=("CAMERA NOT LIVE: ${name} (${id}, video ${vid}) — titled as a replay: ${title}")
      elif [ "$embeddable" = "false" ]; then
        failed_ids+=("CAMERA NOT EMBEDDABLE: ${name} (${id}, video ${vid}) — live on YouTube but the owner disabled embedding, so it will not play on the site")
      fi
    done
    checks_trusted=true  # API answers are real data; no bot-wall ambiguity
    cameras_status="checked"
  fi
else
  # Fallback path (no API key): scrape-based checks. YouTube usually bot-walls
  # CI runners, in which case the guard below skips camera alerts entirely.
  while IFS=$'\t' read -r id name url; do
    video_id=$(echo "$url" | sed -E 's#.*/embed/([A-Za-z0-9_-]{11}).*#\1#')
    total=$((total + 1))
    check_camera "$id" "$name" "$video_id"
    rc=$?
    if [ "$rc" -ne 0 ]; then
      sleep 10  # one retry; transient fetch issues are common from CI runners
      check_camera "$id" "$name" "$video_id"
      rc=$?
    fi
    case "$rc" in
      1) failed_ids+=("CAMERA NOT LIVE: ${name} (${id}, video ${video_id}) — stream has ended or is offline") ;;
      2) failed_ids+=("CAMERA CHECK FAILED: ${name} (${id}, video ${video_id}) — could not reach YouTube for this video") ;;
    esac
  done < <(jq -r '.cameras[] | select(.enabled) | [.id, .name, .streamUrl] | @tsv' cameras.json)
fi

# --- 3. Cameras auto-repoint has paused -----------------------------------------
# Hidden from visitors because their stream ended with nothing to replace it.
# Reported so the alert stays open and the watcher keeps starting the monitor,
# whose repoint job switches them back on once their channel is live again.
# Kept apart from failed_ids so the bot-wall guard below counts only checks.
paused_lines=()
while IFS=$'\t' read -r id name since; do
  [ -n "$id" ] && paused_lines+=("CAMERA PAUSED: ${name} (${id}) — its stream ended with nothing live to replace it, so it has been hidden from visitors since ${since}. Auto-repoint keeps looking: a replacement it may apply switches it back on, anything else arrives as a PR. To keep it off for good, delete its autoPaused.")
done < <(jq -r '.cameras[] | select(.enabled != true and (.autoPaused // "") != "") | [.id, .name, .autoPaused] | @tsv' cameras.json)

# Sanity guard (scrape path only): if EVERY camera failed but the site is up,
# the runner is almost certainly being bot-walled by YouTube. Don't raise a
# false alarm. API results are trusted as-is.
if [ "${checks_trusted:-false}" != true ] && [ "$total" -gt 0 ] && \
   [ "${#failed_ids[@]}" -eq "$total" ] && [ "$site_ok" = true ]; then
  echo "All ${total} cameras unreadable from this runner — likely YouTube bot wall, not real outages. Skipping camera alerts." >&2
  cameras_status="not checked: YT_API_KEY is not set and YouTube blocked the fallback check"
else
  # The scrape path read at least one camera, so it is a real answer.
  if [ -z "${YT_API_KEY:-}" ]; then cameras_status="checked"; fi
  for line in "${failed_ids[@]}"; do
    echo "$line" >> "$REPORT_FILE"
  done
fi
for line in "${paused_lines[@]}"; do
  echo "$line" >> "$REPORT_FILE"
done

# No enabled cameras is a real answer, not a skipped check.
[ "$total" -eq 0 ] && cameras_status="checked"
echo "$cameras_status" > "$STATUS_FILE"

echo "Checked site + ${total} cameras; $(wc -l < "$REPORT_FILE") problem(s) recorded. Cameras: ${cameras_status}." >&2
exit 0
