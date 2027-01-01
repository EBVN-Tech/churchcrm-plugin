#!/usr/bin/env bash
# Behavior tests for GET /families and the wedding date of PATCH /family/{id}.
#
#   scripts/test-family-routes.sh seed    # once, on a fresh instance: fictional accounts and records
#   scripts/test-family-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance (for
# example a local Docker one) with the custom-routes plugin enabled. It writes to
# the database: the excluded group setting and the wedding date of the families.
# "seed" expects a fresh database, not one seeded by another test script.
#
# Environment:
#   CRM_URL      base URL of the instance, without a trailing slash
#   EDIT_KEY     API key of an account with the EditRecords permission ("seed": kl437-edit-key)
#   CRM_SQL      command that reads SQL on stdin, for example
#                'docker exec -i <db container> mariadb -N -u<user> -p<password> <database>'
#
# The accounts and records must be those created by "seed".
#
# One scenario per acceptance criterion; the script stops at the first failure.
set -uo pipefail

: "${CRM_URL:?CRM_URL is required}"
: "${CRM_SQL:?CRM_SQL is required}"

# Every statement is sent as UTF-8.
sql() { { echo 'SET NAMES utf8mb4;'; cat; } | eval "$CRM_SQL"; }

seed() {
    sql <<'SQL'
-- Fictional data only. Names are in the reverse order of the ids.
-- 40: every field and a wedding date. 41: no wedding date. 42: only member in the excluded group.
-- 43: one excluded member and one listed member. 44: no member, deactivated.
INSERT INTO family_fam (fam_ID, fam_Name, fam_Address1, fam_Address2, fam_City, fam_State, fam_Zip, fam_Country,
    fam_HomePhone, fam_Envelope, fam_WeddingDate, fam_DateEntered, fam_DateDeactivated) VALUES
    (40, 'Zulu', '12 Example Street', 'Building B', 'Exampletown', 'EX', '00000', 'France',
     '0100000000', 410, '2008-06-21', NOW(), NULL),
    (41, 'Yankee', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, NULL, NOW(), NULL),
    (42, 'Excluded Only', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, '2001-01-01', NOW(), NULL),
    (43, 'Mike', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, '1999-12-31', NOW(), NULL),
    (44, 'Alpha', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, NULL, NOW(), '2026-01-05');
-- 2: account with EditRecords. 3 and 4: excluded group.
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_DateEntered) VALUES
    (2, 'Svc', 'Editor', DEFAULT, NOW()), (3, 'Tech', 'Alone', 42, NOW()), (4, 'Tech', 'Mixed', 43, NOW()),
    (5, 'Alice', 'Zulu', 40, NOW()), (6, 'Bob', 'Zulu', 40, NOW()), (7, 'Carol', 'Yankee', 41, NOW()),
    (8, 'Dave', 'Mike', 43, NOW());
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_EditRecords, usr_NeedPasswordChange)
    VALUES (2, 'svc-edit', 'kl437-edit-key', 1, 0);
-- Since ChurchCRM 7.9.1 the column holds the SHA-256 of the key.
SET @hash = IF((SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = DATABASE()
    AND table_name = 'user_usr' AND column_name = 'usr_apiKeyPrefix') = 0, 'DO 0',
    'UPDATE user_usr SET usr_apiKey = SHA2(usr_apiKey, 256) WHERE usr_per_ID = 2');
PREPARE hash_keys FROM @hash;
EXECUTE hash_keys;
INSERT INTO group_grp (grp_ID, grp_Name, grp_Type, grp_RoleListID) VALUES (1, 'Technical accounts', 0, 0);
INSERT INTO person2group2role_p2g2r (p2g2r_per_ID, p2g2r_grp_ID, p2g2r_rle_ID) VALUES (3, 1, 1), (4, 1, 1);
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('plugin.custom-routes.enabled', '1')
    ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value);
SQL
}

if [ "${1:-}" = "seed" ]; then
    seed && echo "seeded"
    exit $?
fi

: "${EDIT_KEY:?EDIT_KEY is required}"

STATUS=''
BODY=''
# request <method> <path> [JSON body]: sets STATUS and BODY.
request() {
    local out data=()
    if [ -n "${3:-}" ]; then data=(-H 'Content-Type: application/json' --data "$3"); fi
    out="$(curl -sS -m 40 -w '\n%{http_code}' -X "$1" -H "x-api-key: $EDIT_KEY" ${data[@]+"${data[@]}"} \
        "$CRM_URL/plugins/custom-routes$2")" || { echo "FAIL: curl error on $1 $2"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}
families() { request GET '/families'; }
patch_family() { request PATCH "/family/$1" "$2"; }

PASSED=0
fail() {
    echo "FAIL: $1"
    echo "  status: $STATUS"
    echo "  body:   ${BODY:0:900}"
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

# wedding <family id> <date or NULL>: the stored wedding date.
wedding() {
    local value="NULL"
    if [ "$2" != "NULL" ]; then value="'$2'"; fi
    sql <<<"UPDATE family_fam SET fam_WeddingDate = $value WHERE fam_ID = $1;" || { echo "FAIL: cannot set the wedding date"; exit 1; }
}
# other_columns <family id>: every stored column but the wedding date, the last edit and the
# GUID, which ChurchCRM fills on an update. Read from the schema: it differs between versions.
other_columns() {
    local columns
    columns="$(sql <<<"SELECT column_name FROM information_schema.columns WHERE table_schema = DATABASE()
        AND table_name = 'family_fam' AND column_name NOT IN ('fam_WeddingDate', 'fam_DateLastEdited',
        'fam_EditedBy', 'fam_Guid') ORDER BY ordinal_position;" | grep -E '^(fam|import)_' | paste -sd, -)"
    sql <<<"SELECT $columns FROM family_fam WHERE fam_ID = $1;" \
        || { echo "FAIL: cannot read the family" >&2; exit 1; }
}
stored_wedding() {
    sql <<<"SELECT COALESCE(fam_WeddingDate, 'NULL') FROM family_fam WHERE fam_ID = $1;" | tail -n 1
}

sql <<<"INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('plugin.custom-routes.excludedGroupName', 'Technical accounts')
    ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value);" || { echo "FAIL: cannot set the excluded group"; exit 1; }
wedding 40 2008-06-21
wedding 41 NULL

# --- GET /families ------------------------------------------------------------
families
status_is 'GET /families answers 200' 200
ok 'every family has the weddingDate key' '(.items | length) == 4 and all(.items[]; has("weddingDate"))'
ok 'a family with a wedding date: the date without time' '.items[] | select(.id == 40) | .weddingDate == "2008-06-21"'
ok 'a family without a wedding date: null' '.items[] | select(.id == 41) | has("weddingDate") and .weddingDate == null'
ok 'the other keys keep their order, weddingDate comes last' \
    '[.items[] | keys_unsorted] | unique == [["id", "name", "address1", "address2", "zip", "city", "homePhone", "active", "memberCount", "weddingDate"]]'
ok 'sort by name, excluded families and every other value unchanged' \
    '(del(.items[].weddingDate)) == {success: true, count: 4, items: [
        {id: 44, name: "Alpha", address1: null, address2: null, zip: null, city: null, homePhone: null, active: false, memberCount: 0},
        {id: 43, name: "Mike", address1: null, address2: null, zip: null, city: null, homePhone: null, active: true, memberCount: 1},
        {id: 41, name: "Yankee", address1: null, address2: null, zip: null, city: null, homePhone: null, active: true, memberCount: 1},
        {id: 40, name: "Zulu", address1: "12 Example Street", address2: "Building B", zip: "00000", city: "Exampletown",
         homePhone: "0100000000", active: true, memberCount: 2}]}'

# --- PATCH /family/{id} -------------------------------------------------------
BEFORE="$(other_columns 40)"
[ -n "$BEFORE" ] || { echo "FAIL: family 40 is missing"; exit 1; }

# unchanged <description>: the stored columns other than the wedding date are the same.
unchanged() {
    if [ "$(other_columns 40)" = "$BEFORE" ]; then pass "$1"; else fail "$1"; fi
}

patch_family 40 '{"weddingDate": "2015-09-12"}'
status_is 'PATCH a new wedding date: 200' 200
families
ok 'read back: the new wedding date' '.items[] | select(.id == 40) | .weddingDate == "2015-09-12"'
unchanged 'PATCH of the date: the other fields are unchanged'

patch_family 40 '{"weddingDate": null}'
status_is 'PATCH a null wedding date: 200' 200
families
ok 'read back: null' '.items[] | select(.id == 40) | has("weddingDate") and .weddingDate == null'
unchanged 'PATCH of null: the other fields are unchanged'

wedding 40 2008-06-21
patch_family 40 '{"weddingDate": "2015-02-30"}'
status_is 'PATCH an impossible date: 422' 422
ok 'the error names weddingDate' '.success == false and (.fields | keys) == ["weddingDate"]'
ok 'the error does not carry the received value' 'tostring | contains("2015-02-30") | not'
if [ "$(stored_wedding 40)" = "2008-06-21" ]; then
    pass 'the stored date is unchanged after the refusal'
else
    fail 'the stored date is unchanged after the refusal'
fi
unchanged 'the refused PATCH changes no other field'

echo "all scenarios passed ($PASSED checks)"
