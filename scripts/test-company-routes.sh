#!/usr/bin/env bash
# Behavior tests for GET /companies and GET /church.
#
#   scripts/test-company-routes.sh seed    # once, on a fresh instance: fictional accounts and records
#   scripts/test-company-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance (for
# example a local Docker one) with the custom-routes plugin enabled. It writes to
# the database: the plugin settings, the classification list (its table is renamed
# for a moment), the church tax ID and the person envelope settings.
# "seed" expects a fresh database, not one seeded by another test script.
#
# Environment:
#   CRM_URL      base URL of the instance, without a trailing slash
#   FIN_KEY      API key of an account WITH the Finance permission
#   NOFIN_KEY    API key of an account WITHOUT it
#   CRM_SQL      command that reads SQL on stdin, for example
#                'docker exec -i <db container> mariadb -N -u<user> -p<password> <database>'
#   CRM_LOG      command that prints ChurchCRM's log, for example
#                'docker exec <app container> sh -c "cat /var/www/html/logs/*.log"'
#
# The accounts and records must be those created by "seed".
#
# One scenario per acceptance criterion; the script stops at the first failure.
set -uo pipefail

: "${CRM_URL:?CRM_URL is required}"
: "${CRM_SQL:?CRM_SQL is required}"

# Every statement is sent as UTF-8: labels carry accents.
sql() { { echo 'SET NAMES utf8mb4;'; cat; } | eval "$CRM_SQL"; }

seed() {
    sql <<'SQL'
-- Fictional data only.
-- External ID fields (for /ping), and the True / False family field that marked a company before.
ALTER TABLE person_custom ADD COLUMN c1 varchar(50) NULL;
ALTER TABLE family_custom ADD COLUMN c1 varchar(50) NULL, ADD COLUMN c2 enum('false','true') NULL;
INSERT INTO person_custom_master (custom_Order, custom_Field, custom_Name, custom_Special, custom_FieldSec, type_ID)
    VALUES (1, 'c1', 'ext-id', NULL, 2, 3);
INSERT INTO family_custom_master (fam_custom_Order, fam_custom_Field, fam_custom_Name, fam_custom_Special, fam_custom_FieldSec, type_ID) VALUES
    (1, 'c1', 'ext-id', NULL, 2, 3), (2, 'c2', 'is-company', NULL, 1, 1);
-- List 1 holds the classifications. 20: companies. 21 and 22: the same label twice.
-- 23: nobody has it. List 100 is another list: one label only it has, and the company label.
INSERT INTO list_lst (lst_ID, lst_OptionID, lst_OptionSequence, lst_OptionName) VALUES
    (1, 20, 20, 'Société'), (1, 21, 21, 'Twin'), (1, 22, 22, 'Twin'), (1, 23, 23, 'Unused status'),
    (100, 1, 1, 'Only elsewhere'), (100, 2, 2, 'Société');
INSERT INTO family_fam (fam_ID, fam_Name, fam_Address1, fam_Address2, fam_Zip, fam_City, fam_Envelope, fam_DateEntered) VALUES
    (30, 'Old Family Company', '9 Family Road', 'Floor 2', '00009', 'Familytown', 330, NOW()),
    (31, 'Member Household', '8 Household Lane', 'Flat 1', '00008', 'Housetown', 0, NOW());
INSERT INTO family_custom (fam_ID, c2) VALUES (30, 'true');
-- 2: Finance account. 3: no Finance. 4: excluded group, with the company classification.
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_cls_ID, per_DateEntered) VALUES
    (2, 'Svc', 'Finance', 0, 1, NOW()), (3, 'Svc', 'Nofinance', 0, 1, NOW()), (4, 'Tech', 'Account', 0, 20, NOW()),
    (5, 'Alice', 'Member', 31, 1, NOW()), (6, 'Nora', 'Unclassified', 0, 0, NOW()),
    (7, 'Twin', 'First', 0, 21, NOW()), (8, 'Twin', 'Second', 0, 22, NOW());
-- Companies, names in the reverse order of the ids. First name: company name; middle name:
-- registration number; last name: legal form.
-- 10: every value. 11: in a household with an address, none of its own. 12: deactivated.
-- 13: padded and blank values. 14: no name.
INSERT INTO person_per (per_ID, per_FirstName, per_MiddleName, per_LastName, per_Address1, per_Address2, per_Zip, per_City,
    per_Email, per_Envelope, per_fam_ID, per_cls_ID, per_DateEntered, per_DateDeactivated) VALUES
    (14, NULL, ' 999999999 ', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, 20, NOW(), NULL),
    (10, 'Zeta Works', '123456789', 'SARL', '12 Example Street', 'Building B', '00000', 'Exampletown',
     'contact@zeta.example', 310, 0, 20, NOW(), NULL),
    (11, 'Example Bakery', NULL, 'Association', NULL, '', NULL, '', NULL, NULL, 31, 20, NOW(), NULL),
    (12, 'Closed Company', '', 'SAS', '1 Old Road', NULL, '00001', 'Oldtown', NULL, 0, 0, 20, NOW(), '2026-01-05'),
    (13, '  Padded Company  ', '   ', '', '  ', ' 2 Padded Way ', ' 00003 ', '   ', '   ', 313, 0, 20, NOW(), NULL);
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_Finance, usr_AddRecords, usr_EditRecords, usr_NeedPasswordChange)
    VALUES (2, 'svc-fin', 'kl301-fin-key', 1, 1, 1, 0), (3, 'svc-nofin', 'kl301-nofin-key', 0, 1, 1, 0);
-- Since ChurchCRM 7.9.1 the column holds the SHA-256 of the key.
SET @hash = IF((SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = DATABASE()
    AND table_name = 'user_usr' AND column_name = 'usr_apiKeyPrefix') = 0, 'DO 0',
    'UPDATE user_usr SET usr_apiKey = SHA2(usr_apiKey, 256) WHERE usr_per_ID IN (2, 3)');
PREPARE hash_keys FROM @hash;
EXECUTE hash_keys;
INSERT INTO group_grp (grp_ID, grp_Name, grp_Type, grp_RoleListID) VALUES (1, 'Technical accounts', 0, 0);
INSERT INTO person2group2role_p2g2r (p2g2r_per_ID, p2g2r_grp_ID, p2g2r_rle_ID) VALUES (4, 1, 1);
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('plugin.custom-routes.enabled', '1')
    ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value);
SQL
}

if [ "${1:-}" = "seed" ]; then
    seed && echo "seeded"
    exit $?
fi

: "${FIN_KEY:?FIN_KEY is required}"
: "${NOFIN_KEY:?NOFIN_KEY is required}"
: "${CRM_LOG:?CRM_LOG is required}"

STATUS=''
BODY=''
# get <key> <path>: sets STATUS and BODY.
get() {
    local out
    out="$(curl -sS -m 40 -w '\n%{http_code}' -H "x-api-key: $1" "$CRM_URL/plugins/custom-routes$2")" || { echo "FAIL: curl error on $2"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}
companies() { get "$FIN_KEY" '/companies'; }
church() { get "$FIN_KEY" '/church'; }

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

# config <config_cfg name> <value>
config() {
    sql <<<"INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('$1', '$2') ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value);" || { echo "FAIL: cannot set $1"; exit 1; }
}
unset_config() {
    sql <<<"DELETE FROM config_cfg WHERE cfg_name = '$1';" || { echo "FAIL: cannot remove $1"; exit 1; }
}
# setting <plugin setting> <value>
setting() { config "plugin.custom-routes.$1" "$2"; }
classification() { setting companyClassificationName "$1"; }

restore_list_table() { sql <<<"RENAME TABLE IF EXISTS kl316_list_aside TO list_lst;" >/dev/null 2>&1; }
trap restore_list_table EXIT
restore_list_table

classification 'Société'
setting excludedGroupName 'Technical accounts'
config bUseDonationEnvelopes 0
config bPersonEnvelopeNumbers 0

# --- The companies ------------------------------------------------------------
companies
status_is 'GET /companies answers 200' 200
ok 'every person with the company classification, sorted by id, with every value' \
    '. == {success: true, unavailableFields: [], companies: [
        {id: 10, name: "Zeta Works", address1: "12 Example Street", address2: "Building B", zip: "00000", city: "Exampletown",
         active: true, envelope: 310, registrationNumber: "123456789", legalForm: "SARL", email: "contact@zeta.example"},
        {id: 11, name: "Example Bakery", address1: null, address2: null, zip: null, city: null,
         active: true, envelope: null, registrationNumber: null, legalForm: "Association", email: null},
        {id: 12, name: "Closed Company", address1: "1 Old Road", address2: null, zip: "00001", city: "Oldtown",
         active: false, envelope: null, registrationNumber: null, legalForm: "SAS", email: null},
        {id: 13, name: "Padded Company", address1: null, address2: "2 Padded Way", zip: "00003", city: null,
         active: true, envelope: 313, registrationNumber: null, legalForm: null, email: null},
        {id: 14, name: null, address1: null, address2: null, zip: null, city: null,
         active: true, envelope: null, registrationNumber: "999999999", legalForm: null, email: null}]}'
ok 'a person with another classification or none is absent' \
    '[.companies[].id] | (index(5) == null) and (index(6) == null) and (index(7) == null) and length == 5'
ok 'each company has exactly the documented keys, without memberCount' \
    '[.companies[] | keys] | unique == [["active", "address1", "address2", "city", "email", "envelope", "id", "legalForm", "name", "registrationNumber", "zip"]]'
ok 'a deactivated person is returned with active false' '.companies[] | select(.id == 12) | .active == false'
ok 'no family is returned, even one flagged as a company with an envelope number' \
    '(.companies | length) == 5 and all(.companies[]; .name != "Old Family Company" and .envelope != 330)'
ok 'address and email come from the person, never from its family' \
    '.companies[] | select(.id == 11) | .address1 == null and .address2 == null and .zip == null and .city == null and .email == null'
ok 'text is trimmed, a blank value is null' \
    '.companies[] | select(.id == 13) | .name == "Padded Company" and .zip == "00003" and .address1 == null and .city == null and .registrationNumber == null'
ok 'a NULL name is null' '.companies[] | select(.id == 14) | has("name") and .name == null'
ok 'envelope is null when the number is absent or 0' '[.companies[] | select(.id == 11 or .id == 12) | .envelope] == [null, null]'
ok 'the number is returned while person envelope numbers are off' '.companies[] | select(.id == 10) | .envelope == 310'
ok 'a member of the excluded group is not returned' '[.companies[].id] | length == 5 and index(4) == null'

classification '  Société  '
companies
ok 'the setting is trimmed' '.unavailableFields == [] and [.companies[].id] == [10, 11, 12, 13, 14]'

# --- Without a usable classification ------------------------------------------
# no_company <description>
no_company() {
    companies
    status_is "$1: 200" 200
    ok "$1: no company, company listed in unavailableFields" \
        '. == {success: true, unavailableFields: ["company"], companies: []}'
}
unset_config plugin.custom-routes.companyClassificationName
no_company 'setting absent'
classification ''
no_company 'setting empty'
classification '   '
no_company 'setting with only spaces'
classification 'zz-unknown-label'
no_company 'no classification has the label'
classification 'société'
no_company 'label that differs by case'
classification 'Societe'
no_company 'label that differs by accent'
classification 'Only elsewhere'
no_company 'label that exists only in another list'
classification 'Twin'
no_company 'label that two classifications have'

classification 'Unused status'
companies
status_is 'a label that nobody has: 200' 200
ok 'a label that nobody has: nothing unavailable, no company' '. == {success: true, unavailableFields: [], companies: []}'

# --- Excluded group not found -------------------------------------------------
setting excludedGroupName 'zz-missing-group'
for label in 'Société' ''; do
    classification "$label"
    companies
    status_is "excluded group not found, company setting '$label': 503" 503
    ok "excluded group not found, company setting '$label': no data" \
        '.success == false and (.error | contains("Excluded group")) and (has("companies") | not)'
    get "$NOFIN_KEY" '/companies'
    status_is "without the Finance permission, excluded group not found, company setting '$label': 403" 403
    ok 'the permission is checked before the excluded group' '. == {success: false, error: "Finance permission required"}'
done
setting excludedGroupName 'Technical accounts'

# --- Finance permission -------------------------------------------------------
classification 'Société'
get "$NOFIN_KEY" '/companies'
status_is 'without the Finance permission: 403' 403
ok 'the refusal carries no data' '. == {success: false, error: "Finance permission required"}'

# --- GET /church --------------------------------------------------------------
config sChurchTaxId '  TAXID-000-42  '
church
status_is 'GET /church answers 200' 200
ok 'the tax ID, trimmed, and nothing else' '. == {success: true, taxId: "TAXID-000-42"}'

get "$NOFIN_KEY" '/church'
status_is 'GET /church without the Finance permission: 403' 403
ok 'GET /church refusal carries no tax ID' '. == {success: false, error: "Finance permission required"}'

# no_tax_id <description>
no_tax_id() {
    church
    status_is "$1: 200" 200
    ok "$1: taxId is null" '. == {success: true, taxId: null}'
}
config sChurchTaxId ''
no_tax_id 'empty tax ID'
config sChurchTaxId '   '
no_tax_id 'tax ID with only spaces'
unset_config sChurchTaxId
no_tax_id 'tax ID without a row'

# --- GET /ping ----------------------------------------------------------------
for label in '' 'Société' 'zz-unknown-label'; do
    classification "$label"
    get "$FIN_KEY" '/ping'
    ok "ping, company setting '$label': configured, no configuration error" \
        '.configured == true and .configurationError == null'
done

# --- plugin.json --------------------------------------------------------------
STATUS='-'
BODY="$(cat "$(dirname "$0")/../plugins/custom-routes/plugin.json")"
ok 'plugin.json declares these settings only' \
    '[.settings[].key] == ["personExternalIdField", "familyExternalIdField", "excludedGroupName", "companyClassificationName"]'
ok 'the company setting is an optional text' \
    '.settings[] | select(.key == "companyClassificationName") | .type == "text" and .required == false'

# --- No value in the log ------------------------------------------------------
# One internal error on purpose, so that there is a log entry to read.
classification 'Société'
sql <<<"RENAME TABLE list_lst TO kl316_list_aside;" || { echo "FAIL: cannot rename the list table"; exit 1; }
companies
status_is 'classification list away: 500' 500
restore_list_table
LOG="$(eval "$CRM_LOG" 2>/dev/null)"
# Here-strings, not pipes: under pipefail, grep -q leaving early breaks the pipe and hides a match.
if grep -qF 'custom-routes: internal error' <<<"$LOG"; then
    pass 'the ChurchCRM log holds the internal error'
else
    STATUS='-'; BODY='CRM_LOG does not show the internal error'; fail 'the ChurchCRM log can be read'
fi
for secret in 123456789 999999999 'contact@zeta.example' 'Zeta Works' '12 Example Street' TAXID-000-42 \
    'Example Bakery' 'Closed Company' 'Exampletown' 'Société' 'société' 'Societe' 'zz-unknown-label' 'Unused status' \
    'Only elsewhere' 'Twin' 'Technical accounts' 'zz-missing-group'; do
    if grep -qF -- "$secret" <<<"$LOG"; then
        STATUS='-'; BODY="the log contains a value: $secret"; fail 'no company value, tax ID or setting value in the log'
    fi
done
pass 'no company value, tax ID or setting value in the log'

echo "all scenarios passed ($PASSED checks)"
