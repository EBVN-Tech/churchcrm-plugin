#!/usr/bin/env bash
# Behavior tests for GET /pledges.
#
#   scripts/test-pledge-routes.sh seed    # once: fictional accounts, persons, funds
#   scripts/test-pledge-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance
# (for example a local Docker one) with the custom-routes plugin enabled. It writes to the
# database: "seed" adds records, a run replaces every pledge and payment, changes the
# iFYMonth setting (removed at the end) and renames a column of pledge_plg for one request.
#
# Environment:
#   CRM_URL      base URL of the instance, without a trailing slash
#   FIN_KEY      API key of an account WITH the Finance permission ("seed": kl406-fin-key)
#   NOFIN_KEY    API key of an account WITHOUT it ("seed": kl406-nofin-key)
#   CRM_SQL      command that reads SQL on stdin, for example
#                'docker exec -i <db container> mariadb -u<user> -p<password> <database>'
#   CRM_LOG      command that prints ChurchCRM's log, for example
#                'docker exec <app container> sh -c "cat /var/www/html/logs/*.log"'
#
# One scenario per acceptance criterion; the script stops at the first failure.
set -uo pipefail

: "${CRM_URL:?CRM_URL is required}"
: "${CRM_SQL:?CRM_SQL is required}"

sql() { eval "$CRM_SQL"; }

seed() {
    sql <<'SQL'
-- Fictional data only.
INSERT INTO family_fam (fam_ID, fam_Name, fam_DateEntered) VALUES (1, 'Zzfamily One', NOW()), (2, 'Zzfamily Two', NOW());
-- DEFAULT is "no family" (0 before ChurchCRM 7.9.3, NULL since).
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered) VALUES
    (2, 'Svc', 'Finance', DEFAULT, 0, 1, NOW()), (3, 'Svc', 'Nofinance', DEFAULT, 0, 1, NOW()),
    (5, 'Zzalice', 'Donor', 1, 1, 1, NOW()), (6, 'Zzbob', 'Donor', 1, 2, 1, NOW()),
    (9, 'Zzerin', 'Solo', DEFAULT, 0, 1, NOW()), (10, 'Zzfinn', 'Solo', DEFAULT, 0, 1, NOW());
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_Finance, usr_AddRecords, usr_EditRecords, usr_NeedPasswordChange)
    VALUES (2, 'svc-fin', 'kl406-fin-key', 1, 1, 1, 0), (3, 'svc-nofin', 'kl406-nofin-key', 0, 1, 1, 0);
-- Since ChurchCRM 7.9.1 the column holds the SHA-256 of the key.
SET @hash = IF((SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = DATABASE()
    AND table_name = 'user_usr' AND column_name = 'usr_apiKeyPrefix') = 0, 'DO 0',
    'UPDATE user_usr SET usr_apiKey = SHA2(usr_apiKey, 256) WHERE usr_per_ID IN (2, 3)');
PREPARE hash_keys FROM @hash;
EXECUTE hash_keys;
UPDATE donationfund_fun SET fun_Name = 'General' WHERE fun_ID = 1;
INSERT INTO donationfund_fun (fun_ID, fun_Active, fun_Name, fun_Description, fun_Order)
    VALUES (2, 'true', 'Missions', '', 2), (3, 'false', 'Archive', '', 3);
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

# Distinctive values, to prove they never reach an error or the log.
SECRET_AMOUNT='7319.29'
SECRET_KEY='zzsecretkey406'
SECRET_COMMENT='zz-secret-comment-406'
BAD_YEAR='zzbadyear406'

# Fiscal year ID = calendar year - 1996 when the fiscal year starts in January:
# 28 = 2024, 29 = 2025, 30 = 2026, 31 = 2027.
# Funds promised for 2026: 1 and 2. Fund 3 is promised in 2024 and 2027 only.
seed_rows() {
    sql <<SQL
DELETE FROM pledge_plg;
DELETE FROM config_cfg WHERE cfg_name = 'iFYMonth';
INSERT INTO pledge_plg (plg_plgID, plg_FamID, plg_PerID, plg_FYID, plg_date, plg_amount, plg_method, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey) VALUES
-- One pledge over two funds, then: a person without family dated in 2025 but of fiscal year 2026,
-- a second person without family with two rows for one fund, a family pledge without person.
 (101, 1,    5,    30, '2026-01-15', $SECRET_AMOUNT, 'CASH', '$SECRET_COMMENT', 'Pledge', 1, 0, '$SECRET_KEY'),
 (102, 1,    5,    30, '2026-01-15', 50.50,   'CASH', '', 'Pledge', 2, 0, '$SECRET_KEY'),
 (103, NULL, 9,    30, '2025-12-31', 120,     'CASH', '', 'Pledge', 1, 0, 'k-erin'),
 (104, NULL, 10,   30, '2026-02-01', 0.10,    'CASH', '', 'Pledge', 1, 0, 'k-finn'),
 (105, NULL, 10,   30, '2026-02-01', 0.20,    'CASH', '', 'Pledge', 1, 0, 'k-finn'),
 (106, 2,    NULL, 30, '2026-03-01', 10,      'CASH', '', 'Pledge', 1, 0, 'k-fam'),
-- Pledges of other fiscal years, one of them dated in 2026.
 (107, 1,    5,    28, '2024-06-01', 10,      'CASH', '', 'Pledge', 3, 0, 'k-2024'),
 (108, 1,    5,    31, '2026-12-20', 10,      'CASH', '', 'Pledge', 3, 0, 'k-2027'),
-- Payments of fiscal year 2026 to funds 1 and 2.
 (201, 1,    5,    30, '2026-01-10', 0.10,    'CASH', '', 'Payment', 1, 0, 'g1'),
 (202, 1,    5,    30, '2026-02-10', 0.20,    'CASH', '', 'Payment', 1, 0, 'g2'),
 (203, 1,    5,    30, '2026-03-10', 100,     'CASH', '', 'Payment', 1, 0, 'g3'),
 (204, 1,    5,    30, '2027-01-02', 1,       'CASH', '', 'Payment', 1, 0, 'g4'),
 (205, 1,    5,    30, '2026-03-10', 61.37,   'CASH', '', 'Payment', 2, 0, 'g3'),
 (206, 1,    6,    30, '2026-04-01', 5,       'CASH', '', 'Payment', 1, 0, 'g5'),
 (207, NULL, 9,    30, '2026-04-01', 40,      'CASH', '', 'Payment', 1, 0, 'g6'),
 (208, NULL, 9,    30, '2026-05-01', 2,       'CASH', '', 'Payment', 1, 0, 'g7'),
 (209, NULL, 10,   30, '2026-05-01', 7,       'CASH', '', 'Payment', 1, 0, 'g8'),
 (210, 2,    NULL, 30, '2026-05-01', 8,       'CASH', '', 'Payment', 1, 0, 'g9'),
 (211, NULL, NULL, 30, '2026-05-01', 3,       'CASH', '', 'Payment', 1, 0, 'g10'),
-- Another fiscal year (dated in 2026), and a fund not promised for 2026.
 (212, 1,    5,    29, '2026-01-01', 500,     'CASH', '', 'Payment', 1, 0, 'g11'),
 (213, 1,    5,    30, '2026-06-01', 900,     'CASH', '', 'Payment', 3, 0, 'g12'),
-- A payment older than any pledge, and one in a year without pledges.
 (214, 1,    5,    27, '2023-06-01', 12,      'CASH', '', 'Payment', 1, 0, 'g13'),
 (215, 1,    5,    29, '2025-06-01', 12,      'CASH', '', 'Payment', 3, 0, 'g14');
-- Before ChurchCRM 7.9.3, "no family" and "no person" can also be stored as 0. The foreign
-- keys of 7.9.3 refuse it: IGNORE then leaves NULL.
UPDATE IGNORE pledge_plg SET plg_FamID = 0 WHERE plg_plgID IN (104, 105, 208, 209);
UPDATE IGNORE pledge_plg SET plg_PerID = 0 WHERE plg_plgID = 210;
SQL
}

STATUS=''
BODY=''
# get <key> <path>: sets STATUS and BODY.
get() {
    local out
    out="$(curl -sS -g -m 30 -w '\n%{http_code}' -H "x-api-key: $1" "$CRM_URL/plugins/custom-routes$2")" || { echo "FAIL: curl error on $2"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}

PASSED=0
fail() {
    echo "FAIL: $1"
    echo "  status: $STATUS"
    echo "  body:   ${BODY:0:900}"
    exit 1
}
# ok <description> <jq filter on BODY that must be true>
ok() {
    if [ "$(printf '%s' "$BODY" | jq -r "$2" 2>/dev/null)" = "true" ]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        fail "$1"
    fi
}
status_is() {
    if [ "$STATUS" = "$2" ]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        fail "$1 (expected status $2)"
    fi
}
# no_value <description>: BODY holds no amount, name, key or comment of the seeded rows.
no_value() {
    ok "$1" 'tostring | test("'"$SECRET_AMOUNT|$SECRET_KEY|$SECRET_COMMENT|$BAD_YEAR"'|Zz") | not'
}

seed_rows || { echo "FAIL: cannot seed pledges and payments"; exit 1; }
cleanup() { sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'iFYMonth'" >/dev/null 2>&1; }
trap cleanup EXIT

# --- Envelope and fields ---
get "$FIN_KEY" '/pledges?year=2026'
status_is 'GET /pledges?year=2026 answers 200' 200
ok 'envelope: success, year, firstYear, pledges, payments' \
    'keys == ["firstYear", "payments", "pledges", "success", "year"] and .success == true and .year == 2026'

# --- Pledges: rows of type Pledge of the fiscal year, one element per key and fund ---
ok 'pledges: one element per key and fund of the fiscal year, two for a pledge over two funds, amounts with 2 decimals' \
    '(.pledges | sort_by(.key, .fundId)) == [
        {key: "k-erin", fundId: 1, personId: 9, familyId: null, amount: "120.00", date: "2025-12-31"},
        {key: "k-fam", fundId: 1, personId: null, familyId: 2, amount: "10.00", date: "2026-03-01"},
        {key: "k-finn", fundId: 1, personId: 10, familyId: null, amount: "0.30", date: "2026-02-01"},
        {key: "'"$SECRET_KEY"'", fundId: 1, personId: 5, familyId: 1, amount: "'"$SECRET_AMOUNT"'", date: "2026-01-15"},
        {key: "'"$SECRET_KEY"'", fundId: 2, personId: 5, familyId: 1, amount: "50.50", date: "2026-01-15"}
    ]'

# --- Payments: summed by person, family and fund, promised funds of that fiscal year only ---
ok 'payments: summed by person, family and fund; other fiscal years and funds left out' \
    '(.payments | sort_by(.personId, .familyId, .fundId)) == [
        {personId: null, familyId: null, fundId: 1, amount: "3.00"},
        {personId: null, familyId: 2, fundId: 1, amount: "8.00"},
        {personId: 5, familyId: 1, fundId: 1, amount: "101.30"},
        {personId: 5, familyId: 1, fundId: 2, amount: "61.37"},
        {personId: 6, familyId: 1, fundId: 1, amount: "5.00"},
        {personId: 9, familyId: null, fundId: 1, amount: "42.00"},
        {personId: 10, familyId: null, fundId: 1, amount: "7.00"}
    ]'
ok 'donors without family are two distinct elements; an absent person or family is null, never 0' \
    '([.payments[] | select(.familyId == null and .personId != null) | .personId] | sort) == [9, 10]
        and ([.pledges[], .payments[] | .personId, .familyId] | all(. != 0))'

# --- firstYear ---
ok 'firstYear: the first year that has a pledge (older payments do not count)' '.firstYear == 2024'

get "$FIN_KEY" '/pledges?year=2025'
status_is 'a year without pledge: 200' 200
ok 'a year without pledge (it has payments): two empty lists' '.year == 2025 and .pledges == [] and .payments == [] and .firstYear == 2024'

for year in 1997 2155; do
    get "$FIN_KEY" "/pledges?year=$year"
    status_is "year=$year (bound of the range): 200" 200
done

# --- GET /payments never returns a pledge ---
get "$FIN_KEY" '/payments?from=2020-01-01'
status_is 'GET /payments answers 200' 200
ok 'GET /payments returns the payments and none of the pledges in the database' \
    '([.items[].key] | index("g1") != null) and ([.items[].key] | any(. == "'"$SECRET_KEY"'" or startswith("k-")) | not)'

# --- Year validation ---
for q in '' '?year=' "?year=$BAD_YEAR" '?year=2026.5' '?year=1996' '?year=2156' '?year=-2026' '?year=%202026' '?year[]=2026'; do
    get "$FIN_KEY" "/pledges$q"
    status_is "pledges$q: 422" 422
    ok "pledges$q: names the field" '.success == false and (.fields | keys) == ["year"]'
    no_value "pledges$q: does not repeat the value"
done
get "$FIN_KEY" '/pledges?year=1996'
ok 'year out of range: the value is not in the response' 'tostring | contains("1996") | not'

# --- Finance permission: before anything is read ---
get "$NOFIN_KEY" '/pledges?year=2026'
status_is 'without the Finance permission: 403' 403
ok 'without the Finance permission: no list' '.success == false and (has("pledges") or has("payments") or has("firstYear") | not)'
no_value '403: no value'
get "$NOFIN_KEY" "/pledges?year=$BAD_YEAR"
status_is 'without the Finance permission: 403 before the year is looked at' 403

# --- Fiscal year that does not start in January ---
sql <<<"INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('iFYMonth', '7') ON DUPLICATE KEY UPDATE cfg_value = '7'" || { echo "FAIL: cannot set iFYMonth"; exit 1; }
get "$FIN_KEY" '/pledges?year=2026'
status_is 'iFYMonth = 7: 409' 409
ok 'iFYMonth = 7: fields.fiscalYear' '.fields == {fiscalYear: "must start in January"}'
no_value '409: no value'
get "$NOFIN_KEY" '/pledges?year=2026'
status_is 'iFYMonth = 7 without the Finance permission: 403' 403
cleanup
get "$FIN_KEY" '/pledges?year=2026'
status_is 'iFYMonth back to its default: 200' 200

# --- No amount, name or key in an error or in the log ---
# A column renamed for one request makes the database fail while pledges are read.
sql <<<"ALTER TABLE pledge_plg CHANGE plg_comment plg_comment_away text" || { echo "FAIL: cannot rename a column"; exit 1; }
get "$FIN_KEY" '/pledges?year=2026'
sql <<<"ALTER TABLE pledge_plg CHANGE plg_comment_away plg_comment text" || { echo "FAIL: cannot restore the column"; exit 1; }
status_is 'database error while reading: 500' 500
ok 'database error: fixed message only' '. == {success: false, error: "Internal error"}'

LOG="$(eval "$CRM_LOG" 2>/dev/null)"
LINES="$(printf '%s\n' "$LOG" | grep -F 'custom-routes: internal error' | grep -F '/custom-routes/pledges')"
STATUS='' BODY="$LINES"
[ -n "$LINES" ] || fail 'log: the internal error is logged with its route'
PASSED=$((PASSED + 1))
echo 'ok   log: the internal error is logged with its route'
if printf '%s\n' "$LOG" | grep -qE "$SECRET_AMOUNT|$SECRET_KEY|$SECRET_COMMENT|$BAD_YEAR|Zz(family|alice|bob|erin|finn)"; then
    BODY="$(printf '%s\n' "$LOG" | grep -E "$SECRET_AMOUNT|$SECRET_KEY|$SECRET_COMMENT|$BAD_YEAR|Zz" | head -n 3)"
    fail 'log: no amount, name, key, comment or received value'
fi
PASSED=$((PASSED + 1))
echo 'ok   log: no amount, name, key, comment or received value'

# --- No pledge at all ---
sql <<<"DELETE FROM pledge_plg WHERE plg_PledgeOrPayment = 'Pledge'" || { echo "FAIL: cannot delete the pledges"; exit 1; }
get "$FIN_KEY" '/pledges?year=2026'
status_is 'no pledge at all: 200' 200
ok 'no pledge at all: firstYear is null and both lists are empty' '.firstYear == null and .pledges == [] and .payments == []'

echo "$PASSED checks passed"
