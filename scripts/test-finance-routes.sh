#!/usr/bin/env bash
# Behavior tests for GET /payments, GET /funds and GET /persons/custom/{code}.
#
#   scripts/test-finance-routes.sh seed    # once: fictional accounts, fields, funds
#   scripts/test-finance-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.8.0 test instance (for example
# a local Docker one) with the custom-routes plugin enabled. It writes to the
# database: "seed" adds records, a run replaces every payment.
#
# Environment:
#   CRM_URL      base URL of the instance, without a trailing slash
#   FIN_KEY      API key of an account WITH the Finance permission
#   NOFIN_KEY    API key of an account WITHOUT it
#   CRM_SQL      command that reads SQL on stdin, for example
#                'docker exec -i <db container> mariadb -u<user> -p<password> <database>'
#   CRM_LOG      command that prints ChurchCRM's log, for example
#                'docker exec <app container> sh -c "cat /var/www/html/logs/*.log"'
#
# The accounts must be those created by "seed": ids 2 (Finance) and 3 (no
# Finance), with the plugin setting excludedGroupName = "Technical accounts".
#
# One scenario per acceptance criterion; the script stops at the first failure.
set -uo pipefail

: "${CRM_URL:?CRM_URL is required}"
: "${CRM_SQL:?CRM_SQL is required}"

sql() { eval "$CRM_SQL"; }

seed() {
    sql <<'SQL'
-- Fictional data only.
ALTER TABLE person_custom ADD COLUMN c1 varchar(50) NULL, ADD COLUMN c7 varchar(50) NULL;
ALTER TABLE family_custom ADD COLUMN c1 varchar(50) NULL;
-- c1: external ID (Admin security). c7: donor number (Finance security).
INSERT INTO person_custom_master (custom_Order, custom_Field, custom_Name, custom_Special, custom_FieldSec, type_ID)
    VALUES (1, 'c1', 'ext-id', NULL, 2, 3), (7, 'c7', 'Donor number', NULL, 8, 3);
INSERT INTO family_custom_master (fam_custom_Order, fam_custom_Field, fam_custom_Name, fam_custom_Special, fam_custom_FieldSec, type_ID)
    VALUES (1, 'c1', 'ext-id', NULL, 2, 3);
INSERT INTO family_fam (fam_ID, fam_Name, fam_DateEntered) VALUES (1, 'Testfamily A', NOW()), (2, 'Testfamily B', NOW());
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered) VALUES
    (2, 'Svc', 'Finance', 0, 0, 1, NOW()), (3, 'Svc', 'Nofinance', 0, 0, 1, NOW()), (4, 'Tech', 'Account', 0, 0, 1, NOW()),
    (5, 'Alice', 'Donor', 1, 1, 1, NOW()), (6, 'Bob', 'Donor', 2, 1, 1, NOW()), (7, 'Carol', 'Empty', 2, 2, 1, NOW());
-- Person 4 is in the excluded group and has a donor number: it must not be returned.
INSERT INTO person_custom (per_ID, c7) VALUES (5, '0042'), (6, '17'), (7, NULL), (4, '9999');
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_Finance, usr_AddRecords, usr_EditRecords, usr_NeedPasswordChange)
    VALUES (2, 'svc-fin', 'kl40-fin-key', 1, 1, 1, 0), (3, 'svc-nofin', 'kl40-nofin-key', 0, 1, 1, 0);
INSERT INTO group_grp (grp_ID, grp_Name, grp_Type, grp_RoleListID) VALUES (1, 'Technical accounts', 0, 0);
INSERT INTO person2group2role_p2g2r (p2g2r_per_ID, p2g2r_grp_ID, p2g2r_rle_ID) VALUES (4, 1, 1);
UPDATE donationfund_fun SET fun_Name = 'General' WHERE fun_ID = 1;
INSERT INTO donationfund_fun (fun_ID, fun_Active, fun_Name, fun_Description, fun_Order)
    VALUES (2, 'true', 'Missions', '', 2), (3, 'false', 'Archive', '', 3);
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES
    ('plugin.custom-routes.enabled', '1'),
    ('plugin.custom-routes.excludedGroupName', 'Technical accounts'),
    ('plugin.custom-routes.personExternalIdField', 'ext-id'),
    ('plugin.custom-routes.familyExternalIdField', 'ext-id')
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
SECRET_COMMENT='zz-secret-comment-81'
SECRET_AMOUNT_A='61.37'
SECRET_AMOUNT_B='38.63'
BAD_FROM='not-a-date-xyz'

# Payments: id order is the insertion order below.
#   K1: 2026-12-03, family 1, CASH, split over funds 1 and 2 (61.37 + 38.63), ids 10 and 11
#   K2: 2026-12-01, no family, CHECK, 25.00, id 12
#   K3: a pledge, 2026-12-05: never returned
#   K4: a payment on 2026-11-30, before "from": never returned
#   K5: 2026-12-03, family 2, BANKDRAFT, 10.00, id 13 (same date as K1: sorted after it by id)
seed_payments() {
    sql <<SQL
DELETE FROM pledge_plg;
INSERT INTO pledge_plg (plg_plgID, plg_FamID, plg_FYID, plg_date, plg_amount, plg_method, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey) VALUES
 (10, 1,    36, '2026-12-03', $SECRET_AMOUNT_A, 'CASH',      '$SECRET_COMMENT', 'Payment', 1, 0, 'k1'),
 (11, 1,    36, '2026-12-03', $SECRET_AMOUNT_B, 'CASH',      'second line',     'Payment', 2, 0, 'k1'),
 (12, NULL, 36, '2026-12-01', 25.00,            'CHECK',     '',                'Payment', 1, 0, 'k2'),
 (13, 2,    36, '2026-12-03', 10.00,            'BANKDRAFT', '',                'Payment', 1, 0, 'k5'),
 (14, 1,    36, '2026-12-05', 99.00,            'CASH',      '',                'Pledge',  1, 0, 'k3'),
 (15, 1,    36, '2026-11-30', 77.00,            'CASH',      '',                'Payment', 1, 0, 'k4');
SQL
}

STATUS=''
BODY=''
# get <key> <path>: sets STATUS and BODY.
get() {
    local out
    out="$(curl -sS -m 30 -w '\n%{http_code}' -H "x-api-key: $1" "$CRM_URL/plugins/custom-routes$2")" || { echo "FAIL: curl error on $2"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}

PASSED=0
fail() {
    echo "FAIL: $1"
    echo "  status: $STATUS"
    echo "  body:   ${BODY:0:600}"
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

seed_payments || { echo "FAIL: cannot seed payments"; exit 1; }

# --- Envelope: the three routes answer 200 with { success, count, items } ---
for path in '/payments?from=2026-12-01' '/funds' '/persons/custom/c7'; do
    get "$FIN_KEY" "$path"
    status_is "$path answers 200" 200
    ok "$path uses the list envelope" '.success == true and (.items | type == "array") and .count == (.items | length)'
done

# --- Payments ---
get "$FIN_KEY" '/payments?from=2026-12-01'
ok 'payments: one element per group key, sorted by date then id' '[.items[].key] == ["k2", "k1", "k5"]'
ok 'payments: element shape (key, id, date, familyId, method, total, lines)' \
    '.items[0] == {key: "k2", id: 12, date: "2026-12-01", familyId: null, method: "CHECK", total: 25, lines: [{id: 12, fundId: 1, amount: 25, comment: ""}]}'
ok 'payments: key, id and fundId are present in every element and line' \
    'all(.items[]; has("key") and has("id") and (.lines | all(has("fundId") and has("id"))))'
ok 'payments: a payment split over two funds is one element with two lines, total is their sum' \
    '(.items[] | select(.key == "k1")) as $p | $p.id == 10 and $p.familyId == 1 and $p.method == "CASH" and ($p.lines | length) == 2 and $p.total == 100 and ([$p.lines[].amount] == [61.37, 38.63]) and ([$p.lines[].fundId] == [1, 2])'
ok 'payments: pledges and payments before "from" are not returned' \
    '[.items[].key] | (index("k3") == null) and (index("k4") == null)'

for q in '' '?from=' "?from=$BAD_FROM" '?from=2026-13-45'; do
    get "$FIN_KEY" "/payments$q"
    status_is "payments$q: 422" 422
    ok "payments$q: names the field and not the received value" \
        '.success == false and (.fields | has("from")) and ((tostring | contains("'"$BAD_FROM"'")) | not)'
done

# --- Funds ---
get "$FIN_KEY" '/funds'
ok 'funds: id, name and boolean active, active or not, sorted by name' \
    '.items == [{id: 3, name: "Archive", active: false}, {id: 1, name: "General", active: true}, {id: 2, name: "Missions", active: true}]'

# --- Donor number ---
get "$FIN_KEY" '/persons/custom/c7'
ok 'persons/custom: id and text value (leading zeros kept), filled fields only, excluded group left out' \
    '.items == [{id: 5, value: "0042"}, {id: 6, value: "17"}]'

for code in c1 c99 foo; do
    get "$FIN_KEY" "/persons/custom/$code"
    status_is "persons/custom/$code (external ID or unknown field): 422" 422
done
get "$NOFIN_KEY" '/persons/custom/c7'
status_is 'persons/custom/c7 on a field the account cannot see: 403' 403

# --- Finance permission ---
for path in '/payments?from=2026-12-01' '/funds'; do
    get "$NOFIN_KEY" "$path"
    status_is "$path without the Finance permission: 403" 403
    get "$FIN_KEY" "$path"
    status_is "$path with the Finance permission: 200" 200
done

# --- Stable key: ChurchCRM deletes the rows of a group and inserts them again,
# under the same GroupKey, so every plg_plgID changes (FinancialService::updatePledgeOrPayment).
sql <<SQL || { echo "FAIL: cannot simulate an edit"; exit 1; }
DELETE FROM pledge_plg WHERE plg_GroupKey = 'k1';
INSERT INTO pledge_plg (plg_plgID, plg_FamID, plg_FYID, plg_date, plg_amount, plg_method, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey) VALUES
 (20, 1, 36, '2026-12-03', 120.00, 'CASH', 'edited', 'Payment', 1, 0, 'k1');
SQL
get "$FIN_KEY" '/payments?from=2026-12-01'
ok 'a payment edited in ChurchCRM keeps its key (its ids change)' \
    '(.items[] | select(.key == "k1")) as $p | $p.id == 20 and $p.total == 120 and ([.items[].key] == ["k2", "k5", "k1"])'

# --- No value in an error or in the log ---
LOG="$(eval "$CRM_LOG" 2>/dev/null)"
if [ -z "$LOG" ]; then
    STATUS='-'; BODY='CRM_LOG printed nothing'; fail 'the ChurchCRM log can be read'
fi
for secret in "$SECRET_COMMENT" "$SECRET_AMOUNT_A" "$SECRET_AMOUNT_B"; do
    if printf '%s' "$LOG" | grep -qF -- "$secret"; then
        STATUS='-'; BODY="the log contains a value: $secret"; fail 'no amount or comment in the log'
    fi
done
if printf '%s' "$LOG" | grep -qw -- '0042'; then
    STATUS='-'; BODY='the log contains the donor number'; fail 'no donor number in the log'
fi
PASSED=$((PASSED + 1))
echo 'ok   no amount, comment or donor number in the log'

echo "all scenarios passed ($PASSED checks)"
