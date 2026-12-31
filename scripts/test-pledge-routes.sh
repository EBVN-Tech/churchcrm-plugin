#!/usr/bin/env bash
# Behavior tests for GET, POST and PUT /pledges and POST /pledges/delete.
#
#   scripts/test-pledge-routes.sh seed    # once: fictional accounts, persons, funds
#   scripts/test-pledge-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance
# (for example a local Docker one) with the custom-routes plugin enabled. It writes to the
# database: "seed" adds records, a run replaces every pledge and payment, changes the
# iFYMonth setting (removed at the end), renames pledge_plg or one of its columns for a
# few requests and holds named locks for about 40 seconds.
#
# The hook scenarios need the test-only probe plugin of tests/hook-probe/: copy that
# folder to plugins/community/hook-probe of the test instance. "seed" enables it.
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
    (7, 'Zzcarol', 'Donor', 2, 1, 1, NOW()), (9, 'Zzerin', 'Solo', DEFAULT, 0, 1, NOW()), (10, 'Zzfinn', 'Solo', DEFAULT, 0, 1, NOW());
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
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('plugin.custom-routes.enabled', '1'),
    ('plugin.hook-probe.enabled', '1')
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

# The table renamed: a request that read a pledge would answer 500.
sql <<<"RENAME TABLE pledge_plg TO pledge_plg_away" || { echo "FAIL: cannot rename the table"; exit 1; }
get "$NOFIN_KEY" '/pledges?year=2026'
sql <<<"RENAME TABLE pledge_plg_away TO pledge_plg" || { echo "FAIL: cannot restore the table"; exit 1; }
status_is 'GET without the Finance permission: 403 before any pledge is read' 403

# --- Fiscal year that does not start in January ---
sql <<<"INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('iFYMonth', '2') ON DUPLICATE KEY UPDATE cfg_value = '2'" || { echo "FAIL: cannot set iFYMonth"; exit 1; }
get "$FIN_KEY" '/pledges?year=2026'
status_is 'iFYMonth = 2: 409' 409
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

# =============================================================================
# POST /pledges, PUT /pledges, POST /pledges/delete
# =============================================================================

# req <method> <key> <path> <json>: sets STATUS and BODY.
req() {
    local out
    out="$(curl -sS -g -m 30 -X "$1" -w '\n%{http_code}' -H "x-api-key: $2" -H 'Content-Type: application/json' \
        --data-binary "$4" "$CRM_URL/plugins/custom-routes$3")" || { echo "FAIL: curl error on $3"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}
post() { req POST "$FIN_KEY" /pledges "$1"; }
put() { req PUT "$FIN_KEY" /pledges "$1"; }
del() { req POST "$FIN_KEY" /pledges/delete "$1"; }
# new <personId> <fundId> <year> <amount> [date]: the body of a POST.
new() { printf '{"personId":%s,"fundId":%s,"year":%s,"amount":"%s","date":"%s"}' "$1" "$2" "$3" "$4" "${5:-2026-01-15}"; }
# chg <key> <fundId> <newFundId> <amount>: the body of a PUT.
chg() { printf '{"key":"%s","fundId":%s,"newFundId":%s,"amount":"%s"}' "$1" "$2" "$3" "$4"; }
# rm_body <key> <fundId>: the body of a deletion.
rm_body() { printf '{"key":"%s","fundId":%s}' "$1" "$2"; }

# The stored rows, without ids and last edit, one line per row: key, fund, person, family,
# fiscal year, date, amount, non-deductible, comment, method, schedule, installment, first and
# last installment, check number, scan, type. "-" for none (NULL, or 0 for a person or family).
dump() {
    sql <<<"SELECT CONCAT_WS('|', plg_GroupKey, plg_fundID, IFNULL(NULLIF(plg_PerID, 0), '-'), IFNULL(NULLIF(plg_FamID, 0), '-'),
        plg_FYID, plg_date, plg_amount, plg_NonDeductible, IFNULL(plg_comment, '-'), IFNULL(plg_method, '-'),
        IFNULL(plg_schedule, '-'), IFNULL(plg_installment_amount, '-'), IFNULL(plg_first_installment, '-'),
        IFNULL(plg_last_installment, '-'), IFNULL(plg_CheckNo, '-'), IFNULL(plg_scanString, '-'), plg_PledgeOrPayment) AS line
        FROM pledge_plg WHERE ${1:-1 = 1} ORDER BY plg_GroupKey, plg_fundID, plg_plgID" | tail -n +2
}
# Every column of every row: proves that nothing at all was written.
everything() { sql <<<"SELECT * FROM pledge_plg ORDER BY plg_plgID"; }
gifts() { sql <<<"SELECT * FROM pledge_plg WHERE plg_PledgeOrPayment = 'Payment' ORDER BY plg_plgID"; }
# rows_are <description> <SQL condition> <expected dump>
rows_are() {
    local got
    got="$(dump "$2")"
    if [ "$got" = "$3" ]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        BODY="expected:"$'\n'"$3"$'\n'"got:"$'\n'"$got"
        fail "$1"
    fi
}
# same <description> <before> <after>
same() {
    if [ "$2" = "$3" ]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        fail "$1"
    fi
}
# refused <description> <status> <fields as JSON> <before>: status, fields, nothing written.
refused() {
    status_is "$1: $2" "$2"
    ok "$1: fields" ".success == false and .fields == $3"
    same "$1: nothing is written" "$4" "$(everything)"
}
# accepted <description> <status> <key>
accepted() {
    status_is "$1: $2" "$2"
    ok "$1: success and key only" 'keys == ["key", "success"] and .success == true and .key == "'"$3"'"'
}
probe_count() { eval "$CRM_LOG" 2>/dev/null | grep -cF "HOOKPROBE $1 $2 "; }

# 28 = 2024, 30 = 2026, 31 = 2027. Person 5 is in family 1 today: the pledge of key
# $SECRET_KEY was recorded in family 2.
write_rows() {
    sql <<SQL
DELETE FROM pledge_plg;
DELETE FROM config_cfg WHERE cfg_name = 'iFYMonth';
INSERT INTO pledge_plg (plg_plgID, plg_FamID, plg_PerID, plg_FYID, plg_date, plg_amount, plg_NonDeductible, plg_comment,
    plg_method, plg_schedule, plg_installment_amount, plg_first_installment, plg_last_installment, plg_scanString,
    plg_PledgeOrPayment, plg_fundID, plg_GroupKey, plg_DateLastEdited) VALUES
 (401, 2,    5,    30, '2025-11-03', 120, 30, '$SECRET_COMMENT', 'CASH', 'Monthly', 10, '2026-01-01', '2026-12-01', 'scan', 'Pledge', 1, '$SECRET_KEY', '2020-01-01'),
 (402, 2,    5,    30, '2025-11-03', 60,  5,  'other line',      'CASH', 'Monthly', 5,  '2026-01-01', '2026-12-01', 'scan', 'Pledge', 2, '$SECRET_KEY', '2020-01-01'),
 (403, 2,    NULL, 30, '2026-03-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-fam', '2020-01-01'),
 (404, 2,    NULL, 30, '2026-03-01', 11,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 2, 'k-fam2', '2020-01-01'),
 (405, NULL, 9,    30, '2026-02-01', 40,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-erin', '2020-01-01'),
 (406, 1,    6,    30, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-dup1', '2020-01-01'),
 (407, 1,    6,    30, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-dup2', '2020-01-01'),
 (408, 1,    6,    30, '2026-02-01', 12,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 2, 'k-six', '2020-01-01'),
-- Two rows for one key and fund, as ChurchCRM 7.8.0 could store them, and a third on another fund.
 (409, NULL, 10,   30, '2026-02-01', 10,  2,  'first',  NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-multi', '2020-01-01'),
 (410, NULL, 10,   30, '2026-02-01', 5,   1,  'second', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-multi', '2020-01-01'),
 (411, NULL, 10,   30, '2026-02-01', 7,   0,  '',       NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 2, 'k-multi', '2020-01-01'),
-- Keys shared by a payment, two donors, two fiscal years.
 (412, 1,    5,    30, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge',  1, 'k-mix', '2020-01-01'),
 (413, 1,    5,    30, '2026-02-01', 20,  0,  '', 'CASH', NULL, NULL, NULL, NULL, NULL, 'Payment', 2, 'k-mix', '2020-01-01'),
 (414, 1,    5,    31, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge',  1, 'k-donors', '2020-01-01'),
 (415, 1,    6,    31, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge',  2, 'k-donors', '2020-01-01'),
 (416, 1,    5,    28, '2024-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge',  1, 'k-years', '2020-01-01'),
 (417, 1,    5,    31, '2027-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge',  2, 'k-years', '2020-01-01'),
-- Pledges with neither person nor family.
 (418, NULL, NULL, 30, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-none', '2020-01-01'),
 (419, NULL, NULL, 30, '2026-02-01', 10,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 1, 'k-none2', '2020-01-01'),
 (420, NULL, NULL, 30, '2026-02-01', 20,  0,  '', NULL, NULL, NULL, NULL, NULL, NULL, 'Pledge', 2, 'k-none2', '2020-01-01'),
-- Gifts.
 (501, 1,    5,    30, '2026-01-10', 25,  0,  '', 'CASH', NULL, NULL, NULL, NULL, NULL, 'Payment', 1, 'gift-a', '2020-01-01'),
 (502, NULL, 9,    30, '2026-01-10', 26,  0,  '', 'CASH', NULL, NULL, NULL, NULL, NULL, 'Payment', 1, 'gift-b', '2020-01-01');
-- One key whose rows differ in date, method, check number and schedule, as ChurchCRM 7.8.0 could
-- store two pledges of one family entered the same day. Fiscal year 28.
INSERT INTO pledge_plg (plg_plgID, plg_FamID, plg_PerID, plg_FYID, plg_date, plg_amount, plg_NonDeductible, plg_comment,
    plg_method, plg_schedule, plg_installment_amount, plg_first_installment, plg_last_installment, plg_scanString, plg_CheckNo,
    plg_PledgeOrPayment, plg_fundID, plg_GroupKey, plg_DateLastEdited) VALUES
 (421, 2, 7, 28, '2024-01-05', 120, 0, '', 'CHECK', 'Once',      NULL, NULL,         NULL,         NULL,     11,   'Pledge', 1, 'k-differ', '2020-01-01'),
 (422, 2, 7, 28, '2024-02-06', 50,  0, '', 'CASH',  'Monthly',   5,    '2024-01-01', '2024-10-01', 'second', NULL, 'Pledge', 1, 'k-differ', '2020-01-01'),
 (423, 2, 7, 28, '2024-03-07', 200, 0, '', NULL,    'Quarterly', 50,   NULL,         NULL,         NULL,     33,   'Pledge', 2, 'k-differ', '2020-01-01');
-- The bank transfer reference exists since ChurchCRM 7.9.3.
SET @ref = IF((SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = DATABASE()
    AND table_name = 'pledge_plg' AND column_name = 'plg_TransferReference') = 0, 'DO 0',
    'UPDATE pledge_plg SET plg_TransferReference = ''zz-ref'' WHERE plg_plgID = 423');
PREPARE set_ref FROM @ref;
EXECUTE set_ref;
-- "No family" stored as 0, as before ChurchCRM 7.9.3 (refused, so left NULL, on 7.9.3).
UPDATE IGNORE pledge_plg SET plg_FamID = 0 WHERE plg_plgID IN (405, 409, 410, 411);
SQL
}

get "$FIN_KEY" '/ping'
ok 'ping: pledges is true' '.pledges == true'

write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
GIFTS_BEFORE="$(gifts)"

# --- POST: one pledge ---
post "$(new 6 3 2026 "$SECRET_AMOUNT" 2025-12-31)"
status_is 'POST: 201 (on an inactive fund)' 201
ok 'POST: success and key only' 'keys == ["key", "success"] and .success == true and (.key | length > 0)'
NEW_KEY="$(printf '%s' "$BODY" | jq -r .key)"
get "$FIN_KEY" '/pledges?year=2026'
ok 'POST: GET /pledges has the person, their family, the fund, amount, date, in the year sent' \
    '[.pledges[] | select(.key == "'"$NEW_KEY"'")] == [{key: "'"$NEW_KEY"'", fundId: 3, personId: 6, familyId: 1, amount: "'"$SECRET_AMOUNT"'", date: "2025-12-31"}]'
rows_are 'POST: one Pledge row, fiscal year of "year" even with a date of another year' "plg_GroupKey = '$NEW_KEY'" \
    "$NEW_KEY|3|6|1|30|2025-12-31|$SECRET_AMOUNT|0.00||-|-|-|-|-|-|-|Pledge"
same 'POST: the donation.received hook ran once, after the commit' 1 "$(probe_count donation.received "$NEW_KEY")"

post "$(new 9 3 2026 0.01)"
status_is 'POST by a person without family, amount 0.01: 201' 201
ERIN_KEY="$(printf '%s' "$BODY" | jq -r .key)"
get "$FIN_KEY" '/pledges?year=2026'
ok 'POST by a person without family: familyId null' \
    '[.pledges[] | select(.key == "'"$ERIN_KEY"'") | [.personId, .familyId, .amount]] == [[9, null, "0.01"]]'
post "$(new 10 3 2026 999999.99)"
status_is 'POST of 999999.99: 201' 201

# --- POST: once per person, fund and year ---
BEFORE="$(everything)"
for amount in "$SECRET_AMOUNT" 5; do
    post "$(new 6 3 2026 "$amount")"
    refused "POST again, amount $amount" 409 '{pledge: "already recorded"}' "$BEFORE"
    no_value "POST again, amount $amount: no value"
done
post "$(new 5 1 2026 5)"
refused 'POST over a pledge entered in ChurchCRM' 409 '{pledge: "already recorded"}' "$BEFORE"
post "$(new 5 3 2026 5)"
status_is 'another person of the same family, same fund and year: 201' 201
post "$(new 6 3 2027 5)"
status_is 'same person and fund, another year: 201' 201
post "$(new 7 1 2026 5)"
status_is 'a family pledge without person does not stand for a person of the family: 201' 201

# --- POST: two at once ---
for year in 2031 2032 2033 2034 2035; do
    body="$(new 7 2 "$year" 5)"
    statuses="$(for i in 1 2; do
        curl -sS -g -m 30 -o /dev/null -w '%{http_code}\n' -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
            --data-binary "$body" "$CRM_URL/plugins/custom-routes/pledges" &
    done; wait)"
    STATUS="$(printf '%s\n' "$statuses" | sort | tr '\n' ' ')" BODY=''
    same "two POST at once ($year): one 201, one 409" '201 409 ' "$STATUS"
    same "two POST at once ($year): one pledge" 1 "$(dump "plg_PerID = 7 AND plg_fundID = 2 AND plg_FYID = $((year - 1996))" | wc -l | tr -d ' ')"
done

# --- PUT: amount, fund, same key ---
write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
LINE2="$SECRET_KEY|2|5|2|30|2025-11-03|60.00|5.00|other line|CASH|Monthly|5.00|2026-01-01|2026-12-01|-|scan|Pledge"
tail1="$SECRET_COMMENT|CASH|Monthly|10.00|2026-01-01|2026-12-01|-|scan|Pledge"
put "$(chg "$SECRET_KEY" 1 1 20)"
accepted 'PUT of the amount' 200 "$SECRET_KEY"
rows_are 'PUT of the amount: nothing else changes, non-deductible part brought down to the amount' "plg_GroupKey = '$SECRET_KEY'" \
    "$SECRET_KEY|1|5|2|30|2025-11-03|20.00|20.00|$tail1"$'\n'"$LINE2"
ANNOUNCED="$(probe_count donation.received "$SECRET_KEY")"
put "$(chg "$SECRET_KEY" 1 3 250.50)"
accepted 'PUT to another fund' 200 "$SECRET_KEY"
rows_are 'PUT to another fund: donor, recorded family, year, date, comment, schedule and other funds unchanged' "plg_GroupKey = '$SECRET_KEY'" \
    "$LINE2"$'\n'"$SECRET_KEY|3|5|2|30|2025-11-03|250.50|20.00|$tail1"
same 'PUT to another fund: the new row is announced once' "$((ANNOUNCED + 1))" "$(probe_count donation.received "$SECRET_KEY")"

# --- PUT replayed ---
BEFORE="$(everything)"
put "$(chg "$SECRET_KEY" 1 3 250.50)"
accepted 'the same PUT again, after the fund changed' 200 "$SECRET_KEY"
same 'the same PUT again: nothing changes' "$BEFORE" "$(everything)"
put "$(chg "$SECRET_KEY" 3 3 250.5)"
accepted 'PUT of the stored amount' 200 "$SECRET_KEY"
same 'PUT of the stored amount: nothing changes' "$BEFORE" "$(everything)"
put "$(chg "$SECRET_KEY" 1 3 7)"
status_is 'PUT of a fund the key no longer has, with another amount: 404' 404
same 'PUT of a fund the key no longer has: nothing is written' "$BEFORE" "$(everything)"

# --- PUT to a fund already pledged ---
put "$(chg "$SECRET_KEY" 3 2 250.50)"
refused 'PUT to a fund of the same key' 409 '{pledge: "already recorded"}' "$BEFORE"
put "$(chg "$SECRET_KEY" 3 2 60)"
refused 'PUT to a fund of the same key, with its amount' 409 '{pledge: "already recorded"}' "$BEFORE"
put "$(chg k-six 2 1 12)"
refused 'PUT to a fund the person pledged under another key' 409 '{pledge: "already recorded"}' "$BEFORE"
no_value 'PUT 409: no value'
put "$(chg k-fam2 2 1 11)"
refused 'PUT to a fund the family pledged without person' 409 '{pledge: "already recorded"}' "$BEFORE"
put "$(chg k-dup1 1 1 15)"
accepted 'PUT of the amount of a pledge ChurchCRM holds twice' 200 k-dup1
rows_are 'PUT of a duplicate: its own amount only' "plg_GroupKey IN ('k-dup1', 'k-dup2')" \
    'k-dup1|1|6|1|30|2026-02-01|15.00|0.00||-|-|-|-|-|-|-|Pledge
k-dup2|1|6|1|30|2026-02-01|10.00|0.00||-|-|-|-|-|-|-|Pledge'
put "$(chg k-fam 1 3 13)"
accepted 'PUT of a family pledge without person' 200 k-fam
rows_are 'PUT of a family pledge: still the family, no person' "plg_GroupKey = 'k-fam'" \
    'k-fam|3|-|2|30|2026-03-01|13.00|0.00||-|-|-|-|-|-|-|Pledge'
put "$(chg k-erin 1 1 41)"
accepted 'PUT of a pledge of a person without family' 200 k-erin
rows_are 'PUT of a person without family: still no family' "plg_GroupKey = 'k-erin'" \
    'k-erin|1|9|-|30|2026-02-01|41.00|0.00||-|-|-|-|-|-|-|Pledge'

# --- Several rows for one key and fund ---
put "$(chg k-multi 1 1 15)"
accepted 'PUT of a pledge stored as two rows, at their sum' 200 k-multi
rows_are 'PUT of two rows: one row, both comments and non-deductible parts kept' "plg_GroupKey = 'k-multi'" \
    'k-multi|1|10|-|30|2026-02-01|15.00|3.00|first second|-|-|-|-|-|-|-|Pledge
k-multi|2|10|-|30|2026-02-01|7.00|0.00||-|-|-|-|-|-|-|Pledge'
write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
put "$(chg k-multi 1 3 40)"
accepted 'PUT of two rows to another fund' 200 k-multi
rows_are 'PUT of two rows to another fund: one row on the new fund' "plg_GroupKey = 'k-multi'" \
    'k-multi|2|10|-|30|2026-02-01|7.00|0.00||-|-|-|-|-|-|-|Pledge
k-multi|3|10|-|30|2026-02-01|40.00|3.00|first second|-|-|-|-|-|-|-|Pledge'

# --- Rows of one key that differ in date, method, check number and schedule ---
ONCE='k-differ|1|7|2|28|2024-01-05|120.00|0.00||CHECK|Once|-|-|-|11|-|Pledge'
MONTHLY='k-differ|1|7|2|28|2024-02-06|50.00|0.00||CASH|Monthly|5.00|2024-01-01|2024-10-01|-|second|Pledge'
quarterly() { printf 'k-differ|%s|7|2|28|2024-03-07|%s|0.00||-|Quarterly|50.00|-|-|33|-|Pledge' "$1" "$2"; }
# The transfer reference of the fund 2 or 3 row ("-" before ChurchCRM 7.9.3, which has no such column).
REF_COLUMNS="$(sql <<<"SELECT COUNT(*) AS n FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = 'pledge_plg' AND column_name = 'plg_TransferReference'" | tail -n +2)"
reference_kept() {
    if [ "$REF_COLUMNS" = 1 ]; then
        same "$1: transfer reference kept" 'zz-ref' \
            "$(sql <<<"SELECT plg_TransferReference AS r FROM pledge_plg WHERE plg_GroupKey = 'k-differ' AND plg_fundID <> 1" | tail -n +2)"
    fi
}
audit_count() { sql <<<"SELECT COUNT(*) AS n FROM finance_audit_faud WHERE faud_EntityId = '$1'" | tail -n +2; }
# The rows the latest audit entry of the key says it now holds.
audit_after() {
    sql <<<"SELECT faud_After AS a FROM finance_audit_faud WHERE faud_EntityId = '$1' ORDER BY faud_ID DESC LIMIT 1" |
        tail -n +2 | jq -r '[.[] | [.fundId, .date, .method, .schedule, .installmentAmount] | map(. // "-") | join(" ")] | join(", ")'
}

write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
put "$(chg k-differ 2 2 250)"
accepted 'PUT in a key whose rows differ' 200 k-differ
rows_are 'PUT in a key whose rows differ: only the amount of that fund changes' "plg_GroupKey = 'k-differ'" \
    "$ONCE"$'\n'"$MONTHLY"$'\n'"$(quarterly 2 250.00)"
reference_kept 'PUT in a key whose rows differ'
same 'PUT in a key whose rows differ: the audit log ends on the stored rows' \
    '1 2024-01-05 CHECK Once -, 1 2024-02-06 CASH Monthly 5, 2 2024-03-07 - Quarterly 50' "$(audit_after k-differ)"
put "$(chg k-differ 2 3 260)"
accepted 'PUT of that pledge to another fund' 200 k-differ
rows_are 'PUT to another fund: the new row has the date, method and schedule of the pledge it replaces' "plg_GroupKey = 'k-differ'" \
    "$ONCE"$'\n'"$MONTHLY"$'\n'"$(quarterly 3 260.00)"
reference_kept 'PUT to another fund'

write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
del "$(rm_body k-differ 2)"
accepted 'delete one fund of a key whose rows differ' 200 k-differ
rows_are 'delete one fund: the rows left keep their own date, method and schedule' "plg_GroupKey = 'k-differ'" \
    "$ONCE"$'\n'"$MONTHLY"
write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
del "$(rm_body k-differ 1)"
accepted 'delete the fund of the first row' 200 k-differ
rows_are 'delete the fund of the first row: the other keeps its own fields' "plg_GroupKey = 'k-differ'" "$(quarterly 2 200.00)"
reference_kept 'delete the fund of the first row'

write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
put "$(chg k-differ 1 1 170)"
accepted 'PUT of two rows that differ' 200 k-differ
rows_are 'PUT of two rows that differ: one row, with the schedule of the first; the other fund unchanged' "plg_GroupKey = 'k-differ'" \
    'k-differ|1|7|2|28|2024-01-05|170.00|0.00||CHECK|Once|-|-|-|11|-|Pledge'$'\n'"$(quarterly 2 200.00)"
reference_kept 'PUT of two rows that differ'

write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
BEFORE_COUNT="$(audit_count "$SECRET_KEY")"
put "$(chg "$SECRET_KEY" 1 1 20)"
same 'PUT in a key whose rows share these fields: one audit entry' "$((BEFORE_COUNT + 1))" "$(audit_count "$SECRET_KEY")"

# --- Deletion ---
write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
del "$(rm_body "$SECRET_KEY" 1)"
accepted 'delete one fund of a pledge' 200 "$SECRET_KEY"
rows_are 'delete one fund: the other stays as it was' "plg_GroupKey = '$SECRET_KEY'" "$LINE2"
del "$(rm_body "$SECRET_KEY" 2)"
accepted 'delete the last fund' 200 "$SECRET_KEY"
rows_are 'delete the last fund: the pledge is gone' "plg_GroupKey = '$SECRET_KEY'" ''
BEFORE="$(everything)"
del "$(rm_body "$SECRET_KEY" 2)"
status_is 'the same deletion again: 404' 404
same 'the same deletion again: nothing is written' "$BEFORE" "$(everything)"
del "$(rm_body k-multi 1)"
accepted 'delete a pledge stored as two rows' 200 k-multi
rows_are 'delete two rows: both are gone, the other fund stays' "plg_GroupKey = 'k-multi'" \
    'k-multi|2|10|-|30|2026-02-01|7.00|0.00||-|-|-|-|-|-|-|Pledge'

# --- Unknown key or fund, key of a gift ---
BEFORE="$(everything)"
for target in 'zz-unknown 1' 'k-erin 2' 'k-erin 99' 'gift-a 1' 'K-ERIN 1' '% 1' 'k-% 1'; do
    set -- $target
    put "$(chg "$1" "$2" 3 9)"
    status_is "PUT $target: 404" 404
    same "PUT $target: nothing is written" "$BEFORE" "$(everything)"
    del "$(rm_body "$1" "$2")"
    status_is "delete $target: 404" 404
    same "delete $target: nothing is written" "$BEFORE" "$(everything)"
done
put "$(chg gift-a 1 1 25)"
status_is 'PUT of a gift at its own fund and amount: 404' 404
ok '404: no value' 'tostring | contains("gift-a") | not'

# --- A key shared by a gift, several donors or several fiscal years ---
for target in 'k-mix 1' 'k-donors 1' 'k-donors 2' 'k-years 1'; do
    set -- $target
    put "$(chg "$1" "$2" 3 9)"
    refused "PUT $target" 409 '{key: "shared"}' "$BEFORE"
    del "$(rm_body "$1" "$2")"
    refused "delete $target" 409 '{key: "shared"}' "$BEFORE"
done

# --- A pledge with neither person nor family ---
put "$(chg k-none 1 1 10)"
refused 'PUT of a pledge without donor' 409 '{donor: "missing"}' "$BEFORE"
put "$(chg k-none 1 3 9)"
refused 'PUT of a pledge without donor to another fund' 409 '{donor: "missing"}' "$BEFORE"
del "$(rm_body k-none 1)"
accepted 'delete a pledge without donor' 200 k-none
del "$(rm_body k-none2 1)"
accepted 'delete one fund of a pledge without donor' 200 k-none2
rows_are 'delete one fund of a pledge without donor: the other stays' "plg_GroupKey IN ('k-none', 'k-none2')" \
    'k-none2|2|-|-|30|2026-02-01|20.00|0.00||-|-|-|-|-|-|-|Pledge'
del "$(rm_body k-none2 2)"
accepted 'delete the last fund of a pledge without donor' 200 k-none2

same 'the gifts are the same before and after every write' "$GIFTS_BEFORE" "$(gifts)"

# --- Validation: the field is named, the value is not repeated, nothing is written ---
write_rows || { echo "FAIL: cannot seed the write scenarios"; exit 1; }
BEFORE="$(everything)"
# invalid <post|put|del> <JSON body> <expected fields, comma separated and sorted>
invalid() {
    "$1" "$2"
    status_is "$1 $2: 422" 422
    ok "$1 $2: names the fields" '.success == false and (.fields | keys | join(",")) == "'"$3"'"'
    no_value "$1 $2: no value"
    same "$1 $2: nothing is written" "$BEFORE" "$(everything)"
}
invalid post '{}' amount,date,fundId,personId,year
invalid post '{"personId":6,"fundId":2,"year":2026,"amount":"5","date":"2026-01-15","zzfield":1}' zzfield
for value in '"6"' 99999 null 0 6.5; do
    invalid post "{\"personId\":$value,\"fundId\":2,\"year\":2030,\"amount\":\"5\",\"date\":\"2026-01-15\"}" personId
done
for value in '"2"' 99 null; do
    invalid post "{\"personId\":6,\"fundId\":$value,\"year\":2030,\"amount\":\"5\",\"date\":\"2026-01-15\"}" fundId
done
for value in '"2030"' 1996 2156 2030.5 null; do
    invalid post "{\"personId\":6,\"fundId\":2,\"year\":$value,\"amount\":\"5\",\"date\":\"2026-01-15\"}" year
done
for value in 5 '""' '"0"' '"0.00"' '"1000000"' '"12.345"' '"-1"' '"1e3"' '"1,5"' '" 5"' null; do
    invalid post "{\"personId\":6,\"fundId\":2,\"year\":2030,\"amount\":$value,\"date\":\"2026-01-15\"}" amount
    invalid put "{\"key\":\"k-erin\",\"fundId\":1,\"newFundId\":1,\"amount\":$value}" amount
done
for value in '"2026-02-30"' '"15/01/2026"' "\"$BAD_YEAR\"" 20260115 null; do
    invalid post "{\"personId\":6,\"fundId\":2,\"year\":2030,\"amount\":\"5\",\"date\":$value}" date
done
invalid put '{}' amount,fundId,key,newFundId
invalid put '{"key":"k-erin","fundId":1,"newFundId":1,"amount":"5","year":2027}' year
invalid del '{}' fundId,key
invalid del '{"key":"k-erin","fundId":1,"amount":"5"}' amount
LONG_KEY="$(printf 'k%.0s' $(seq 65))"
for value in '""' 5 null '["k-erin"]' "\"$LONG_KEY\""; do
    invalid put "{\"key\":$value,\"fundId\":1,\"newFundId\":1,\"amount\":\"5\"}" key
    invalid del "{\"key\":$value,\"fundId\":1}" key
done
for value in '"1"' 0 -1 null; do
    invalid put "{\"key\":\"k-erin\",\"fundId\":$value,\"newFundId\":1,\"amount\":\"5\"}" fundId
    invalid del "{\"key\":\"k-erin\",\"fundId\":$value}" fundId
done
for value in '"1"' 99 null; do
    invalid put "{\"key\":\"k-erin\",\"fundId\":1,\"newFundId\":$value,\"amount\":\"5\"}" newFundId
done
for call in post put del; do
    "$call" '[1]'
    status_is "$call of a list: 400" 400
    same "$call of a list: nothing is written" "$BEFORE" "$(everything)"
done

# --- Finance permission: before anything is read ---
VALID_POST="$(new 6 3 2026 5)"
VALID_PUT="$(chg k-erin 1 3 9)"
VALID_DEL="$(rm_body k-erin 1)"
sql <<<"RENAME TABLE pledge_plg TO pledge_plg_away" || { echo "FAIL: cannot rename the table"; exit 1; }
STATUSES=''
for body in "$VALID_POST" '{}'; do
    req POST "$NOFIN_KEY" /pledges "$body"; STATUSES+="$STATUS "
    req PUT "$NOFIN_KEY" /pledges "$body"; STATUSES+="$STATUS "
    req POST "$NOFIN_KEY" /pledges/delete "$body"; STATUSES+="$STATUS "
done
req PUT "$NOFIN_KEY" /pledges "$VALID_PUT"; STATUSES+="$STATUS "
req POST "$NOFIN_KEY" /pledges/delete "$VALID_DEL"; STATUSES+="$STATUS"
sql <<<"RENAME TABLE pledge_plg_away TO pledge_plg" || { echo "FAIL: cannot restore the table"; exit 1; }
same 'writes without the Finance permission: 403, before any read' '403 403 403 403 403 403 403 403' "$STATUSES"
same 'writes without the Finance permission: nothing is written' "$BEFORE" "$(everything)"

# --- Fiscal year that does not start in January ---
for month in 2 7; do
    sql <<<"INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('iFYMonth', '$month') ON DUPLICATE KEY UPDATE cfg_value = '$month'" || { echo "FAIL: cannot set iFYMonth"; exit 1; }
    post "$VALID_POST"
    refused "POST, iFYMonth = $month" 409 '{fiscalYear: "must start in January"}' "$BEFORE"
    put "$VALID_PUT"
    refused "PUT, iFYMonth = $month" 409 '{fiscalYear: "must start in January"}' "$BEFORE"
    del "$VALID_DEL"
    refused "delete, iFYMonth = $month" 409 '{fiscalYear: "must start in January"}' "$BEFORE"
done
cleanup

# --- Lock held by someone else for more than 10 seconds ---
# The lock names are those of docs/SPEC.md: donor, fund, fiscal year.
sql <<<"SELECT GET_LOCK(SHA1('pledge|person|6|3|30'), 0), GET_LOCK(SHA1('pledge|person|9|3|30'), 0), GET_LOCK(SHA1('pledge|person|9|1|30'), 0); SELECT SLEEP(40);" >/dev/null &
HOLDER=$!
sleep 2
post "$VALID_POST"
refused 'POST while the lock is held' 503 'null' "$BEFORE"
put "$VALID_PUT"
refused 'PUT while the lock is held' 503 'null' "$BEFORE"
del "$VALID_DEL"
refused 'delete while the lock is held' 503 'null' "$BEFORE"
wait "$HOLDER"
post "$VALID_POST"
status_is 'once the lock is released: 201' 201

# --- No amount, name or key in an error or in the log ---
sql <<<"ALTER TABLE pledge_plg CHANGE plg_comment plg_comment_away text" || { echo "FAIL: cannot rename a column"; exit 1; }
post "$(new 10 2 2030 "$SECRET_AMOUNT")"
POST_STATUS="$STATUS" POST_BODY="$BODY"
put "$(chg "$SECRET_KEY" 1 3 "$SECRET_AMOUNT")"
PUT_STATUS="$STATUS" PUT_BODY="$BODY"
del "$(rm_body "$SECRET_KEY" 1)"
sql <<<"ALTER TABLE pledge_plg CHANGE plg_comment_away plg_comment text" || { echo "FAIL: cannot restore the column"; exit 1; }
same 'database error while writing: 500 on the three routes' '500 500 500' "$POST_STATUS $PUT_STATUS $STATUS"
for BODY in "$POST_BODY" "$PUT_BODY" "$BODY"; do
    ok 'database error: fixed message only' '. == {success: false, error: "Internal error"}'
done
LOG="$(eval "$CRM_LOG" 2>/dev/null | grep -vF 'HOOKPROBE ')"
if printf '%s\n' "$LOG" | grep -qF -e "$SECRET_AMOUNT" -e "$SECRET_KEY" -e "$SECRET_COMMENT" -e "$NEW_KEY" -e Zzfamily -e Zzalice -e Zzbob; then
    BODY="$(printf '%s\n' "$LOG" | grep -F -e "$SECRET_AMOUNT" -e "$SECRET_KEY" -e "$SECRET_COMMENT" -e "$NEW_KEY" -e Zz | head -n 3)"
    fail 'log: no amount, name, key or comment after the writes'
fi
PASSED=$((PASSED + 1))
echo 'ok   log: no amount, name, key or comment after the writes'

echo "$PASSED checks passed"
