#!/usr/bin/env bash
# Documents, end to end: krisis as built (`lake build`) on loopback, an agent pushing a ticket
# with a wallet link and a PDF the way DESIGN.md shows it, and the owner finding it upcoming.
# Prints one line per step and exits 1 if a step did not go as it should.
set -u
here=$(cd "$(dirname "$0")" && pwd)
bin="$here/../.lake/build/bin/krisis"
dir=$(mktemp -d)
K=http://127.0.0.1:18099
failed=0
trap 'kill "$pid" 2>/dev/null; rm -rf "$dir"' EXIT

hash() { printf %s "$1" | sha256sum | cut -d' ' -f1; }
cat > "$dir/c.json" <<JSON
{"port": 18099, "dbPath": "$dir/k.db", "staticDir": "$here/../static",
 "ownerTokenHash": "$(hash owner-token)",
 "askers": [{"name": "travel", "tokenHash": "$(hash travel-token)"},
            {"name": "mail", "tokenHash": "$(hash mail-token)"}]}
JSON
"$bin" serve --config "$dir/c.json" 2> "$dir/log" &
pid=$!
sleep 1.5

expect() {  # $1: step, $2: wanted, $3: got
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: wanted $2, got $3"; failed=1; fi
}
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
printf '%%PDF-1.4\n%% a ticket\n' > "$dir/ticket.pdf"
TOKEN=travel-token

# As in DESIGN.md.
starts=$(( $(date +%s) + 3 * 3600 ))
expect "the agent pushes a ticket" 200 "$(code -X PUT "$K/api/documents/db-ice597-2026-12-21" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d @- <<JSON
{"kind": "ticket", "title": "ICE 597 Bonn → München", "starts": $starts,
 "ends": $(( starts + 4 * 3600 )), "place": "Bonn Hbf, platform 2",
 "note": "Coach 7, seat 45. Booking code Q7XK2P.", "origin": "mail:<4711@bahn.de>",
 "links": [{"kind": "wallet", "url": "https://pay.google.com/gp/v/save/eyJhbGciOiJSUzI1NiJ9"}],
 "remind": [3600]}
JSON
)"
expect "and its PDF" 200 "$(code -X PUT "$K/api/documents/db-ice597-2026-12-21/files/ticket.pdf" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/pdf' \
  --data-binary @"$dir/ticket.pdf")"
expect "HTML called a PDF" 400 "$(code -X PUT "$K/api/documents/db-ice597-2026-12-21/files/x.pdf" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/pdf' --data-binary '<html>')"
head -c $(( 10 * 1024 * 1024 + 1 )) /dev/zero > "$dir/big"
expect "a file too large" 413 "$(code -X PUT "$K/api/documents/db-ice597-2026-12-21/files/big.pdf" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/pdf' --data-binary @"$dir/big")"

up=$(curl -s -H 'Authorization: Bearer owner-token' "$K/api/upcoming")
expect "the owner sees it upcoming" 'ICE 597 Bonn → München' \
  "$(printf %s "$up" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["upcoming"][0]["title"])')"
expect "with the wallet link" 'https://pay.google.com/gp/v/save/eyJhbGciOiJSUzI1NiJ9' \
  "$(printf %s "$up" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["upcoming"][0]["links"][0]["url"])')"
file=$(printf %s "$up" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["upcoming"][0]["files"][0]["url"])')
curl -s -D "$dir/h" -o "$dir/got.pdf" -H 'Authorization: Bearer owner-token' "$K$file"
expect "and opens the PDF" "" "$(cmp "$dir/ticket.pdf" "$dir/got.pdf" 2>&1)"
expect "as a PDF" 1 "$(grep -ci '^content-type: application/pdf' "$dir/h")"

expect "served with nosniff" 1 "$(grep -ci '^x-content-type-options: nosniff' "$dir/h")"
expect "framed by the page alone" 1 "$(grep -ci "^content-security-policy: frame-ancestors 'self'" "$dir/h")"

# A scan code, titled, and a reusable file shown beside it.
printf '\x89PNG\r\n\x1a\n a code' > "$dir/code.png"
expect "a scan code, titled" 200 "$(code -X PUT \
  "$K/api/documents/db-ice597-2026-12-21/files/ticket.png?title=Fahrkarte%20f%C3%BCr%20Bonn&kind=code" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: image/png' --data-binary @"$dir/code.png")"
expect "a reusable BahnCard" 200 "$(code -X PUT \
  "$K/api/files/bahncard?title=BahnCard&kind=code&expires=$(( starts + 86400 ))" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: image/png' --data-binary @"$dir/code.png")"
expect "shown on the ticket" 200 "$(code -X PUT "$K/api/documents/db-ice597-2026-12-21/files/bahncard" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{"reusable": "bahncard"}')"
up=$(curl -s -H 'Authorization: Bearer owner-token' "$K/api/upcoming")
expect "the files in order, titled" 'PDF|Fahrkarte für Bonn:code|BahnCard:code' \
  "$(printf %s "$up" | python3 -I -c 'import json,sys; print("|".join((f["title"] or "PDF") + (":code" if f["kind"] == "code" else "") for f in json.load(sys.stdin)["upcoming"][0]["files"]))')"
curl -s -D "$dir/h" -o /dev/null -H 'Authorization: Bearer owner-token' "$K${file%/*}/bahncard"
expect "the code sandboxed" 1 "$(grep -ci "^content-security-policy: sandbox; default-src 'none'" "$dir/h")"
printf '<p>Your booking</p>' > "$dir/mail.html"
expect "a mail" 200 "$(code -X PUT "$K/api/documents/db-ice597-2026-12-21/files/mail.html" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: text/html' --data-binary @"$dir/mail.html")"
curl -s -D "$dir/h" -o /dev/null -H 'Authorization: Bearer owner-token' "$K${file%/*}/mail.html"
expect "as UTF-8 HTML" 1 "$(grep -ci '^content-type: text/html; charset=utf-8' "$dir/h")"
expect "a PDF named an image" 400 "$(code -X PUT "$K/api/files/x" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: image/png' --data-binary @"$dir/ticket.pdf")"
expect "another agent cannot show the BahnCard" 404 "$(code -X PUT \
  "$K/api/documents/db-ice597-2026-12-21/files/bc" -H 'Authorization: Bearer mail-token' \
  -H 'Content-Type: application/json' -d '{"reusable": "bahncard"}')"
expect "its agent deletes it" 200 "$(code -X DELETE -H "Authorization: Bearer $TOKEN" "$K/api/files/bahncard")"
expect "and it is gone from the ticket" 404 "$(code -H 'Authorization: Bearer owner-token' \
  "$K${file%/*}/bahncard")"

expect "another agent cannot read it" 404 "$(code -H 'Authorization: Bearer mail-token' \
  "$K/api/documents/db-ice597-2026-12-21")"
expect "nor open the file" 403 "$(code -H 'Authorization: Bearer mail-token' "$K$file")"
expect "nor withdraw it" 404 "$(code -X DELETE -H 'Authorization: Bearer mail-token' \
  "$K/api/documents/db-ice597-2026-12-21")"
expect "its agent withdraws it" 200 "$(code -X DELETE -H "Authorization: Bearer $TOKEN" \
  "$K/api/documents/db-ice597-2026-12-21")"
expect "and it is gone" '[]' "$(curl -s -H 'Authorization: Bearer owner-token' "$K/api/upcoming" |
  python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["upcoming"]))')"

exit "$failed"
