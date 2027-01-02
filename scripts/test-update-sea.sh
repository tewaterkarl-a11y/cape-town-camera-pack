#!/usr/bin/env bash
# Tests for scripts/update-sea.sh, with the network faked.
# Pins: a good answer writes the file; a tiny change or a fresh file makes no
# commit; a bad answer keeps the old file and fails only once it is over 24
# hours old (when the site stops showing it).
# Run locally or in CI: bash scripts/test-update-sea.sh (needs jq).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAILURES=0
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# Fake curl: answers from $WORK/answer.json, or fails when it is missing.
cat > "$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
[ -f "$WORK/answer.json" ] && cat "$WORK/answer.json" || exit 22
FAKE
chmod +x "$WORK/bin/curl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/sleep"
export WORK

# 2027-01-02 08:00 SAST
NOW_BASE=$(date -d "2027-01-02T08:00:00+02:00" +%s)

answer() { # atlantic falsebay
  printf '[{"current":{"sea_surface_temperature":%s}},{"current":{"sea_surface_temperature":%s}}]' "$1" "$2" > "$WORK/answer.json"
}
existing() { # atlantic falsebay updated
  printf '{"version":1,"updated":"%s","atlanticC":%s,"falseBayC":%s}' "$3" "$1" "$2" > "$WORK/sea.json"
}
run() { # hours_after_base
  out=$(PATH="$WORK/bin:$PATH" SEA_FILE="$WORK/sea.json" NOW=$((NOW_BASE + ${1:-0} * 3600)) \
    bash "$ROOT/scripts/update-sea.sh" 2>&1); code=$?
}
expect() { # description condition...
  local what="$1"; shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; echo "$out" | sed 's/^/     /'; FAILURES=$((FAILURES + 1)); fi
}
has() { echo "$out" | grep -q -- "$1"; }
file_is() { [ "$(jq -c '[.atlanticC, .falseBayC]' "$WORK/sea.json")" = "$1" ]; }

rm -f "$WORK/sea.json"; answer 14.2 19.1; run
expect "first run writes both values" file_is "[14.2,19.1]"
expect "first run reports a change" has "changed=true"
expect "updated is in SAST" grep -q '"updated": "2027-01-02T08:00:00+02:00"' "$WORK/sea.json"

answer 14.25 19.05; run 2
expect "a change under 0.1 makes no commit" has "changed=false"
expect "a change under 0.1 keeps the file" file_is "[14.2,19.1]"

answer 14.25 19.05; run 13
expect "a 12-hour-old file is refreshed even without change" has "changed=true"

existing 14.2 19.1 "2027-01-02T08:00:00+02:00"; answer 12.9 19.1; run 2
expect "a real change is written" file_is "[12.9,19.1]"

existing 14.2 19.1 "2027-01-02T08:00:00+02:00"; rm -f "$WORK/answer.json"; run 3
expect "no answer with a fresh file passes" test "$code" -eq 0
expect "no answer keeps the old file" file_is "[14.2,19.1]"

run 25
expect "no answer with a 25-hour-old file fails" test "$code" -ne 0

existing 14.2 19.1 "2027-01-02T08:00:00+02:00"; answer null 19.1; run 1
expect "a missing value keeps the old file" file_is "[14.2,19.1]"
answer 48 19.1; run 1
expect "an implausible value keeps the old file" file_is "[14.2,19.1]"
printf '{"error":true,"reason":"x"}' > "$WORK/answer.json"; run 1
expect "an error answer keeps the old file" file_is "[14.2,19.1]"

rm -f "$WORK/sea.json"; printf 'oops' > "$WORK/answer.json"; run
expect "a bad answer with no file fails" test "$code" -ne 0

echo
if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES test(s) failed"; exit 1; fi
echo "All update-sea tests passed"
