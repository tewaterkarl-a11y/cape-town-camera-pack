#!/usr/bin/env bash
# Tests for scripts/check.sh, with the site and the YouTube Data API faked.
# Run locally or in CI: bash scripts/test-check.sh (needs jq).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAILURES=0

expect() { # description actual expected
  if [ "$2" = "$3" ]; then
    echo "  ok   $1"
  else
    echo "  FAIL $1: expected '$3', got '$2'"
    FAILURES=$((FAILURES + 1))
  fi
}

# setup <cameras JSON array> <videos API response>
setup() {
  WORK=$(mktemp -d)
  mkdir -p "$WORK/bin"
  printf '{"version":"1.9","updated":"2026-12-01","cameras":%s}\n' "$1" > "$WORK/cameras.json"
  printf '%s\n' "$2" > "$WORK/videos.json"
  # The site answers with the app, the apex redirects to www, the API answers
  # from videos.json.
  cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *googleapis.com*) cat "$WORK/videos.json" ;;
  https://capetownwindow.com) printf 'https://www.capetownwindow.com/' ;;
  https://www.capetownwindow.com) echo '<title>Cape Town Window</title>' ;;
  *) exit 22 ;;
esac
EOF
  chmod +x "$WORK/bin/curl"
}

run_check() {
  (cd "$WORK" && WORK="$WORK" PATH="$WORK/bin:$PATH" YT_API_KEY=test REPORT_FILE="$WORK/report.txt" \
    bash "$ROOT/scripts/check.sh" 2> "$WORK/log.txt")
}

CAM='{"id":"table-mountain","name":"Table Mountain","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDtttttttt","enabled":true}'
PAUSED='{"id":"cbd","name":"CBD","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDbbbbbbbb","enabled":false,"autoPaused":"2026-12-01T21:36:00Z"}'
OFF='{"id":"clifton","name":"Clifton","type":"youtube","streamUrl":"https://www.youtube.com/embed/OLDcccccccc","enabled":false}'

echo "Every camera live: nothing to report, start time logged"
setup "[$CAM]" '{"items":[{"id":"OLDtttttttt","snippet":{"title":"Cape Town Live","liveBroadcastContent":"live"},"status":{"embeddable":true},"liveStreamingDetails":{"actualStartTime":"2026-12-02T00:28:54Z"}}]}'
run_check
expect "empty report" "$(wc -l < "$WORK/report.txt")" 0
expect "log gives the stream's start" "$(grep -c 'started 2026-12-02T00:28:54Z' "$WORK/log.txt")" 1

echo "Stream ended: reported with the date visitors see"
setup "[$CAM]" '{"items":[{"id":"OLDtttttttt","snippet":{"title":"Cape Town Live","liveBroadcastContent":"none"},"status":{"embeddable":true},"liveStreamingDetails":{"actualStartTime":"2026-12-01T11:59:07Z","actualEndTime":"2026-12-01T14:33:24Z"}}]}'
run_check
expect "one problem" "$(wc -l < "$WORK/report.txt")" 1
expect "says the recording's date" "$(grep -c 'CAMERA NOT LIVE.*recording from 2026-12-01T11:59:07Z' "$WORK/report.txt")" 1

echo "Says live but has an end time: reported with the date visitors see"
setup "[$CAM]" '{"items":[{"id":"OLDtttttttt","snippet":{"title":"Cape Town Live","liveBroadcastContent":"live"},"status":{"embeddable":true},"liveStreamingDetails":{"actualStartTime":"2026-12-01T11:59:07Z","actualEndTime":"2026-12-01T14:33:24Z"}}]}'
run_check
expect "says the recording's date" "$(grep -c 'ended at 2026-12-01T14:33:24Z; visitors see its recording from 2026-12-01T11:59:07Z' "$WORK/report.txt")" 1

echo "A paused camera is reported; one switched off by a person is not"
setup "[$CAM,$PAUSED,$OFF]" '{"items":[{"id":"OLDtttttttt","snippet":{"title":"Cape Town Live","liveBroadcastContent":"live"},"status":{"embeddable":true},"liveStreamingDetails":{"actualStartTime":"2026-12-02T00:28:54Z"}}]}'
run_check
expect "one problem" "$(wc -l < "$WORK/report.txt")" 1
expect "paused line, so the monitor keeps trying" "$(grep -c '^CAMERA PAUSED: CBD (cbd).*since 2026-12-01T21:36:00Z' "$WORK/report.txt")" 1

if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES check(s) failed"
  exit 1
fi
echo "All check.sh checks passed"
