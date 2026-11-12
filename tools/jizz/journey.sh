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
    # VC get() dispatch: a logged-in request runs the class's get()
    # body — username binds from the session onto the session's own
    # durable VC row. Template discovery finds the app-named export
    # layout (AnyList/AnyList/) — the logged-in home renders real
    # content, and login REPLACES the register session (one VC row).
    curl -s -m 30 -o "$TMP/al_home.html" -w "%{http_code}" -b "$TMP/al.jar" "localhost:$PORT/" > "$TMP/r4"
    step "home 200" "200" "$(cat "$TMP/r4")" || return 1
    step "logged-in home renders" "Not watching anything" "$(grep -ao 'Not watching anything' "$TMP/al_home.html" | head -1)" || return 1
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.5
    "$JIZZ" "$EXAMPLES/AnyList/AnyListSchema.scm" --db "$TMP/anylist.db" \
        --exec 'list ViewController' > "$TMP/al_vc.log" 2>&1
    step "VC get() binds username from session" 'username="journey"' "$(grep -ao 'username="[^"]*"' "$TMP/al_vc.log" | head -1)" || return 1
    nvc=$(grep -c "^\[" "$TMP/al_vc.log")
    step "one session VC row (login replaced register session)" "1" "$nvc" || return 1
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
    # TWO CONCURRENT SESSIONS: A = George McFly (stream business),
    # B = Marty McFly (stream tech). Each cookie must carry its OWN
    # view state (JADE app.viewController is per WebSession).
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/jvA.jar" "localhost:$PORT/" > "$TMP/r1"
    step "A login page 200" "200" "$(cat "$TMP/r1")" || return 1
    curl -s -m 30 -o "$TMP/wA.html" -w "%{http_code}" -b "$TMP/jvA.jar" -c "$TMP/jvA.jar" \
        -X POST "localhost:$PORT/welcome" --data "code=george%40example.com" > "$TMP/r2"
    step "A welcome 200" "200" "$(cat "$TMP/r2")" || return 1
    step "A greets George" "George McFly" "$(grep -ao 'George McFly' "$TMP/wA.html" | head -1)" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$TMP/jvB.jar" "localhost:$PORT/" > "$TMP/r3"
    step "B login page 200" "200" "$(cat "$TMP/r3")" || return 1
    curl -s -m 30 -o "$TMP/wB.html" -w "%{http_code}" -b "$TMP/jvB.jar" -c "$TMP/jvB.jar" \
        -X POST "localhost:$PORT/welcome" --data "code=marty%40example.com" > "$TMP/r4"
    step "B welcome 200" "200" "$(cat "$TMP/r4")" || return 1
    step "B greets Marty" "Marty McFly" "$(grep -ao 'Marty McFly' "$TMP/wB.html" | head -1)" || return 1
    # A navigates: agenda + chat render HER stream (business room).
    curl -s -m 30 -o "$TMP/agA.html" -w "%{http_code}" -b "$TMP/jvA.jar" "localhost:$PORT/agenda" > "$TMP/r5"
    step "A agenda 200" "200" "$(cat "$TMP/r5")" || return 1
    step "A agenda is Business Stream" "Business Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/agA.html" | head -1)" || return 1
    # Bare keyword-arg template exprs: `<%% current agenda %%>` →
    # current("agenda") — the nav highlights the active view.
    step "A nav marks agenda current" 'href="agenda" class="current"' "$(grep -ao 'href="agenda" class="current"' "$TMP/agA.html" | head -1)" || return 1
    # Dynamic templates run PER MEMBER of their include expr — the
    # agenda items render as live fragments (out-of-stream items
    # return empty, exactly the handler's contract).
    step "A agenda items render" "data-orb-id" "$(grep -ao 'data-orb-id' "$TMP/agA.html" | head -1)" || return 1
    curl -s -m 30 -o "$TMP/chA.html" -w "%{http_code}" -b "$TMP/jvA.jar" "localhost:$PORT/chat" > "$TMP/r6"
    step "A chat 200" "200" "$(cat "$TMP/r6")" || return 1
    step "A chatroom is Business Stream" "Business Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/chA.html" | head -1)" || return 1
    step "A chat renders seeded room 1 message" "Welcome to the Jade Velocity Summit 2025!" "$(grep -ao 'Welcome to the Jade Velocity Summit 2025!' "$TMP/chA.html" | head -1)" || return 1
    # B navigates: HER stream (tech room), then another view.
    curl -s -m 30 -o "$TMP/agB.html" -w "%{http_code}" -b "$TMP/jvB.jar" "localhost:$PORT/agenda" > "$TMP/r7"
    step "B agenda 200" "200" "$(cat "$TMP/r7")" || return 1
    step "B agenda is Technical Stream" "Technical Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/agB.html" | head -1)" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/jvB.jar" \
        -X POST "localhost:$PORT/chatsend" --data "roomid=2&message=Hello%20from%20the%20journey" > "$TMP/r8"
    step "B chatsend 204" "204" "$(cat "$TMP/r8")" || return 1
    curl -s -m 30 -o "$TMP/chB.html" -w "%{http_code}" -b "$TMP/jvB.jar" "localhost:$PORT/chat" > "$TMP/r9"
    step "B chat 200" "200" "$(cat "$TMP/r9")" || return 1
    step "B chatroom is Technical Stream" "Technical Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/chB.html" | head -1)" || return 1
    step "B chat renders posted message" "Hello from the journey" "$(grep -ao 'Hello from the journey' "$TMP/chB.html" | head -1)" || return 1
    curl -s -m 30 -o "$TMP/mapB.html" -w "%{http_code}" -b "$TMP/jvB.jar" "localhost:$PORT/map" > "$TMP/r10"
    step "B map 200" "200" "$(cat "$TMP/r10")" || return 1
    step "B map view" "Map | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/mapB.html" | head -1)" || return 1
    # CROSS-SESSION ISOLATION: after B's navigation A still renders HER
    # own view, and B's tech-room post never shows in A's business room.
    curl -s -m 30 -o "$TMP/agA2.html" -w "%{http_code}" -b "$TMP/jvA.jar" "localhost:$PORT/agenda" > "$TMP/r11"
    step "A agenda again 200 (after B navigated)" "200" "$(cat "$TMP/r11")" || return 1
    step "A still Business Stream (no clobber)" "Business Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/agA2.html" | head -1)" || return 1
    curl -s -m 30 -o "$TMP/chA2.html" -w "%{http_code}" -b "$TMP/jvA.jar" "localhost:$PORT/chat" > "$TMP/r12"
    step "A chat again 200" "200" "$(cat "$TMP/r12")" || return 1
    if grep -aq "Hello from the journey" "$TMP/chA2.html"; then
        echo "  FAIL: B's tech-room message leaked into A's business chatroom" >&2; return 1
    fi
    echo "  ok: B's message absent from A's chatroom (session-owned rooms)"
    curl -s -m 30 -o "$TMP/agB2.html" -w "%{http_code}" -b "$TMP/jvB.jar" "localhost:$PORT/agenda" > "$TMP/r13"
    step "B agenda again 200 (after A navigated)" "200" "$(cat "$TMP/r13")" || return 1
    step "B still Technical Stream (no clobber)" "Technical Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/agB2.html" | head -1)" || return 1
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.5
    "$JIZZ" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm" --db "$TMP/jv.db" \
        --exec 'list ChatMessage' > "$TMP/msg.log" 2>&1
    step "message persisted" "Hello from the journey" "$(grep -ao 'Hello from the journey' "$TMP/msg.log" | head -1)" || return 1
    # SESSION-SCOPED VIEW STATE in the db: exactly one durable
    # ViewController row per session (per-request instances never
    # persist), each carrying ITS session's last committed view.
    "$JIZZ" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm" --db "$TMP/jv.db" \
        --exec 'list ViewController' > "$TMP/vc.log" 2>&1
    nvc=$(grep -c "^\[" "$TMP/vc.log")
    step "one session VC row per session (found $nvc)" "2" "$nvc" || return 1
    step "A session VC carries her view" "Business Stream" "$(grep -ao 'section="[^"]*"' "$TMP/vc.log" | head -20 | grep -ao 'Business Stream' | head -1)" || return 1
    step "B session VC carries her view" "Technical Stream" "$(grep -ao 'section="[^"]*"' "$TMP/vc.log" | head -20 | grep -ao 'Technical Stream' | head -1)" || return 1
    # RESTART: cookies AND each session's own view state survive.
    serve jv "$EXAMPLES/JVSummitApp" "$EXAMPLES/JVSummitApp/JvsCutSchema.scm"
    curl -s -m 30 -o "$TMP/agA3.html" -w "%{http_code}" -b "$TMP/jvA.jar" "localhost:$PORT/agenda" > "$TMP/r14"
    step "A agenda after restart 200" "200" "$(cat "$TMP/r14")" || return 1
    step "A still Business Stream after restart" "Business Stream | Jade Velocity" "$(grep -ao '<title>[^<]*' "$TMP/agA3.html" | head -1)" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/jvB.jar" "localhost:$PORT/map" > "$TMP/r15"
    step "B map after restart 200 (session survives)" "200" "$(cat "$TMP/r15")" || return 1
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
    # Binary upload: PhotoSubmitRoute splits "name;path", reads the
    # file via the File facsimile, persists the bytes through the TA
    # (TAF assigns the guid photoByGuid keys on).
    printf 'PHOTODATA-journey-123' > "$TMP/photo.bin"
    curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$TMP/st.jar" \
        -X POST "localhost:$PORT/photo-submit" \
        --data "album_name=Holiday%202026&photo_path=Sunset%20Cliff%3B$TMP/photo.bin" > "$TMP/r3b"
    step "photo-submit" "20" "$(cat "$TMP/r3b")" || return 1
    # JadeRestService surface: verb-prefix methods serve /rest/<name>
    # (POST CreateAlbum → postCreateAlbum(albumName)) with
    # addResponseHeaderField headers on the response.
    curl -s -m 30 -D "$TMP/rest.hdr" -o "$TMP/rest.body"         -X POST "localhost:$PORT/rest/CreateAlbum?albumName=RestTrip" > "$TMP/r6" || return 1
    step "rest POST 200" "HTTP/1.1 200" "$(head -1 "$TMP/rest.hdr" | tr -d '\r')" || return 1
    step "rest CORS header" "Access-Control-Allow-Origin: *" "$(grep -ao 'Access-Control-Allow-Origin: \*' "$TMP/rest.hdr" | head -1)" || return 1
    step "rest body" "rgrg" "$(cat "$TMP/rest.body")" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" -X OPTIONS "localhost:$PORT/rest/CreateAlbum" > "$TMP/r7"
    step "rest OPTIONS 200" "200" "$(cat "$TMP/r7")" || return 1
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
        --db "$TMP/st.db" --exec 'list Album; list Photo; certify' > "$TMP/alb.log" 2>&1
    step "album persisted" "Holiday 2026" "$(grep -ao 'Holiday 2026' "$TMP/alb.log" | head -1)" || return 1
    step "photo persisted (binary upload)" 'photo="PHOTODATA-journey-123"' "$(grep -ao 'photo="[^"]*"' "$TMP/alb.log" | head -1)" || return 1
    step "photo guid assigned (TAF)" 'guid="' "$(grep -ao 'guid="[^"]*"' "$TMP/alb.log" | head -1)" || return 1
    step "certifier green" "certified" "$(grep -ao 'certified: .*' "$TMP/alb.log" | head -1)" || return 1
}

# --------------------------------------------------------------- Erewhon
# The full-stack capstone: TAF-seeded database + the JadeRestService
# DTO surface (JSON serialization, httpStatusCode, compound dict keys).
journey_erewhon() {
    EREWHON="${JADE_EREWHON:-$HOME/repos/JADE-Erewhon}/Erewhon"
    rm -f "$TMP/eh.db"*
    # Seed via the TAF loader (exec mode), 4 model schemas.
    "$JIZZ" "$EREWHON/CardSchema.scm" \
        "$EREWHON/ErewhonBaseSchema.scm" \
        "$EREWHON/ErewhonModelSchema.scm" \
        "$EREWHON/ErehwhonExternalInterfacesSchema.scm" \
        --db "$TMP/eh.db" \
        --exec "create InitialDataLoader; call InitialDataLoader.loadData last directoryPath=\"$EREWHON/DataFiles\"; commit" > "$TMP/eh-seed.log" 2>&1
    step "seed committed" "committed" "$(grep -ao committed "$TMP/eh-seed.log" | head -1)" || return 1
    serve eh "$EREWHON" \
        "$EREWHON/CardSchema.scm" \
        "$EREWHON/ErewhonBaseSchema.scm" \
        "$EREWHON/ErewhonModelSchema.scm" \
        "$EREWHON/ErehwhonExternalInterfacesSchema.scm"
    # ~900 classes register on boot — poll until the socket answers.
    _i=0
    while [ "$_i" -lt 60 ]; do
        curl -s -m 2 -o /dev/null "localhost:$PORT/" && break
        sleep 1
        _i=$((_i + 1))
    done
    # DTO serialization + httpStatusCode.
    curl -s -m 30 "localhost:$PORT/rest/Agent?pName=Peter%20Smallsmith" > "$TMP/eh-agent.json"
    step "getAgent JSON" '"name":"Peter Smallsmith"' "$(grep -ao '"name":"Peter Smallsmith"' "$TMP/eh-agent.json" | head -1)" || return 1
    curl -s -m 30 -o /dev/null -w "%{http_code}" "localhost:$PORT/rest/Agent?pName=Nobody" > "$TMP/eh-r2"
    step "getAgent 404 (httpStatusCode)" "404" "$(cat "$TMP/eh-r2")" || return 1
    curl -s -m 30 "localhost:$PORT/rest/AllAgents" > "$TMP/eh-agents.json"
    step "getAllAgents array" '"name":"Angela Bettersfield"' "$(grep -ao '"name":"Angela Bettersfield"' "$TMP/eh-agents.json" | head -1)" || return 1
    # Nested DTO + compound qualified member-key lookup (myItem.
    # myItemCategory.prefix + myItem.codeNumber).
    curl -s -m 30 "localhost:$PORT/rest/Sale?pCodePrefix=DEST&pCodeNumber=18" > "$TMP/eh-sale.json"
    step "getSale nested client DTO" '"name":"Elaine Lee"' "$(grep -ao '"name":"Elaine Lee"' "$TMP/eh-sale.json" | head -1)" || return 1
    # POST creates through the full TAF (persistEntity over HTTP).
    curl -s -m 60 -o "$TMP/eh-create.json" -w "%{http_code}" -X POST \
        "localhost:$PORT/rest/CreateAgent" \
        --data "name=Journey Agent&street=1 Gate Rd&city=Christchurch&country=New Zealand&email=j@x.nz" > "$TMP/eh-r5"
    step "postCreateAgent 201" "201" "$(cat "$TMP/eh-r5")" || return 1
    step "DTOResult JSON" '"statusCode":201' "$(grep -ao '"statusCode":201' "$TMP/eh-create.json" | head -1)" || return 1
    # Round-trip: the created agent is immediately queryable.
    curl -s -m 30 "localhost:$PORT/rest/Agent?pName=Journey%20Agent" > "$TMP/eh-agent2.json"
    step "created agent queryable" '"name":"Journey Agent"' "$(grep -ao '"name":"Journey Agent"' "$TMP/eh-agent2.json" | head -1)" || return 1
    # .ddx form conversion: the View schema's GUI layouts serve as
    # HTML pages (directory-wide .ddx discovery — the REST chain
    # loads only 4 schemas).
    curl -s -m 30 -o "$TMP/eh-form.html" -w "%{http_code}" "localhost:$PORT/forms/AgentCommissionRatesForm" > "$TMP/eh-r6"
    step "form page 200" "200" "$(cat "$TMP/eh-r6")" || return 1
    step "form caption" 'data-form="AgentCommissionRatesForm"' "$(grep -ao 'data-form="AgentCommissionRatesForm"' "$TMP/eh-form.html" | head -1)" || return 1
    step "form Save button" '>Save</button>' "$(grep -ao '>Save</button>' "$TMP/eh-form.html" | head -1)" || return 1
    step "form combo + list" 'data-name="lstRates"' "$(grep -ao 'data-name="lstRates"' "$TMP/eh-form.html" | head -1)" || return 1
    # Interactive round-trip: a stateless form re-derives BOTH the
    # cascade (category click fills rates; rate click loads agents)
    # and the TA mutation (btnAdd) by replaying the page's __clicks
    # history; btnSave persists through CommissionRateTA →
    # addOrRemoveAgents → AgentTA (a real DB edge), and a fresh
    # reload derives the saved membership from the database.
    local H1 H2 H3
    H1=$(curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/cmbCategory_click" --data "cmbCategory=1" \
        | grep -ao 'name="__clicks" value="[^"]*"' | sed 's/.*value="//;s/"$//')
    curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/cmbCategory_click" --data "cmbCategory=1" > "$TMP/eh-cat.html"
    step "cascade fills rates" '3.50' "$(grep -ao '3\.50' "$TMP/eh-cat.html" | head -1)" || return 1
    H2=$(curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/lstRates_click" --data-urlencode "__clicks=$H1" --data "cmbCategory=1&lstRates=2" \
        | grep -ao 'name="__clicks" value="[^"]*"' | sed 's/.*value="//;s/"$//')
    curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/lstRates_click" --data-urlencode "__clicks=$H1" --data "cmbCategory=1&lstRates=2" > "$TMP/eh-rate.html"
    step "agents loaded" 'Peter Smallsmith' "$(grep -ao 'Peter Smallsmith' "$TMP/eh-rate.html" | head -1)" || return 1
    # The agent lists iterate the company's AgentsByNameDict in KEY
    # order — locate Peter's index instead of assuming insertion order.
    PETER_IDX=$(python3 -c "
import re
s = open('$TMP/eh-rate.html').read()
m = re.search(r'name=\"lstAgentsNotUsing\".*?</select>', s, re.S)
opts = re.findall(r'<option value=\"(\d+)\"[^>]*>([^<]*)</option>', m.group(0)) if m else []
print(next((v for v, t in opts if 'Smallsmith' in t), ''))")
    H3=$(curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/btnAdd_click" --data-urlencode "__clicks=$H2" --data "cmbCategory=1&lstRates=2&lstAgentsNotUsing=$PETER_IDX" \
        | grep -ao 'name="__clicks" value="[^"]*"' | sed 's/.*value="//;s/"$//')
    curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/btnAdd_click" --data-urlencode "__clicks=$H2" --data "cmbCategory=1&lstRates=2&lstAgentsNotUsing=$PETER_IDX" > "$TMP/eh-add.html"
    step "btnAdd moves agent" 'lstAgentsUsing' "$(python3 -c \
        "import re; s=open('$TMP/eh-add.html').read(); m=re.search(r'name=\\\"lstAgentsUsing\\\".*?</select>', s, re.S); o=re.findall(r'>([^<]*)</option>', m.group(0)) if m else []; print('lstAgentsUsing' if any('Smallsmith' in t for t in o) else '')")" || return 1
    curl -s -m 30 -o "$TMP/eh-save.html" -w "%{http_code}" -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/btnSave_click" \
        --data-urlencode "__clicks=$H3" --data "cmbCategory=1&lstRates=2&lstAgentsUsing=1" > "$TMP/eh-r7"
    # (Peter is the only Using entry after btnAdd; index 1 holds.)
    step "btnSave commits 200" "200" "$(cat "$TMP/eh-r7")" || return 1
    curl -s -m 30 -X POST "localhost:$PORT/forms/AgentCommissionRatesForm/lstRates_click" --data-urlencode "__clicks=$H1" --data "cmbCategory=1&lstRates=2" > "$TMP/eh-reload.html"
    step "reload derives saved edge" 'Smallsmith' "$(python3 -c \
        "import re; s=open('$TMP/eh-reload.html').read(); m=re.search(r'name=\\\"lstAgentsUsing\\\".*?</select>', s, re.S); o=re.findall(r'>([^<]*)</option>', m.group(0)) if m else []; print('Smallsmith' if any('Smallsmith' in t for t in o) else '')")" || return 1
    curl -s -m 30 "localhost:$PORT/forms" > "$TMP/eh-forms-idx.html"
    step "forms index" '/forms/AgentCommissionRatesForm' "$(grep -ao '/forms/AgentCommissionRatesForm' "$TMP/eh-forms-idx.html" | head -1)" || return 1
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.5
    # No DTO pollution + certifier green on the final state.
    "$JIZZ" "$EREWHON/CardSchema.scm" \
        "$EREWHON/ErewhonBaseSchema.scm" \
        "$EREWHON/ErewhonModelSchema.scm" \
        "$EREWHON/ErehwhonExternalInterfacesSchema.scm" \
        --db "$TMP/eh.db" --exec 'list DTOResult; list DTOAgentArray; certify' > "$TMP/eh-cert.log" 2>&1
    step "no DTO rows leaked" "(none)" "$(grep -ao '(none)' "$TMP/eh-cert.log" | head -1)" || return 1
    step "certifier green" "certified" "$(grep -ao 'certified: .*' "$TMP/eh-cert.log" | head -1)" || return 1
}

for app in anylist dealer jvsummit jadestudio erewhon; do
    echo "== $app"
    if "journey_$app"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); fi
    pkill -f "zom-jizz.*--serve" 2>/dev/null; sleep 0.3
done

echo
echo "journey gate: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
