#!/usr/bin/env bash
# Updates sea.json with today's sea temperature on each side of the peninsula,
# for the Cape Town Window homepage.
#
# Source: the Open-Meteo marine model (CC BY 4.0, credited on the site). The
# owner chose this over satellite data on 2027-01-02 as a model estimate, not
# a thermometer reading: it can read warm at Clifton when the south-easter
# brings up cold water. One point just offshore on each side; cell_selection=sea
# stops a point from landing on a land cell.
#
# The file holds numbers only. Every label lives in the site's code, so nothing
# the pack writes is ever shown as text.
#
# Writes only when a value moves by 0.1°C or more, or the file is 12 hours old,
# to keep commits down. Prints changed=true or changed=false on stdout.
#
# A failed or implausible fetch leaves the old file alone. It only fails the
# run (and so emails the owner) once the file is more than 24 hours old,
# because that is when the site stops showing it. A one-off blip stays quiet.
# Run: bash scripts/update-sea.sh (needs curl and jq). NOW (epoch seconds)
# and SEA_FILE can be set for tests.
set -u

SEA_FILE="${SEA_FILE:-sea.json}"
NOW="${NOW:-$(date +%s)}"
# Atlantic: off Clifton. False Bay: off Muizenberg (Surfer's Corner).
LATS="-33.9420,-34.1150"
LNGS="18.3650,18.4750"
API="https://marine-api.open-meteo.com/v1/marine?latitude=${LATS}&longitude=${LNGS}&current=sea_surface_temperature&cell_selection=sea&timezone=Africa%2FJohannesburg"

file_age_hours() {
  local updated epoch
  updated=$(jq -r '.updated // empty' "$SEA_FILE" 2>/dev/null) || return 1
  [ -n "$updated" ] || return 1
  epoch=$(date -d "$updated" +%s 2>/dev/null) || return 1
  echo $(( (NOW - epoch) / 3600 ))
}

give_up() {
  echo "$1" >&2
  local age
  if age=$(file_age_hours) && [ "$age" -lt 24 ]; then
    echo "Keeping the current sea.json (${age} hours old); the site still shows it."
    echo "changed=false"
    exit 0
  fi
  echo "::error::sea.json is more than 24 hours old or missing, so the homepage shows no sea temperature. $1"
  exit 1
}

resp=$(curl -fsS --max-time 20 "$API" 2>/dev/null) \
  || { sleep 30; resp=$(curl -fsS --max-time 20 "$API" 2>/dev/null); } \
  || give_up "Open-Meteo did not answer (tried twice)."

# Several locations come back as an array, in the order asked for.
values=$(echo "$resp" | jq -r '
  if type == "array" and length == 2 then
    [.[].current.sea_surface_temperature]
    | if all(type == "number" and . >= -2 and . <= 35) then "\(.[0]) \(.[1])" else empty end
  else empty end' 2>/dev/null)
[ -n "$values" ] || give_up "Open-Meteo's answer had no plausible sea temperature for both sides."
read -r atlantic falsebay <<< "$values"

if age=$(file_age_hours) && [ "$age" -lt 12 ] \
  && jq -e --argjson a "$atlantic" --argjson f "$falsebay" \
       '((.atlanticC - $a) | fabs) < 0.1 and ((.falseBayC - $f) | fabs) < 0.1' "$SEA_FILE" >/dev/null 2>&1; then
  echo "No change: Atlantic ${atlantic}°C, False Bay ${falsebay}°C."
  echo "changed=false"
  exit 0
fi

updated=$(TZ=Africa/Johannesburg date -d "@$NOW" +%Y-%m-%dT%H:%M:%S%:z)
jq -n --arg u "$updated" --argjson a "$atlantic" --argjson f "$falsebay" \
  '{version: 1, updated: $u, atlanticC: $a, falseBayC: $f}' > "$SEA_FILE.tmp" \
  && mv "$SEA_FILE.tmp" "$SEA_FILE"
echo "Updated: Atlantic ${atlantic}°C, False Bay ${falsebay}°C."
echo "changed=true"
