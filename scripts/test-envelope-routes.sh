#!/usr/bin/env bash
# Behavior tests for GET /envelopes, PUT /person/{id}/envelope and the
# "personEnvelopes" key of GET /ping.
#
#   scripts/test-envelope-routes.sh seed    # once, on a fresh instance: fictional accounts and records
#   scripts/test-envelope-routes.sh         # scenarios, ChurchCRM 7.9.2 or later
#   scripts/test-envelope-routes.sh old     # scenarios, ChurchCRM before 7.9.2 (needs no seed of this script)
#
# Run it ONLY against a disposable ChurchCRM test instance (for example a local
# Docker one) with the custom-routes plugin enabled. It writes to the database:
# envelope numbers, the two envelope settings, a throwaway person and a trigger.
# "seed" expects a fresh database, not one seeded by another test script.
#
# Environment:
#   CRM_URL      base URL of the instance, without a trailing slash
#   FIN_KEY      API key of an account WITH Finance and EditRecords
#   NOFIN_KEY    API key of an account with EditRecords but WITHOUT Finance
#   NOEDIT_KEY   API key of an account with Finance but WITHOUT EditRecords
#   CRM_SQL      command that reads SQL on stdin, for example
#                'docker exec -i <db container> mariadb -N -u<user> -p<password> <database>'
#   CRM_LOG      command that prints ChurchCRM's log, for example
#                'docker exec <app container> sh -c "cat /var/www/html/logs/*.log"'
#
# The accounts and records must be those created by "seed" ("old" only needs
# FIN_KEY and a person with id 5, as the seed of test-finance-routes.sh makes).
#
# One scenario per acceptance criterion; the script stops at the first failure.
set -uo pipefail

: "${CRM_URL:?CRM_URL is required}"
: "${CRM_SQL:?CRM_SQL is required}"

sql() { eval "$CRM_SQL"; }
# sqlval <query>: first column of the last row.
sqlval() { sql <<<"$1" | tail -n 1; }

seed() {
    sql <<'SQL'
-- Fictional data only. Person 4 is in the excluded group; family 3 has no other member.
INSERT INTO family_fam (fam_ID, fam_Name, fam_DateEntered) VALUES
    (1, 'Testfamily A', NOW()), (2, 'Testfamily B', NOW()), (3, 'Testfamily Tech', NOW()), (4, 'Testfamily Empty', NOW());
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered, per_DateDeceased, per_DateDeactivated) VALUES
    (2, 'Svc', 'Full', NULL, 0, 1, NOW(), NULL, NULL), (3, 'Svc', 'Nofinance', NULL, 0, 1, NOW(), NULL, NULL),
    (4, 'Tech', 'Account', 3, 1, 1, NOW(), NULL, NULL), (5, 'Alice', 'Donor', 1, 1, 1, NOW(), NULL, NULL),
    (6, 'Bob', 'Donor', 2, 1, 1, NOW(), NULL, NULL), (7, 'Carol', 'Donor', 2, 2, 1, NOW(), NULL, NULL),
    (8, 'Svc', 'Noedit', NULL, 0, 1, NOW(), NULL, NULL), (9, 'Dora', 'Deceased', 1, 3, 1, NOW(), '2026-01-05', NULL),
    (10, 'Ian', 'Inactive', 1, 3, 1, NOW(), NULL, '2026-02-01');
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_Finance, usr_AddRecords, usr_EditRecords, usr_NeedPasswordChange) VALUES
    (2, 'svc-full', SHA2('kl286-fin-key', 256), 1, 1, 1, 0), (3, 'svc-nofin', SHA2('kl286-nofin-key', 256), 0, 1, 1, 0),
    (8, 'svc-noedit', SHA2('kl286-noedit-key', 256), 1, 0, 0, 0);
INSERT INTO group_grp (grp_ID, grp_Name, grp_Type, grp_RoleListID) VALUES (1, 'Technical accounts', 0, 0);
INSERT INTO person2group2role_p2g2r (p2g2r_per_ID, p2g2r_grp_ID, p2g2r_rle_ID) VALUES (4, 1, 1);
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES
    ('plugin.custom-routes.enabled', '1'),
    ('plugin.custom-routes.excludedGroupName', 'Technical accounts'),
    ('bUseDonationEnvelopes', '1'),
    ('bPersonEnvelopeNumbers', '1')
    ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value);
SQL
}

if [ "${1:-}" = "seed" ]; then
    seed && echo "seeded"
    exit $?
fi

: "${FIN_KEY:?FIN_KEY is required}"

STATUS=''
BODY=''
# Every error body received, checked at the end for sent numbers.
ERRORS="$(mktemp)"
TMP="$(mktemp -d)"
trap 'rm -rf "$ERRORS" "$TMP"' EXIT

# call <method> <key> <path> [json body]: sets STATUS and BODY.
call() {
    local out data=()
    [ $# -ge 4 ] && data=(-H 'Content-Type: application/json' --data "$4")
    out="$(curl -sS -m 40 -w '\n%{http_code}' -X "$1" -H "x-api-key: $2" ${data[@]+"${data[@]}"} "$CRM_URL/plugins/custom-routes$3")" || { echo "FAIL: curl error on $1 $3"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
    if [ "${STATUS:0:1}" != "2" ]; then printf '%s\n' "$BODY" >>"$ERRORS"; fi
}
get() { call GET "$1" "$2"; }
# put <person id> <json value of "envelope"> [key]
put() { call PUT "${3:-$FIN_KEY}" "/person/$1/envelope" "{\"envelope\": $2}"; }

PASSED=0
fail() {
    echo "FAIL: $1"
    echo "  status: $STATUS"
    echo "  body:   ${BODY:0:600}"
    exit 1
}
pass() {
    PASSED=$((PASSED + 1))
    echo "ok   $1"
}
# ok <description> <jq filter on BODY that must be true>
ok() {
    if [ "$(printf '%s' "$BODY" | jq -r "$2" 2>/dev/null)" = "true" ]; then pass "$1"; else fail "$1"; fi
}
status_is() {
    if [ "$STATUS" = "$2" ]; then pass "$1"; else fail "$1 (expected status $2)"; fi
}
# same <description> <actual> <expected>
same() {
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', expected '$3')"; fi
}
# refused <description> <status> <fields.envelope>
refused() {
    status_is "$1: $2" "$2"
    ok "$1: fields.envelope = $3" '.success == false and .fields == {envelope: "'"$3"'"}'
}

# Stored number of a person or family, "0" for none.
person_number() { sqlval "SELECT COALESCE(per_Envelope, 0) FROM person_per WHERE per_ID = $1"; }
# Every stored number, to prove that a refused request wrote nothing.
numbers() {
    sqlval "SELECT CONCAT_WS(';',
        (SELECT COALESCE(GROUP_CONCAT(per_ID, '=', per_Envelope ORDER BY per_ID), '') FROM person_per WHERE per_Envelope > 0),
        (SELECT COALESCE(GROUP_CONCAT(fam_ID, '=', fam_Envelope ORDER BY fam_ID), '') FROM family_fam WHERE fam_Envelope > 0))"
}
clear_numbers() {
    sql <<<"UPDATE person_per SET per_Envelope = NULL; UPDATE family_fam SET fam_Envelope = 0;"
}
give_person() { sql <<<"UPDATE person_per SET per_Envelope = $2 WHERE per_ID = $1;"; }
give_family() { sql <<<"UPDATE family_fam SET fam_Envelope = $2 WHERE fam_ID = $1;"; }
# options <bUseDonationEnvelopes> <bPersonEnvelopeNumbers>
options() {
    sql <<<"UPDATE config_cfg SET cfg_value = '$1' WHERE cfg_name = 'bUseDonationEnvelopes';
UPDATE config_cfg SET cfg_value = '$2' WHERE cfg_name = 'bPersonEnvelopeNumbers';"
}

# --- ChurchCRM before 7.9.2 ---------------------------------------------------
if [ "${1:-}" = "old" ]; then
    get "$FIN_KEY" '/ping'
    ok 'old: ping answers, personEnvelopes is null' '.success == true and has("personEnvelopes") and .personEnvelopes == null'
    before="$(sqlval 'SELECT COALESCE(per_Envelope, 0) FROM person_per WHERE per_ID = 5')"
    get "$FIN_KEY" '/envelopes'
    status_is 'old: GET /envelopes answers 501' 501
    put 5 42
    status_is 'old: PUT /person/{id}/envelope answers 501' 501
    same 'old: nothing is written' "$(sqlval 'SELECT COALESCE(per_Envelope, 0) FROM person_per WHERE per_ID = 5')" "$before"
    echo "All $PASSED checks passed."
    exit 0
fi

: "${NOFIN_KEY:?NOFIN_KEY is required}"
: "${NOEDIT_KEY:?NOEDIT_KEY is required}"
: "${CRM_LOG:?CRM_LOG is required}"

# Distinctive numbers, to prove that no error and no plugin log line repeats them.
SECRET_A=7318291
SECRET_B=7318292

sql <<<"DROP TRIGGER IF EXISTS test_envelope_failure;" || { echo "FAIL: cannot reach the database"; exit 1; }
options 1 1
clear_numbers

# --- GET /envelopes -----------------------------------------------------------
get "$FIN_KEY" '/envelopes'
status_is 'GET /envelopes answers 200' 200
ok 'no number: enabled, highest 0, empty list' '. == {success: true, enabled: true, highest: 0, count: 0, items: []}'

give_person 5 42; give_person 9 43; give_person 10 44; give_person 6 100
give_family 1 215; give_family 4 100
get "$FIN_KEY" '/envelopes'
ok 'every number with its holder, sorted by number then holder (persons first), deceased and inactive included' \
    '. == {success: true, enabled: true, highest: 215, count: 6, items: [
        {envelope: 42, personId: 5, familyId: null},
        {envelope: 43, personId: 9, familyId: null},
        {envelope: 44, personId: 10, familyId: null},
        {envelope: 100, personId: 6, familyId: null},
        {envelope: 100, personId: null, familyId: 4},
        {envelope: 215, personId: null, familyId: 1}]}'

give_person 4 900
get "$FIN_KEY" '/envelopes'
ok 'a person of the excluded group is not listed but counts in highest' \
    '.highest == 900 and .count == 6 and all(.items[]; .personId != 4)'
give_family 3 950
get "$FIN_KEY" '/envelopes'
ok 'a family whose members are all excluded is not listed but counts in highest' \
    '.highest == 950 and .count == 6 and all(.items[]; .familyId != 3)'

get "$NOFIN_KEY" '/envelopes'
status_is 'GET /envelopes without Finance: 403' 403
ok 'the refusal carries no number' '.success == false and (has("items") or has("highest") | not)'
get "$NOEDIT_KEY" '/envelopes'
status_is 'GET /envelopes needs Finance only: 200 without EditRecords' 200

# --- PUT: set, read back, remove ----------------------------------------------
clear_numbers
put 5 42
status_is 'PUT sets a number: 200' 200
ok 'PUT answers success and the person id' '. == {success: true, id: 5}'
get "$FIN_KEY" '/envelopes'
ok 'the number is read back by GET /envelopes' '.items == [{envelope: 42, personId: 5, familyId: null}] and .highest == 42'
put 5 42
status_is 'writing the number the person already holds: 200' 200
same 'the number is unchanged' "$(person_number 5)" 42
put 5 null
status_is 'PUT null removes the number: 200' 200
get "$FIN_KEY" '/envelopes'
ok 'the removed number is gone' '.items == [] and .highest == 0'
put 5 null
status_is 'removing when there is no number: 200' 200

# --- Permissions ---------------------------------------------------------------
give_person 5 42
before="$(numbers)"
for value in "$SECRET_A" null; do
    put 5 "$value" "$NOFIN_KEY"
    status_is "PUT $value without Finance: 403" 403
    put 5 "$value" "$NOEDIT_KEY"
    status_is "PUT $value without EditRecords: 403" 403
done
same 'nothing is written without the permissions' "$(numbers)" "$before"

# --- Conflicts ------------------------------------------------------------------
give_person 6 "$SECRET_A"; give_person 4 "$SECRET_B"
before="$(numbers)"
put 5 "$SECRET_A"
refused 'number of another person' 409 assigned_to_person
put 5 "$SECRET_B"
refused 'number of an excluded person' 409 assigned_to_person
same 'nothing is written on a person conflict' "$(numbers)" "$before"

give_family 1 "$SECRET_B"; give_person 4 0
before="$(numbers)"
put 5 "$SECRET_B"
refused 'number of a family' 409 assigned_to_family
same 'nothing is written on a family-only conflict' "$(numbers)" "$before"
give_family 2 "$SECRET_A"
before="$(numbers)"
put 5 "$SECRET_A"
refused 'number of both a family and another person' 409 assigned_to_family
same 'nothing is written on a family conflict' "$(numbers)" "$before"

# --- Options turned off ----------------------------------------------------------
clear_numbers
give_person 5 42; give_person 4 900
before="$(numbers)"
for pair in '0 1' '1 0'; do
    # shellcheck disable=SC2086
    options $pair
    put 6 "$SECRET_A"
    refused "options $pair: set" 409 person_envelopes_disabled
    put 5 null
    refused "options $pair: remove" 409 person_envelopes_disabled
    same "options $pair: nothing is written" "$(numbers)" "$before"
    get "$FIN_KEY" '/envelopes'
    ok "options $pair: enabled is false, items and highest still given" \
        '.enabled == false and .highest == 900 and .items == [{envelope: 42, personId: 5, familyId: null}]'
    get "$FIN_KEY" '/ping'
    ok "options $pair: ping says personEnvelopes false" '.personEnvelopes == false'
done
options 1 1
get "$FIN_KEY" '/ping'
ok 'both options on: ping says personEnvelopes true' '.personEnvelopes == true'

# --- Body validation --------------------------------------------------------------
clear_numbers
give_person 5 42
before="$(numbers)"
for value in 0 -1 8388608 '"42"' 4.5 42.0 true '[42]' 99999999999999999999; do
    put 5 "$value"
    status_is "envelope $value: 422" 422
    ok "envelope $value: names the field" '.fields | keys == ["envelope"]'
done
call PUT "$FIN_KEY" '/person/5/envelope' '{}'
status_is 'missing key: 422' 422
ok 'missing key: names the field' '.fields | keys == ["envelope"]'
call PUT "$FIN_KEY" '/person/5/envelope' "{\"envelope\": $SECRET_A, \"other\": 1}"
status_is 'unknown field next to a valid number: 422' 422
ok 'unknown field: named' '.fields == {other: "unknown field"}'
for raw in "[$SECRET_A]" "$SECRET_A" 'not json'; do
    call PUT "$FIN_KEY" '/person/5/envelope' "$raw"
    status_is "body $raw is not a JSON object: 400" 400
done
same 'nothing is written on an invalid body' "$(numbers)" "$before"
put 6 8388607
status_is '8388607 is accepted' 200
same '8388607 is stored' "$(person_number 6)" 8388607
put 6 1
status_is '1 is accepted' 200

# --- Unknown and excluded persons ----------------------------------------------
before="$(numbers)"
for id in 99999 4; do
    put "$id" "$SECRET_A"
    status_is "PUT on person $id (unknown or excluded): 404" 404
    put "$id" null
    status_is "PUT null on person $id: 404" 404
done
same 'nothing is written on a 404' "$(numbers)" "$before"

sql <<<"UPDATE config_cfg SET cfg_value = 'No such group' WHERE cfg_name = 'plugin.custom-routes.excludedGroupName';"
get "$FIN_KEY" '/envelopes'
status_is 'excluded group not found: GET /envelopes answers 503' 503
put 5 "$SECRET_A"
status_is 'excluded group not found: PUT answers 503' 503
sql <<<"UPDATE config_cfg SET cfg_value = 'Technical accounts' WHERE cfg_name = 'plugin.custom-routes.excludedGroupName';"
same 'nothing is written on a 503' "$(numbers)" "$before"

# --- Concurrency -----------------------------------------------------------------
# Holds the lock ChurchCRM takes on both settings for <seconds>, then runs <sql>
# before the commit. A PUT sent meanwhile passes the plugin's checks, then waits.
hold_settings_lock() {
    sql <<SQL
START TRANSACTION;
SELECT cfg_name FROM config_cfg WHERE cfg_name IN ('bPersonEnvelopeNumbers', 'bUseDonationEnvelopes') FOR UPDATE;
SELECT SLEEP($1);
$2
COMMIT;
SQL
}
# put_in_background <file> <person id> <value>: writes "<body>\n<status>" to <file>.
put_in_background() {
    curl -sS -m 40 -w '\n%{http_code}' -X PUT -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
        --data "{\"envelope\": $3}" "$CRM_URL/plugins/custom-routes/person/$2/envelope" >"$1" &
}

for round in 1 2 3; do
    clear_numbers
    hold_settings_lock 3 '' >/dev/null &
    sleep 1
    put_in_background "$TMP/a" 5 "$SECRET_A"
    put_in_background "$TMP/b" 6 "$SECRET_A"
    wait
    same "round $round, two PUT of one number at once: one 200, one 409" \
        "$(printf '%s\n%s\n' "$(tail -n 1 "$TMP/a")" "$(tail -n 1 "$TMP/b")" | sort | paste -sd ' ' -)" '200 409'
    for f in "$TMP/a" "$TMP/b"; do
        if [ "$(tail -n 1 "$f")" = 409 ]; then
            BODY="$(sed '$d' "$f")"
            printf '%s\n' "$BODY" >>"$ERRORS"
            ok "round $round: the refusal is assigned_to_person" '.fields == {envelope: "assigned_to_person"}'
        fi
    done
    same "round $round: one holder only" "$(sqlval "SELECT COUNT(*) FROM person_per WHERE per_Envelope = $SECRET_A")" 1
done

# Turned off between the plugin's check and ChurchCRM's write.
clear_numbers
hold_settings_lock 3 "UPDATE config_cfg SET cfg_value = '0' WHERE cfg_name = 'bPersonEnvelopeNumbers';" >/dev/null &
sleep 1
put 5 "$SECRET_A"
wait
refused 'options turned off during the write' 409 person_envelopes_disabled
same 'nothing is written when turned off during the write' "$(person_number 5)" 0
options 1 1

# Person deleted between the plugin's check and ChurchCRM's write.
sql <<<"INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered) VALUES (50, 'Temp', 'Person', NULL, 0, 1, NOW());"
hold_settings_lock 3 'DELETE FROM person_per WHERE per_ID = 50;' >/dev/null &
sleep 1
put 50 "$SECRET_A"
wait
status_is 'person deleted during the write: 404' 404

# --- PATCH /person/{id} -----------------------------------------------------------
clear_numbers
give_person 5 42
call PATCH "$FIN_KEY" '/person/5' '{"firstName": "Alicia"}'
status_is 'PATCH /person/{id} still answers 200' 200
same 'PATCH leaves the envelope number unchanged' "$(person_number 5)" 42
call PATCH "$FIN_KEY" '/person/5' "{\"envelope\": $SECRET_A}"
status_is 'PATCH does not accept an envelope field: 422' 422
same 'the number is still unchanged' "$(person_number 5)" 42
call PATCH "$FIN_KEY" '/person/5' '{"firstName": "Alice"}'

# --- Failure inside ChurchCRM: no value in the answer or in the log -------------------
sql <<<"CREATE TRIGGER test_envelope_failure BEFORE UPDATE ON person_per FOR EACH ROW SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'failure on number $SECRET_A';"
put 6 "$SECRET_A"
sql <<<"DROP TRIGGER test_envelope_failure;"
status_is 'write failing in the database: 500' 500
ok 'the 500 says nothing else' '. == {success: false, error: "Internal error"}'
same 'nothing is written on a 500' "$(person_number 6)" 0

# --- Sent numbers never come back ----------------------------------------------------
same 'no error body holds a sent number' "$(grep -cE "$SECRET_A|$SECRET_B" "$ERRORS")" 0
log="$(eval "$CRM_LOG" | grep 'custom-routes')"
same 'the plugin logged the failure' "$(printf '%s\n' "$log" | grep -c 'internal error' | awk '{print ($1 > 0)}')" 1
same 'no plugin log line holds a sent number' "$(printf '%s\n' "$log" | grep -cE "$SECRET_A|$SECRET_B")" 0

clear_numbers
echo "All $PASSED checks passed."
