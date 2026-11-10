#!/bin/sh
# journey.sh — the Stage 5A run gate: drive the real user journey on
# each corpus app through jizz --serve. One line per app; nonzero exit
# if any step fails.
#
# Usage: tools/jizz/journey.sh [zom-jizz-binary]   (default: zig-out/bin)
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
JIZZ="${1:-$ROOT/zig-out/bin/zom-jizz}"
EXAMPLES="${JADE_EXAMPLES:-$HOME/repos/JADE-Orb-Examples}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"; pkill -f "zom-jizz.*--serve" 2>/dev/null' EXIT

PORT=8500
PASS=0
FAIL=0

step() { # step <name> <expected-substr> <actual>
    case "$3" in
        *"$2"*) echo "  ok: $1"; return 0 ;;
        *) echo "  FAIL: $1 (wanted '$2' in '$3')" >&2; return 1 ;;
    esac
}

# serve <name> <dir> <scm...> — starts the server on $PORT.
serve() {
    _name=$1
    _dir=$2
    shift 2
    PORT=$((PORT + 1))
    "$JIZZ" "$@" --db "$TMP/$_name.db" --serve "$_dir" --port "$PORT" > "$TMP/$_name.log" 2>&1 &
    sleep 2
}

# ---------------------------------------------------------------- AnyList
journey_anylist() {
    rm -f "$TMP/anylist.db"*
    serve anylist "$EXAMPLES/AnyList" "$EXAMPLES/AnyList/AnyListSchema.scm"
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/al.jar" "localhost:$PORT/" > "$TMP/r1"
    step "home 200" "200" "$(cat "$TMP/r1")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/al.jar" -c "$TMP/al.jar" \
        -X POST "localhost:$PORT/register/submit" \
        --data "username=journey&password=pass123&passwordRepeat=pass123" > "$TMP/r2"
    step "register 302" "302" "$(cat "$TMP/r2")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/al.jar" -c "$TMP/al.jar" \
        -X POST "localhost:$PORT/login/submit" \
        --data "username=journey&password=pass123" > "$TMP/r3"
    step "login 302" "302" "$(cat "$TMP/r3")" || return 1
    grep -q orbsid "$TMP/al.jar" && echo "  ok: session cookie" || { echo "  FAIL: no cookie" >&2; return 1; }
}

# ---------------------------------------------------------------- Dealer
journey_dealer() {
    rm -f "$TMP/dealer.db"*
    serve dealer "$EXAMPLES/DealerApp" "$EXAMPLES/DealerApp/DealerSchema.scm"
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/dA.jar" "localhost:$PORT/" > "$TMP/r1"
    step "seat A 200" "200" "$(cat "$TMP/r1")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/dB.jar" "localhost:$PORT/" > "$TMP/r2"
    step "seat B 200" "200" "$(cat "$TMP/r2")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/dA.jar" -X POST "localhost:$PORT/startgame" > "$TMP/r3"
    step "startgame 204" "204" "$(cat "$TMP/r3")" || return 1
    curl -s -m 30 -o "$TMP/felt.html" -w "%{http_code}" -b "$TMP/dA.jar" "localhost:$PORT/" > "$TMP/r4"
    step "felt 200" "200" "$(cat "$TMP/r4")" || return 1
    step "blinds posted (pot 300)" "Pot: 300" "$(grep -ao 'Pot: [0-9]*' "$TMP/felt.html" | head -1)" || return 1
    if grep -aq "jizz expr failed\|include missing\|template failed" "$TMP/felt.html"; then
        echo "  FAIL: felt page has failed regions" >&2; return 1
    fi
    echo "  ok: felt renders clean"
}

# ---------------------------------------------------------------- JVSummit
journey_jvsummit() {
    rm -f "$TMP/jv.db"*
    "$JIZZ" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm" --db "$TMP/jv.db" \
        --exec 'call JadeScript.populateData; commit' > "$TMP/seed.log" 2>&1
    grep -q "All data loaded" "$TMP/seed.log" || { echo "  FAIL: seed did not complete" >&2; return 1; }
    "$JIZZ" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm" --db "$TMP/jv.db" \
        --exec 'certify' > "$TMP/cert.log" 2>&1
    grep -q "certified" "$TMP/cert.log" || { echo "  FAIL: certifier" >&2; return 1; }
    serve jv "$EXAMPLES/JVSummitApp" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm"
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/jv.jar" "localhost:$PORT/" > "$TMP/r1"
    step "login page 200" "200" "$(cat "$TMP/r1")" || return 1
    curl -s -m 30 -o "$TMP/w.html" -w "%{http_code}" -b "$TMP/jv.jar" -c "$TMP/jv.jar" \
        -X POST "localhost:$PORT/welcome" --data "code=marty%40example.com" > "$TMP/r2"
    step "welcome 200" "200" "$(cat "$TMP/r2")" || return 1
    step "greets Marty" "Marty McFly" "$(grep -ao 'Marty McFly' "$TMP/w.html" | head -1)" || return 1
    curl -s -m 30 -o "$TMP/ag.html" -w "%{http_code}" -b "$TMP/jv.jar" "localhost:$PORT/agenda" > "$TMP/r3"
    step "agenda 200" "200" "$(cat "$TMP/r3")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/jv.jar" \
        -X POST "localhost:$PORT/chatsend" --data "roomid=2&message=Hello%20from%20the%20journey" > "$TMP/r4"
    step "chatsend 204" "204" "$(cat "$TMP/r4")" || return 1
    curl -s -m 30 -o "$TMP/chat.html" -w "%{http_code}" -b "$TMP/jv.jar" "localhost:$PORT/chat" > "$TMP/r5"
    step "chat 200" "200" "$(cat "$TMP/r5")" || return 1
    step "chat messages render" "Welcome to the Jade Velocity Summit" "$(grep -ao 'Welcome to the Jade Velocity Summit 2025!' "$TMP/chat.html" | head -1)" || return 1
    step "posted message renders" "Hello from the journey" "$(grep -ao 'Hello from the journey' "$TMP/chat.html" | head -1)" || return 1
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.5
    "$JIZZ" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm" --db "$TMP/jv.db" \
        --exec 'list ChatMessage' > "$TMP/msg.log" 2>&1
    step "message persisted" "Hello from the journey" "$(grep -ao 'Hello from the journey' "$TMP/msg.log" | head -1)" || return 1
}

# -------------------------------------------------------------- JadeStudio
journey_jadestudio() {
    rm -f "$TMP/st.db"*
    "$JIZZ" "$EXAMPLES/JadeStudio/Schemas/JadeStudioOrbSchema.scm" \
        "$EXAMPLES/JadeStudio/Schemas/JadeStudioModelSchema.scm" \
        --db "$TMP/st.db" \
        --exec 'create User email=luke@example.com firstName=Luke lastName=Local; call User.onCreate last; commit' > /dev/null 2>&1
    serve st "$EXAMPLES/JadeStudio/root" \
        "$EXAMPLES/JadeStudio/Schemas/JadeStudioOrbSchema.scm" \
        "$EXAMPLES/JadeStudio/Schemas/JadeStudioModelSchema.scm"
    curl -s -m 30 -o /dev/null -w "%{http_code}" "localhost:$PORT/" > "$TMP/r1"
    step "home 200" "200" "$(cat "$TMP/r1")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/st.jar" \
        -X POST "localhost:$PORT/login-submit" --data "raw_email=luke%40example.com" > "$TMP/r2"
    step "login 302" "302" "$(cat "$TMP/r2")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/st.jar" \
        -X POST "localhost:$PORT/album-submit" \
        --data "album_name=Holiday%202026&description=Trip%20pics" > "$TMP/r3"
    step "album-submit" "20" "$(cat "$TMP/r3")" || return 1
    curl -s -m 30 -o "$TMP/albums.html" -w "%{http_code}" -b "$TMP/st.jar" "localhost:$PORT/albums" > "$TMP/r4"
    step "albums page 200" "200" "$(cat "$TMP/r4")" || return 1
    step "album listed" "Holiday 2026" "$(grep -ao 'Holiday 2026' "$TMP/albums.html" | head -1)" || return 1
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.5
    # DURABLE session: restart the server, the cookie still works.
    serve st "$EXAMPLES/JadeStudio/root" \
        "$EXAMPLES/JadeStudio/Schemas/JadeStudioOrbSchema.scm" \
        "$EXAMPLES/JadeStudio/Schemas/JadeStudioModelSchema.scm"
    curl -s -m 30 -o "$TMP/albums2.html" -w "%{http_code}" -b "$TMP/st.jar" "localhost:$PORT/albums" > "$TMP/r5"
    step "session survives restart (200, not redirect)" "200" "$(cat "$TMP/r5")" || return 1
    step "album listed after restart" "Holiday 2026" "$(grep -ao 'Holiday 2026' "$TMP/albums2.html" | head -1)" || return 1
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.5
    "$JIZZ" "$EXAMPLES/JadeStudio/Schemas/JadeStudioOrbSchema.scm" \
        "$EXAMPLES/JadeStudio/Schemas/JadeStudioModelSchema.scm" \
        --db "$TMP/st.db" --exec 'list Album; certify' > "$TMP/alb.log" 2>&1
    step "album persisted" "Holiday 2026" "$(grep -ao 'Holiday 2026' "$TMP/alb.log" | head -1)" || return 1
    step "certifier green" "certified" "$(grep -ao 'certified: .*' "$TMP/alb.log" | head -1)" || return 1
}

for app in anylist dealer jvsummit jadestudio; do
    echo "== $app"
    if "journey_$app"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); fi
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.3
done

echo
echo "journey gate: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
