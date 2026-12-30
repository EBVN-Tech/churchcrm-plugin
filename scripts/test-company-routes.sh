#!/usr/bin/env bash
# Behavior tests for GET /companies.
#
#   scripts/test-company-routes.sh seed    # once, on a fresh instance: fictional accounts and records
#   scripts/test-company-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance (for
# example a local Docker one) with the custom-routes plugin enabled. It writes to
# the database: the plugin settings, the security of the family custom fields, a
# duplicated field, and the family field table is renamed for a moment.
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

sql() { eval "$CRM_SQL"; }

seed() {
    sql <<'SQL'
-- Fictional data only.
-- Family fields: c1 external ID, c2 company, c3 registration number, c4 legal form
-- (drop-down, list 100), c5 email, c6 legal form as free text. Column types as ChurchCRM adds them.
ALTER TABLE person_custom ADD COLUMN c1 varchar(50) NULL;
ALTER TABLE family_custom ADD COLUMN c1 varchar(50) NULL, ADD COLUMN c2 enum('false','true') NULL,
    ADD COLUMN c3 varchar(50) NULL, ADD COLUMN c4 tinyint(4) NULL, ADD COLUMN c5 varchar(100) NULL,
    ADD COLUMN c6 varchar(50) NULL;
INSERT INTO person_custom_master (custom_Order, custom_Field, custom_Name, custom_Special, custom_FieldSec, type_ID)
    VALUES (1, 'c1', 'ext-id', NULL, 2, 3);
INSERT INTO family_custom_master (fam_custom_Order, fam_custom_Field, fam_custom_Name, fam_custom_Special, fam_custom_FieldSec, type_ID) VALUES
    (1, 'c1', 'ext-id', NULL, 2, 3), (2, 'c2', 'is-company', NULL, 1, 1), (3, 'c3', 'SIREN-ou-RNA', NULL, 1, 3),
    (4, 'c4', 'forme-juridique', 100, 1, 12), (5, 'c5', 'company-email', NULL, 1, 4), (6, 'c6', 'legal-form-text', NULL, 1, 3);
INSERT INTO list_lst (lst_ID, lst_OptionID, lst_OptionSequence, lst_OptionName) VALUES
    (100, 1, 1, 'SARL'), (100, 2, 2, 'Association loi 1901');
-- Names in the reverse order of the ids, to tell the two sorts apart.
-- 10: company with every field and no member. 11: company with members and empty fields.
-- 12: deactivated company. 13: company field false. 14: company field empty. 15: no field at all.
INSERT INTO family_fam (fam_ID, fam_Name, fam_Address1, fam_Address2, fam_Zip, fam_City, fam_Envelope, fam_DateEntered, fam_DateDeactivated) VALUES
    (10, 'Zeta Works', '12 Example Street', 'Building B', '00000', 'Exampletown', 310, NOW(), NULL),
    (11, 'Example Bakery', '', NULL, '', '', 0, NOW(), NULL),
    (12, 'Closed Company', '1 Old Road', NULL, '00001', 'Oldtown', 312, NOW(), '2026-01-05'),
    (13, 'Donor Household', '', NULL, '', '', 313, NOW(), NULL),
    (14, 'Blank Household', '', NULL, '', '', 0, NOW(), NULL),
    (15, 'Bare Household', '', NULL, '', '', 0, NOW(), NULL);
INSERT INTO family_custom (fam_ID, c2, c3, c4, c5, c6) VALUES
    (10, 'true', '123456789', 1, 'contact@zeta.example', 'Cooperative'),
    (11, 'true', '', 2, NULL, ''),
    (12, 'true', NULL, 9, NULL, NULL),
    (13, 'false', '987654321', 1, 'household@example.test', NULL),
    (14, NULL, '987654322', 1, NULL, NULL);
-- 2: Finance account. 3: no Finance. 4: excluded group. Family 11: active, inactive and excluded members.
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered, per_DateDeactivated) VALUES
    (2, 'Svc', 'Finance', DEFAULT, 0, 1, NOW(), NULL), (3, 'Svc', 'Nofinance', DEFAULT, 0, 1, NOW(), NULL),
    (4, 'Tech', 'Account', 11, 1, 1, NOW(), NULL), (5, 'Alice', 'Member', 11, 1, 1, NOW(), NULL),
    (6, 'Ian', 'Inactive', 11, 3, 1, NOW(), '2026-02-01'), (7, 'Bob', 'Donor', 13, 1, 1, NOW(), NULL);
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
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES
    ('plugin.custom-routes.enabled', '1'),
    ('plugin.custom-routes.excludedGroupName', 'Technical accounts')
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

# setting <plugin setting> <value>
setting() {
    sql <<<"INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('plugin.custom-routes.$1', '$2') ON DUPLICATE KEY UPDATE cfg_value = VALUES(cfg_value)" || { echo "FAIL: cannot set $1"; exit 1; }
}
all_settings() {
    setting familyCompanyField is-company
    setting familyRegistrationField SIREN-ou-RNA
    setting familyLegalFormField forme-juridique
    setting familyEmailField company-email
}
# security <field code> <custom_FieldSec: 1 all, 2 admin>
security() {
    sql <<<"UPDATE family_custom_master SET fam_custom_FieldSec = $2 WHERE fam_custom_Field = '$1'" || { echo "FAIL: cannot set the security of $1"; exit 1; }
}
# A second field with the name of the given one (same column: only the name matters).
duplicate_field() {
    sql <<<"INSERT INTO family_custom_master (fam_custom_Order, fam_custom_Field, fam_custom_Name, fam_custom_Special, fam_custom_FieldSec, type_ID)
        SELECT 9, 'c9', fam_custom_Name, fam_custom_Special, fam_custom_FieldSec, type_ID FROM family_custom_master WHERE fam_custom_Field = '$1'" || { echo "FAIL: cannot duplicate $1"; exit 1; }
}
remove_duplicate() { sql <<<"DELETE FROM family_custom_master WHERE fam_custom_Field = 'c9'" || { echo "FAIL: cannot remove the duplicate"; exit 1; }; }
restore_field_table() {
    sql <<<"RENAME TABLE IF EXISTS kl301_master_aside TO family_custom_master" >/dev/null 2>&1
}
trap restore_field_table EXIT

restore_field_table
remove_duplicate
for code in c2 c3 c4 c5 c6; do security "$code" 1; done
all_settings
# Person envelope numbers off: a company number is read from its family anyway.
sql <<<"DELETE FROM config_cfg WHERE cfg_name IN ('bUseDonationEnvelopes', 'bPersonEnvelopeNumbers');
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('bUseDonationEnvelopes', '0'), ('bPersonEnvelopeNumbers', '0')" || { echo "FAIL: cannot turn envelopes off"; exit 1; }

# --- The companies ------------------------------------------------------------
companies
status_is 'GET /companies answers 200' 200
ok 'every family whose company field is true, sorted by id, with every field' \
    '. == {success: true, unavailableFields: [], companies: [
        {id: 10, name: "Zeta Works", address1: "12 Example Street", address2: "Building B", zip: "00000", city: "Exampletown",
         active: true, memberCount: 0, envelope: 310, registrationNumber: "123456789", legalForm: "SARL", email: "contact@zeta.example"},
        {id: 11, name: "Example Bakery", address1: null, address2: null, zip: null, city: null,
         active: true, memberCount: 3, envelope: null, registrationNumber: null, legalForm: "Association loi 1901", email: null},
        {id: 12, name: "Closed Company", address1: "1 Old Road", address2: null, zip: "00001", city: "Oldtown",
         active: false, memberCount: 0, envelope: 312, registrationNumber: null, legalForm: null, email: null}]}'
ok 'a family whose company field is false, empty or absent is not returned' \
    '[.companies[].id] | (index(13) == null) and (index(14) == null) and (index(15) == null)'
ok 'a deactivated company is returned with active false' '.companies[] | select(.id == 12) | .active == false'
ok 'memberCount counts every person, inactive and excluded group included' '.companies[] | select(.id == 11) | .memberCount == 3'
ok 'envelope is null without a number' '.companies[] | select(.id == 11) | has("envelope") and .envelope == null'
ok 'the number is returned while person envelope numbers are off' '.companies[] | select(.id == 10) | .envelope == 310'
ok 'a drop-down legal form is returned as the label of its option' '.companies[] | select(.id == 10) | .legalForm == "SARL"'
ok 'an empty field is null' '.companies[] | select(.id == 11) | .registrationNumber == null and .email == null'

setting familyLegalFormField legal-form-text
companies
ok 'a text legal form is returned as its text' \
    '.unavailableFields == [] and [.companies[].legalForm] == ["Cooperative", null, null]'
all_settings

# --- Fields that cannot be used -----------------------------------------------
# unusable <description> <field key>
unusable() {
    companies
    status_is "$1: 200" 200
    ok "$1: $2 is listed in unavailableFields and is null everywhere" \
        '.unavailableFields == ["'"$2"'"] and (.companies | length) == 3 and all(.companies[]; has("'"$2"'") and .["'"$2"'"] == null)'
}
# Each optional field: plugin setting, response key, field code.
for spec in familyRegistrationField:registrationNumber:c3 familyLegalFormField:legalForm:c4 familyEmailField:email:c5; do
    IFS=: read -r name key code <<<"$spec"
    setting "$name" ''
    unusable "$key not set" "$key"
    setting "$name" 'zz-missing-field'
    unusable "$key not found" "$key"
    all_settings
    duplicate_field "$code"
    unusable "$key duplicated" "$key"
    remove_duplicate
    security "$code" 2
    unusable "$key forbidden to the account" "$key"
    security "$code" 1
done

security c3 2
companies
ok 'the value of a forbidden field is nowhere in the response' '(tostring | contains("123456789")) | not'
security c3 1
for code in c5 c4 c3; do security "$code" 2; done
companies
ok 'several unavailable fields are listed in a fixed order' \
    '.unavailableFields == ["registrationNumber", "legalForm", "email"]'
for code in c3 c4 c5; do security "$code" 1; done

# --- Without a usable company field -------------------------------------------
# no_company <description>
no_company() {
    companies
    status_is "$1: 200" 200
    ok "$1: no company, company listed in unavailableFields" \
        '. == {success: true, unavailableFields: ["company"], companies: []}'
}
setting familyCompanyField ''
no_company 'company field not set'
setting familyCompanyField 'zz-missing-field'
no_company 'company field not found'
setting familyCompanyField 'SIREN-ou-RNA'
no_company 'company field that is not true / false'
all_settings
duplicate_field c2
no_company 'company field duplicated'
remove_duplicate
security c2 2
no_company 'company field forbidden to the account'
for code in c3 c4 c5; do security "$code" 2; done
companies
ok 'every field forbidden: the four keys in order' \
    '. == {success: true, unavailableFields: ["company", "registrationNumber", "legalForm", "email"], companies: []}'
for code in c2 c3 c4 c5; do security "$code" 1; done

# --- Finance permission -------------------------------------------------------
get "$NOFIN_KEY" '/companies'
status_is 'without the Finance permission: 403' 403
ok 'the refusal carries no data' '. == {success: false, error: "Finance permission required"}'
# With the field table away, any read of the fields fails: a 403 shows nothing was read.
sql <<<"RENAME TABLE family_custom_master TO kl301_master_aside" || { echo "FAIL: cannot rename the field table"; exit 1; }
companies
status_is 'field table away: a Finance account gets 500' 500
get "$NOFIN_KEY" '/companies'
status_is 'without the Finance permission: 403 before any read' 403
restore_field_table

# --- GET /ping ----------------------------------------------------------------
for name in familyCompanyField familyRegistrationField familyLegalFormField familyEmailField; do
    sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'plugin.custom-routes.$name'" || { echo "FAIL: cannot remove $name"; exit 1; }
done
get "$FIN_KEY" '/ping'
ok 'ping without the company settings: configured, no configuration error' \
    '.configured == true and .configurationError == null'
companies
ok 'no company setting at all: the four keys are unavailable' \
    '. == {success: true, unavailableFields: ["company", "registrationNumber", "legalForm", "email"], companies: []}'
setting familyCompanyField 'zz-missing-field'
get "$FIN_KEY" '/ping'
ok 'ping with a company setting that names no field: unchanged' '.configured == true and .configurationError == null'
all_settings

# --- No value in the log ------------------------------------------------------
LOG="$(eval "$CRM_LOG" 2>/dev/null)"
if [ -z "$LOG" ]; then
    STATUS='-'; BODY='CRM_LOG printed nothing'; fail 'the ChurchCRM log can be read'
fi
for secret in 123456789 'contact@zeta.example' 'Zeta Works' '12 Example Street' 'zz-missing-field'; do
    if printf '%s' "$LOG" | grep -qF -- "$secret"; then
        STATUS='-'; BODY="the log contains a value: $secret"; fail 'no company value in the log'
    fi
done
pass 'no company value in the log'

echo "all scenarios passed ($PASSED checks)"
