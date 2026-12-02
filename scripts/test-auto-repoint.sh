#!/usr/bin/env bash
# Tests for scripts/auto-repoint.sh, with the YouTube Data API faked.
#
# Each case writes a small cameras.json and the API responses it should see,
# puts a fake `curl` first on PATH, runs the real script and checks what it
# decided. Run locally or in CI: bash scripts/test-auto-repoint.sh (needs jq).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAILURES=0

# A fake curl that answers from $FIXTURES instead of the network.
# videos?...&id=<one id> -> video-<id>.json if present, else videos.json
# search?...             -> search.json
# playlistItems?...      -> playlist.json if present, else a failed request
make_fake_curl() {
  mkdir -p "$1"
  cat > "$1/curl" <<'EOF'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *"/search?"*) cat "$FIXTURES/search.json" ;;
  *"/playlistItems?"*)
    if [ -f "$FIXTURES/playlist.json" ]; then cat "$FIXTURES/playlist.json"; else exit 22; fi ;;
  *"/videos?"*)
    id=$(echo "$url" | sed -E 's#.*[?&]id=([^&]+).*#\1#')
    if [ -f "$FIXTURES/video-$id.json" ]; then cat "$FIXTURES/video-$id.json"; else cat "$FIXTURES/videos.json"; fi ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$1/curl"
}

video() { # id title state embeddable channel [actualStartTime] [actualEndTime]
  local live='{}'
  if [ -n "${6:-}" ] || [ -n "${7:-}" ]; then
    live=$(jq -cn --arg s "${6:-}" --arg e "${7:-}" \
      '{} + (if $s != "" then {actualStartTime: $s} else {} end) + (if $e != "" then {actualEndTime: $e} else {} end)')
  fi
  printf '{"id":"%s","snippet":{"title":"%s","liveBroadcastContent":"%s","channelId":"%s"},"status":{"embeddable":%s},"liveStreamingDetails":%s}' "$1" "$2" "$3" "$5" "$4" "$live"
}

# run_case <name> ; expects $WORK prepared with cameras.json and $FIXTURES
run_case() {
  local out
  out=$(cd "$WORK" && FIXTURES="$FIXTURES" PATH="$WORK/bin:$PATH" YT_API_KEY=test SEARCH_PAUSED="${SEARCH_PAUSED:-false}" GITHUB_OUTPUT="$WORK/output" \
    SUMMARY_FILE="$WORK/summary.md" REVIEW_FILE="$WORK/review.tsv" bash "$ROOT/scripts/auto-repoint.sh" 2>&1)
  # What the PR would hold: the review list applied on top of what went to main.
  rm -f "$WORK/review.json"
  if [ -f "$WORK/review.tsv" ]; then
    mkdir -p "$WORK/pr" && cp "$WORK/cameras.json" "$WORK/pr/"
    (cd "$WORK/pr" && bash "$ROOT/scripts/auto-repoint.sh" --apply-review "$WORK/review.tsv")
    cp "$WORK/pr/cameras.json" "$WORK/review.json"
  fi
  CHANGED=$(grep '^changed=' "$WORK/output" | tail -1 | cut -d= -f2)
  AUTOMERGE=$(grep '^automerge=' "$WORK/output" | tail -1 | cut -d= -f2)
  DIRECT=$(grep '^direct=' "$WORK/output" | tail -1 | cut -d= -f2)
  REVIEW=$(grep '^review=' "$WORK/output" | tail -1 | cut -d= -f2)
}
# What goes straight to main (cameras.json) and what the PR would hold.
URL_OF() { jq -r --arg id "$1" '.cameras[] | select(.id == $id) | .streamUrl' "$WORK/cameras.json"; }
ON_OF() { jq -r --arg id "$1" '.cameras[] | select(.id == $id) | .enabled' "$WORK/cameras.json"; }
PAUSED_OF() { jq -r --arg id "$1" '.cameras[] | select(.id == $id) | .autoPaused // ""' "$WORK/cameras.json"; }
NOTE_OF() { jq -r --arg id "$1" '.cameras[] | select(.id == $id) | .note // ""' "$WORK/cameras.json"; }
REVIEW_URL_OF() { jq -r --arg id "$1" '.cameras[] | select(.id == $id) | .streamUrl' "$WORK/review.json"; }
REVIEW_ON_OF() { jq -r --arg id "$1" '.cameras[] | select(.id == $id) | .enabled' "$WORK/review.json"; }

expect() { # description actual expected
  if [ "$2" = "$3" ]; then
    echo "  ok   $1"
  else
    echo "  FAIL $1: expected '$3', got '$2'"
    FAILURES=$((FAILURES + 1))
  fi
}

setup() { # camera definitions as JSON array
  WORK=$(mktemp -d)
  FIXTURES="$WORK/fixtures"
  mkdir -p "$FIXTURES"
  make_fake_curl "$WORK/bin"
  printf '{"version":"1.9","updated":"2026-09-09","cameras":%s}\n' "$1" > "$WORK/cameras.json"
}

CAM_A='{"id":"sea-point","name":"Sea Point","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDaaaaaaaa","enabled":true,"channelId":"UCvanilla","titleMatch":"Sea Point"}'
CAM_B='{"id":"cbd","name":"CBD","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDbbbbbbbb","enabled":true,"channelId":"UCvanilla","titleMatch":"CBD"}'

echo "Same channel, exactly the same title: repoint and allow the merge"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge allowed" "$AUTOMERGE" true
expect "stream URL rewritten" "$(URL_OF sea-point)" "https://www.youtube.com/embed/NEWaaaaaaaa"
expect "summary says it may merge itself" "$(grep -c 'may merge itself' "$WORK/summary.md")" 1

echo "Title changed: repoint but wait for a person"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live 2"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live 2' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge refused" "$AUTOMERGE" false
expect "summary asks for a person" "$(grep -c 'The title changed' "$WORK/summary.md")" 1
expect "main: paused while it waits" "$(ON_OF sea-point)" false
expect "main: stream URL untouched" "$(URL_OF sea-point)" "https://www.youtube.com/embed/OLDaaaaaaaa"
expect "PR: repointed and switched on" "$(REVIEW_URL_OF sea-point) $(REVIEW_ON_OF sea-point)" "https://www.youtube.com/embed/NEWaaaaaaaa true"
expect "PR: no pause marker" "$(jq -r '.cameras[0].autoPaused // "none"' "$WORK/review.json")" none
expect "both results flagged" "$DIRECT $REVIEW" "true true"

echo "Old video deleted, so no title to compare: wait for a person"
setup "[$CAM_A]"
echo '{"items":[]}' > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge refused" "$AUTOMERGE" false

echo "Candidate on a different channel: wait for a person"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live true UCsomeoneelse)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "automerge refused" "$AUTOMERGE" false

echo "Two dead cameras, one renamed: the whole PR waits"
setup "[$CAM_A,$CAM_B]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla),$(video OLDbbbbbbbb 'CBD Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}},{"id":{"videoId":"NEWbbbbbbbb"},"snippet":{"title":"CBD Live (new)"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
echo "{\"items\":[$(video NEWbbbbbbbb 'CBD Live (new)' live true UCvanilla)]}" > "$FIXTURES/video-NEWbbbbbbbb.json"
run_case
expect "two cameras changed" "$CHANGED" 2
expect "automerge refused" "$AUTOMERGE" false

echo "Replacement not embeddable: no change at all"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live false UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "nothing repointed" "$CHANGED" 0
expect "automerge not allowed" "$AUTOMERGE" false
expect "stream URL untouched" "$(URL_OF sea-point)" "https://www.youtube.com/embed/OLDaaaaaaaa"
expect "paused instead" "$(ON_OF sea-point)" false

CAM_T='{"id":"table-mountain","name":"Table Mountain","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDtttttttt","enabled":true,"channelId":"UCflooring","titleMatch":"Cape Town Live","trustChannel":true}'

echo "trustChannel, title changed: repoint and allow the merge"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Table Mountain Morning | 4 Oct 2026 | LIVE REPLAY' none true UCflooring)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Cam at Night"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam at Night' live true UCflooring)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge allowed" "$AUTOMERGE" true
expect "stream URL rewritten" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt"
expect "summary names trustChannel" "$(grep -c 'trustChannel' "$WORK/summary.md")" 1

echo "trustChannel, old video deleted: still allowed (same channel, only match)"
setup "[$CAM_T]"
echo '{"items":[]}' > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Cam at Night"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam at Night' live true UCflooring)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge allowed" "$AUTOMERGE" true

echo "trustChannel, candidate on a different channel: wait for a person"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Cam' none true UCflooring)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Cam"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam' live true UCsomeoneelse)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "automerge refused" "$AUTOMERGE" false

echo "trustChannel, two live streams match: not guessing"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Cam' none true UCflooring)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Cam"}},{"id":{"videoId":"NEWuuuuuuuu"},"snippet":{"title":"Cape Town Live Harbour"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam' live true UCflooring),$(video NEWuuuuuuuu 'Cape Town Live Harbour' live true UCflooring)]}" > "$FIXTURES/video-NEWtttttttt,NEWuuuuuuuu.json"
run_case
expect "nothing changed" "$CHANGED" 0
expect "automerge not allowed" "$AUTOMERGE" false
expect "summary says ambiguous" "$(grep -c 'ambiguous' "$WORK/summary.md")" 1

echo "trustChannel on one camera does not cover another: the whole run waits"
setup "[$CAM_T,$CAM_A]"
echo "{\"items\":[$(video OLDtttttttt 'Old title' none true UCflooring),$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Cam"}},{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live 2"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam' live true UCflooring)]}" > "$FIXTURES/video-NEWtttttttt.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live 2' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "two cameras changed" "$CHANGED" 2
expect "automerge refused" "$AUTOMERGE" false

echo "Search misses the live stream, the uploads playlist finds it"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Golden Hour | 8 Oct 2026 | LIVE REPLAY' none true UCflooring)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"NEWtttttttt"}},{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam at Night' live true UCflooring),$(video OLDtttttttt 'Golden Hour | 8 Oct 2026 | LIVE REPLAY' none true UCflooring)]}" > "$FIXTURES/video-NEWtttttttt,OLDtttttttt.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Cam at Night' live true UCflooring)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge allowed" "$AUTOMERGE" true
expect "stream URL rewritten" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt"

echo "Uploads only has yesterday's ended stream: never picked"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Cam 24/7' none true UCflooring)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"YESTERDAYyy"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video YESTERDAYyy 'Cape Town Live Cam 24/7 | 8 Oct 2026 | LIVE REPLAY' none true UCflooring)]}" > "$FIXTURES/video-YESTERDAYyy.json"
run_case
expect "nothing repointed" "$CHANGED" 0
expect "stream URL untouched" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/OLDtttttttt"
expect "summary says no live match" "$(grep -c 'No live stream on the channel matching' "$WORK/summary.md")" 1
expect "paused, so the recording is not shown" "$(ON_OF table-mountain)" false
expect "applies without review" "$DIRECT $REVIEW" "true false"

# --- 2026-10-15: the camera showed yesterday's stream ------------------------
# liveBroadcastContent can still say "live" after a stream has ended, and
# search can still list the ended stream. actualEndTime is what settles it.
T_YESTERDAY="2026-10-14T22:20:00Z"
T_TODAY="2026-10-15T08:05:00Z"

echo "Current stream says live but has ended: treated as dead and repaired"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' live true UCflooring "$T_YESTERDAY" 2026-10-15T08:00:00Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Stream 24/7"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Stream 24/7' live true UCflooring "$T_TODAY")]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge allowed" "$AUTOMERGE" true
expect "stream URL rewritten" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt"
expect "summary gives the end time" "$(grep -c 'ended at 2026-10-15T08:00:00Z' "$WORK/summary.md")" 1

echo "Current stream is titled LIVE REPLAY: treated as dead and repaired"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live | 14 Oct 2026 | LIVE REPLAY' live true UCflooring "$T_YESTERDAY")]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Stream 24/7"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Stream 24/7' live true UCflooring "$T_TODAY")]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "stream URL rewritten" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt"

echo "Search's only hit is yesterday's ended stream: skipped, uploads finds today's"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream at Night' none true UCflooring 2026-10-14T16:00:00Z "$T_YESTERDAY")]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"YESTERDAYyy"},"snippet":{"title":"Cape Town Live Stream 24/7"}}]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"NEWtttttttt"}},{"contentDetails":{"videoId":"YESTERDAYyy"}},{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video YESTERDAYyy 'Cape Town Live Stream 24/7' live true UCflooring 2026-10-14T10:00:00Z 2026-10-14T16:00:00Z),$(video NEWtttttttt 'Cape Town Live Stream 24/7' live true UCflooring "$T_TODAY")]}" > "$FIXTURES/video-YESTERDAYyy,NEWtttttttt.json"
run_case
expect "one camera changed" "$CHANGED" 1
expect "automerge allowed" "$AUTOMERGE" true
expect "today's stream chosen" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt"
expect "not reported as ambiguous" "$(grep -c 'ambiguous' "$WORK/summary.md")" 0

echo "Only live match started before the current stream: never moves backwards"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_TODAY" 2026-10-15T09:00:00Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"YESTERDAYyy"},"snippet":{"title":"Cape Town Live Stream 24/7"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video YESTERDAYyy 'Cape Town Live Stream 24/7' live true UCflooring "$T_YESTERDAY")]}" > "$FIXTURES/video-YESTERDAYyy.json"
run_case
expect "nothing changed" "$CHANGED" 0
expect "stream URL untouched" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/OLDtttttttt"
expect "summary says why" "$(grep -c 'started before the current stream' "$WORK/summary.md")" 1

echo "Only live match is a LIVE REPLAY broadcast: never picked"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_YESTERDAY" 2026-10-15T08:00:00Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"REPLAYrrrrr"},"snippet":{"title":"Cape Town Live | 14 Oct 2026 | LIVE REPLAY"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video REPLAYrrrrr 'Cape Town Live | 14 Oct 2026 | LIVE REPLAY' live true UCflooring "$T_TODAY")]}" > "$FIXTURES/video-REPLAYrrrrr.json"
run_case
expect "nothing changed" "$CHANGED" 0
expect "summary says replay" "$(grep -c 'replay)' "$WORK/summary.md")" 1

echo "Search and uploads both fail: retry later, change nothing"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Cam' none true UCflooring)]}" > "$FIXTURES/videos.json"
echo '' > "$FIXTURES/search.json"
run_case
expect "nothing repointed" "$CHANGED" 0
expect "summary says the lookups failed" "$(grep -c 'lookups failed' "$WORK/summary.md")" 1
expect "paused anyway: its own stream is known to have ended" "$(ON_OF table-mountain)" false

echo "All cameras healthy: nothing to do"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' live true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
run_case
expect "nothing changed" "$CHANGED" 0
expect "automerge not allowed" "$AUTOMERGE" false
expect "no direct change, no PR" "$DIRECT $REVIEW" "false false"
expect "no review file left behind" "$([ -e "$WORK/review.json" ] && echo yes || echo no)" no
expect "updated date untouched" "$(jq -r .updated "$WORK/cameras.json")" 2026-09-09

# --- 2026-12-02: the operator went offline for a day -------------------------
# 7LoDwzs3Gz0 ended at 14:33 UTC on 1 December and the channel had no live or
# upcoming stream for the next 19 hours. The camera stayed on, so visitors saw
# the recording, dated the day before.
T_DEC1="2026-12-01T11:59:07Z"

echo "Channel offline, nothing to switch to: paused with a note"
setup "[$CAM_T]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
run_case
expect "switched off" "$(ON_OF table-mountain)" false
expect "marked as paused" "$([ -n "$(PAUSED_OF table-mountain)" ] && echo yes)" yes
expect "note for visitors" "$(NOTE_OF table-mountain | grep -c 'comes back by itself')" 1
expect "stream URL kept" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/OLDtttttttt"
expect "summary gives the footage date" "$(grep -c "recording starts at $T_DEC1" "$WORK/summary.md")" 1
expect "summary says paused" "$(grep -c 'Paused' "$WORK/summary.md")" 1
expect "updated date set" "$(jq -r .updated "$WORK/cameras.json")" "$(date -u +%Y-%m-%d)"

CAM_T_PAUSED='{"id":"table-mountain","name":"Table Mountain","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDtttttttt","enabled":false,"autoPaused":"2026-12-01T21:36:00Z","note":"The stream has ended. This camera comes back by itself when the next one goes live.","channelId":"UCflooring","titleMatch":"Cape Town Live","trustChannel":true}'

echo "Paused, still nothing live: stays paused, first pause time kept, no commit"
setup "[$CAM_T_PAUSED]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
run_case
expect "still off" "$(ON_OF table-mountain)" false
expect "pause time kept" "$(PAUSED_OF table-mountain)" 2026-12-01T21:36:00Z
expect "nothing to commit" "$DIRECT $REVIEW" "false false"
expect "summary says still paused" "$(grep -c 'Still paused' "$WORK/summary.md")" 1

echo "Paused, channel live again (trustChannel): switched back on straight away"
setup "[$CAM_T_PAUSED]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"NEWtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Stream at Night' live true UCflooring 2026-12-02T10:00:00Z)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "repointed" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt"
expect "switched on" "$(ON_OF table-mountain)" true
expect "pause marker and note removed" "$(PAUSED_OF table-mountain)$(NOTE_OF table-mountain)" ""
expect "applies without review" "$DIRECT $REVIEW $AUTOMERGE" "true false true"
expect "summary gives the new stream's start" "$(grep -c 'live since 2026-12-02T10:00:00Z' "$WORK/summary.md")" 1

echo "Paused, renamed stream on a camera without trustChannel: stays paused, the PR switches it on"
setup "[$(echo "$CAM_T_PAUSED" | jq -c 'del(.trustChannel)')]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"NEWtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live, new name' live true UCflooring 2026-12-02T10:00:00Z)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "main: still paused" "$(ON_OF table-mountain) $(PAUSED_OF table-mountain)" "false 2026-12-01T21:36:00Z"
expect "PR: repointed and on" "$(REVIEW_URL_OF table-mountain) $(REVIEW_ON_OF table-mountain)" "https://www.youtube.com/embed/NEWtttttttt true"
expect "only a PR" "$DIRECT $REVIEW" "false true"

echo "Paused, its own video live again: switched back on"
setup "[$CAM_T_PAUSED]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' live true UCflooring "$T_DEC1")]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
run_case
expect "switched on" "$(ON_OF table-mountain)" true
expect "same stream" "$(URL_OF table-mountain)" "https://www.youtube.com/embed/OLDtttttttt"
expect "applies without review" "$DIRECT $REVIEW" "true false"

echo "Switched off by a person (no autoPaused): never touched"
setup "[$(echo "$CAM_T" | jq -c '.enabled = false | .note = "Embedding off"')]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' live true UCflooring "$T_DEC1")]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
run_case
expect "still off" "$(ON_OF table-mountain)" false
expect "note kept" "$(NOTE_OF table-mountain)" "Embedding off"
expect "nothing to commit" "$DIRECT $REVIEW" "false false"

echo "Live but embedding turned off, no replacement: not paused (needs a person)"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' live false UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
run_case
expect "still on" "$(ON_OF sea-point)" true
expect "nothing to commit" "$DIRECT $REVIEW" "false false"

echo "A note on a camera that was not auto-paused survives a repoint"
setup "[$(echo "$CAM_A" | jq -c '.note = "Owner note"')]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "note kept" "$(NOTE_OF sea-point)" "Owner note"

# --- Review findings, 2026-12-02 ----------------------------------------------

echo "A video ID starting with a dash (Signal Hill's does) is still repaired"
setup "[$(echo "$CAM_A" | jq -c '.streamUrl = "https://www.youtube.com/embed/-Qi7IXhSScA"')]"
echo "{\"items\":[$(video -Qi7IXhSScA 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "repointed" "$(URL_OF sea-point)" "https://www.youtube.com/embed/NEWaaaaaaaa"

echo "The review PR applies on top of main as committed: only the repoint differs"
setup "[$CAM_A]"
echo "{\"items\":[$(video OLDaaaaaaaa 'Sea Point Live' none true UCvanilla)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWaaaaaaaa"},"snippet":{"title":"Sea Point Live 2"}}]}' > "$FIXTURES/search.json"
echo "{\"items\":[$(video NEWaaaaaaaa 'Sea Point Live 2' live true UCvanilla)]}" > "$FIXTURES/video-NEWaaaaaaaa.json"
run_case
expect "review list" "$(cat "$WORK/review.tsv")" "$(printf 'sea-point\tNEWaaaaaaaa')"
expect "PR differs from main only in that camera's url, enabled, autoPaused and note" \
  "$(diff <(jq -S '.cameras[0] | del(.streamUrl, .enabled, .autoPaused, .note)' "$WORK/cameras.json") <(jq -S '.cameras[0] | del(.streamUrl, .enabled, .autoPaused, .note)' "$WORK/review.json") && echo same)" same

echo "Paused cameras are searched on the twice-daily schedule"
setup "[$CAM_T_PAUSED]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Stream 24/7"}}]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Stream 24/7' live true UCflooring 2026-12-02T10:00:00Z)]}" > "$FIXTURES/video-NEWtttttttt.json"
SEARCH_PAUSED=true run_case
expect "restored" "$(ON_OF table-mountain)" true

echo "Paused cameras skip search (100 quota units), so search alone cannot restore one"
setup "[$CAM_T_PAUSED]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[{"id":{"videoId":"NEWtttttttt"},"snippet":{"title":"Cape Town Live Stream 24/7"}}]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Stream 24/7' live true UCflooring 2026-12-02T10:00:00Z)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "still paused" "$(ON_OF table-mountain)" false

echo "Switched back on by a person with the pause marker left behind, then dies: paused again"
setup "[$(echo "$CAM_T_PAUSED" | jq -c '.enabled = true')]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
run_case
expect "switched off" "$(ON_OF table-mountain)" false
expect "new pause time" "$([ "$(PAUSED_OF table-mountain)" != 2026-12-01T21:36:00Z ] && echo yes)" yes
expect "committed" "$DIRECT" true

echo "A person's note survives a pause and the restore"
setup "[$(echo "$CAM_T" | jq -c '.note = "Owner note"')]"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"OLDtttttttt"}}]}' > "$FIXTURES/playlist.json"
run_case
expect "paused, note kept" "$(ON_OF table-mountain) $(NOTE_OF table-mountain)" "false Owner note"
PAUSED_WITH_NOTE=$(jq -c '.cameras' "$WORK/cameras.json")
setup "$PAUSED_WITH_NOTE"
echo "{\"items\":[$(video OLDtttttttt 'Cape Town Live Stream 24/7' none true UCflooring "$T_DEC1" 2026-12-01T14:33:24Z)]}" > "$FIXTURES/videos.json"
echo '{"items":[]}' > "$FIXTURES/search.json"
echo '{"items":[{"contentDetails":{"videoId":"NEWtttttttt"}}]}' > "$FIXTURES/playlist.json"
echo "{\"items\":[$(video NEWtttttttt 'Cape Town Live Stream at Night' live true UCflooring 2026-12-02T10:00:00Z)]}" > "$FIXTURES/video-NEWtttttttt.json"
run_case
expect "restored, note kept" "$(ON_OF table-mountain) $(NOTE_OF table-mountain)" "true Owner note"
if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES check(s) failed"
  exit 1
fi
echo "All auto-repoint checks passed"
