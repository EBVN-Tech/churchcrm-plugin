#!/usr/bin/env bash
# Behavior tests for GET /deposits, POST /deposits/payments and the "deposits" flag of GET /ping.
#
#   scripts/test-deposit-routes.sh seed    # once: fictional accounts, persons, funds
#   scripts/test-deposit-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance
# (for example a local Docker one) with the custom-routes plugin enabled. It writes to the
# database: "seed" adds records, a run replaces every payment, pledge and deposit (and drops
# the plugin's deposit link table, created again on first use), creates and drops a trigger
# and holds named locks for about 20 seconds.
#
# The hook scenarios need the test-only probe plugin of tests/hook-probe/: copy that
# folder to plugins/community/hook-probe of the test instance. "seed" enables it.
#
# Environment:
#   CRM_URL      base URL of the instance, without a trailing slash
#   FIN_KEY      API key of an account WITH the Finance permission ("seed": kl443-fin-key)
#   FIN2_KEY     API key of a second account with it ("seed": kl443-fin2-key)
#   NOFIN_KEY    API key of an account WITHOUT it ("seed": kl443-nofin-key)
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
    (4, 'Svc', 'Finance Two', DEFAULT, 0, 1, NOW()), (5, 'Zzalice', 'Donor', 1, 1, 1, NOW());
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_Finance, usr_AddRecords, usr_EditRecords, usr_NeedPasswordChange)
    VALUES (2, 'svc-fin', 'kl443-fin-key', 1, 1, 1, 0), (3, 'svc-nofin', 'kl443-nofin-key', 0, 1, 1, 0),
    (4, 'svc-fin2', 'kl443-fin2-key', 1, 1, 1, 0);
-- Since ChurchCRM 7.9.1 the column holds the SHA-256 of the key.
SET @hash = IF((SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = DATABASE()
    AND table_name = 'user_usr' AND column_name = 'usr_apiKeyPrefix') = 0, 'DO 0',
    'UPDATE user_usr SET usr_apiKey = SHA2(usr_apiKey, 256) WHERE usr_per_ID IN (2, 3, 4)');
PREPARE hash_keys FROM @hash;
EXECUTE hash_keys;
UPDATE donationfund_fun SET fun_Name = 'General' WHERE fun_ID = 1;
INSERT INTO donationfund_fun (fun_ID, fun_Active, fun_Name, fun_Description, fun_Order)
    VALUES (2, 'true', 'Missions', '', 2);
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
: "${FIN2_KEY:?FIN2_KEY is required}"
: "${NOFIN_KEY:?NOFIN_KEY is required}"
: "${CRM_LOG:?CRM_LOG is required}"

# Distinctive values, to prove they never reach an error or the log.
SECRET_AMOUNT='7319.29'
SECRET_COMMENT='zz-secret-comment-443'
DEP_COMMENT='zz-secret-deposit-443'
DEP_DATE='2026-12-31'
# Payment keys. KA has two fund rows and a donor, KB no donor, KC no donor and a check.
KA='zzkey443|a|2026-12-03'
KB='zzkey443|b|2026-12-04'
KC='5550443|0|2|1|2026-12-05'
KD='zzkey443|d|2026-12-06'
KE='zzkey443|e|2026-12-07'
KPLEDGE='zzkey443|pledge|2026-12-08'

# Payments entered in ChurchCRM itself: the route takes any payment, by its key.
seed_rows() {
    sql <<SQL
DELETE FROM pledge_plg;
DELETE FROM deposit_dep;
DELETE FROM finance_audit_faud;
DROP TABLE IF EXISTS custom_routes_deposit_link;
INSERT INTO pledge_plg (plg_plgID, plg_FamID, plg_PerID, plg_FYID, plg_date, plg_amount, plg_method, plg_CheckNo, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey) VALUES
 (101, 1,    5,    30, '2026-12-03', $SECRET_AMOUNT, 'CASH',      NULL,    '$SECRET_COMMENT', 'Payment', 1, 0, '$KA'),
 (102, 1,    5,    30, '2026-12-03', 38.63,          'CASH',      NULL,    'second line',     'Payment', 2, 0, '$KA'),
 (103, NULL, NULL, 30, '2026-12-04', 25.00,          'BANKDRAFT', NULL,    '',                'Payment', 1, 0, '$KB'),
 (104, 2,    NULL, 30, '2026-12-05', 10.00,          'CHECK',     5550443, 'check',           'Payment', 1, 0, '$KC'),
 (105, 1,    5,    30, '2026-12-06', 11.00,          'CASH',      NULL,    '',                'Payment', 1, 0, '$KD'),
 (106, 1,    5,    30, '2026-12-07', 12.00,          'CASH',      NULL,    '',                'Payment', 1, 0, '$KE'),
 (107, 1,    5,    30, '2026-12-08', 99.00,          'CASH',      NULL,    '',                'Pledge',  1, 0, '$KPLEDGE');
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
# post <key> <path> <json>: sets STATUS and BODY.
post() {
    local out
    out="$(printf '%s' "$3" | curl -sS -m 60 -w '\n%{http_code}' -X POST -H "x-api-key: $1" -H 'Content-Type: application/json' \
        --data-binary @- "$CRM_URL/plugins/custom-routes$2")" || { echo "FAIL: curl error on $2"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}
# keys <key>...: a JSON list of texts.
keys() { jq -cn '$ARGS.positional' --args -- "$@"; }
# body <deposit externalId> <add JSON> <remove JSON> [jq filter applied to the body]
body() {
    jq -cn --arg id "$1" --arg date "$DEP_DATE" --arg comment "$DEP_COMMENT" --argjson add "$2" --argjson remove "$3" \
        "{deposit: {externalId: \$id, date: \$date, comment: \$comment}, add: \$add, remove: \$remove} ${4:-}"
}
# file <deposit externalId> <add JSON> <remove JSON>
file() { post "$FIN_KEY" /deposits/payments "$(body "$1" "$2" "$3")"; }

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
# expect_eq <description> <actual> <expected>
expect_eq() {
    if [ "$2" = "$3" ]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        STATUS='-'; BODY="got [$2], expected [$3]"; fail "$1"
    fi
}
# no_value <description>: BODY holds no key, amount, comment or deposit identifier.
no_value() { ok "$1" 'tostring | test("zzkey443|5550443|zzdep443|zzbad443|7319|zz-secret") | not'; }

sqlval() { sql <<<"$1" | sed -n 2p; }
all_deposits() { sqlval "SELECT COUNT(*) FROM deposit_dep"; }
link_table_exists() { sqlval "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'custom_routes_deposit_link'"; }
deposit_id() { sql <<<"SELECT deposit_id FROM custom_routes_deposit_link WHERE external_id = '$1'" | sed -n 2p; }
deposit_record() { sqlval "SELECT CONCAT_WS('/', dep_Type, dep_Date, dep_Comment, dep_Closed) FROM deposit_dep WHERE dep_ID = ${1:-0}"; }
# deposits_of <payment key>: plg_depID of every row of the payment.
deposits_of() { sqlval "SELECT GROUP_CONCAT(IFNULL(plg_depID, 'null') ORDER BY plg_plgID) FROM pledge_plg WHERE plg_GroupKey = BINARY '$1'"; }
# content: everything a filing must leave alone, for every row.
content() { sqlval "SELECT GROUP_CONCAT(CONCAT_WS('/', plg_plgID, IFNULL(plg_FamID, '-'), IFNULL(plg_PerID, '-'), plg_date, plg_amount, plg_fundID, plg_method, IFNULL(plg_CheckNo, '-'), plg_comment, plg_PledgeOrPayment, plg_GroupKey) ORDER BY plg_plgID) FROM pledge_plg"; }
updates_of() { sqlval "SELECT COUNT(*) FROM finance_audit_faud WHERE faud_Action = 'payment.update' AND faud_EntityId = BINARY '$1'"; }
audits() { sqlval "SELECT COUNT(*) FROM finance_audit_faud"; }
# state: everything a request that changes nothing must leave as it is.
state() {
    echo "$(content)-$(sqlval "SELECT GROUP_CONCAT(CONCAT_WS('/', plg_plgID, IFNULL(plg_depID, 'null'), plg_EditedBy, plg_DateLastEdited) ORDER BY plg_plgID) FROM pledge_plg")-$(all_deposits)-$(audits)-$(sqlval "SELECT IFNULL(GROUP_CONCAT(CONCAT(external_id, ':', deposit_id) ORDER BY external_id), '') FROM custom_routes_deposit_link")"
}
probe_total() { eval "$CRM_LOG" 2>/dev/null | grep -c 'HOOKPROBE '; }
close_deposit() { sql <<<"UPDATE deposit_dep SET dep_Closed = ${2:-1} WHERE dep_ID = $1" || { echo "FAIL: cannot close the deposit"; exit 1; }; }

seed_rows || { echo "FAIL: cannot seed payments"; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; sql <<<"DROP TRIGGER IF EXISTS kl443_fail" >/dev/null 2>&1' EXIT

# --- ping announces the capability ---
get "$FIN_KEY" '/ping'
ok 'ping: deposits is true' '.deposits == true'

# --- Without the Finance permission: 403, before anything is read or written ---
get "$NOFIN_KEY" '/deposits?externalId=zzdep443-a'
status_is 'GET without the Finance permission: 403' 403
ok 'GET without the Finance permission: no deposit in the response' '.success == false and (has("deposit") | not)'
get "$NOFIN_KEY" '/deposits'
status_is 'GET without the Finance permission and no externalId: 403' 403
post "$NOFIN_KEY" /deposits/payments "$(body zzdep443-a "$(keys "$KA")" '[]')"
status_is 'POST without the Finance permission: 403' 403
no_value '403: no value'
post "$NOFIN_KEY" /deposits/payments '{"add": "zzbad443"}'
status_is 'POST without the Finance permission, invalid body: 403' 403
expect_eq 'the 403 requests wrote nothing, not even the link table' "$(all_deposits)-$(deposits_of "$KA")-$(link_table_exists)" '0-null,null-0'

# --- GET /deposits: never created ---
get "$FIN_KEY" '/deposits?externalId=zzdep443-a'
status_is 'GET a deposit never created: 200' 200
ok 'never created: deposit is null' '. == {success: true, deposit: null}'
for q in '' '?externalId=' '?externalId=zzbad443%20id' '?externalId=zzbad443%0A' "?externalId=$(printf 'd%.0s' $(seq 51))" '?externalId[]=zzbad443'; do
    get "$FIN_KEY" "/deposits$q"
    status_is "deposits$q: 422" 422
    ok "deposits$q: names externalId" '.success == false and (.fields | keys) == ["externalId"] and (tostring | contains("ddddd") | not)'
    no_value "deposits$q: does not repeat the value"
done

# --- No key to add and no deposit: null, none created ---
for lists in '[] []' "[] $(keys "$KA")"; do
    file zzdep443-a ${lists}
    status_is "nothing to add, no deposit ($lists): 200" 200
    ok "nothing to add, no deposit ($lists): depositId is null" '. == {success: true, depositId: null}'
done
expect_eq 'nothing to add: no deposit and no audit entry' "$(all_deposits)-$(audits)" '0-0'

# --- add: every payment enters the deposit, created when it is missing ---
CONTENT="$(content)"
PROBES="$(probe_total)"
file zzdep443-a "$(keys "$KA" "$KB" "$KC" "$KB")" '[]'
status_is 'add three payments, one sent twice: 200' 200
DEP_A="$(deposit_id zzdep443-a)"
ok 'add: the response carries the ChurchCRM number of the deposit' '. == {success: true, depositId: '"${DEP_A:-0}"'}'
expect_eq 'add: one deposit, Bank, with the date and text sent, open' "$(all_deposits)-$(deposit_record "$DEP_A")" "1-Bank/$DEP_DATE/$DEP_COMMENT/0"
expect_eq 'add: every row of every payment is on it' "$(deposits_of "$KA")-$(deposits_of "$KB")-$(deposits_of "$KC")" "$DEP_A,$DEP_A-$DEP_A-$DEP_A"
expect_eq 'add: the other payments and the pledge are not moved' "$(deposits_of "$KD")-$(deposits_of "$KE")-$(deposits_of "$KPLEDGE")" 'null-null-null'
expect_eq 'add: amounts, funds, donors, methods and comments are unchanged' "$(content)" "$CONTENT"
expect_eq 'add: one payment.update audit entry per changed payment' "$(updates_of "$KA")-$(updates_of "$KB")-$(updates_of "$KC")-$(audits)" '1-1-1-3'
expect_eq 'add: the audit entry has the actor and the rows before and after' \
    "$(sqlval "SELECT CONCAT(faud_ActorPerId, '/', faud_Before LIKE '%\"depositId\":null%', '/', faud_After LIKE '%\"depositId\":$DEP_A,%') FROM finance_audit_faud WHERE faud_Action = 'payment.update' AND faud_EntityId = BINARY '$KA'")" '2/1/1'
expect_eq 'add: who edited the rows and when' \
    "$(sqlval "SELECT GROUP_CONCAT(CONCAT(plg_EditedBy, '/', plg_DateLastEdited = CURDATE())) FROM pledge_plg WHERE plg_GroupKey = BINARY '$KA'")" '2/1,2/1'
expect_eq 'add: no donation.received or gift.recorded hook' "$(probe_total)" "$PROBES"

get "$FIN_KEY" '/deposits?externalId=zzdep443-a'
ok 'GET an open deposit: its number and closed false' '. == {success: true, deposit: {id: '"$DEP_A"', closed: false}}'
get "$FIN_KEY" '/deposits?externalId=ZZDEP443-A'
ok 'GET: the externalId has no case' '.deposit.id == '"$DEP_A"

# --- Keys already where they are asked to be: nothing changes ---
BEFORE="$(state)"
file zzdep443-a "$(keys "$KA" "$KB")" "$(keys "$KD" "zzkey443|unknown" "$KPLEDGE")"
status_is 'add keys already there, remove keys not there: 200' 200
ok 'nothing to change: same deposit' '. == {success: true, depositId: '"$DEP_A"'}'
expect_eq 'nothing to change: nothing written, no audit entry' "$(state)" "$BEFORE"
close_deposit "$DEP_A"
get "$FIN_KEY" '/deposits?externalId=zzdep443-a'
ok 'GET a closed deposit: closed true' '. == {success: true, deposit: {id: '"$DEP_A"', closed: true}}'
BEFORE="$(state)"
file zzdep443-a "$(keys "$KA")" "$(keys "$KD")"
status_is 'nothing to change on a closed deposit: 200' 200
ok 'closed, nothing to change: same deposit' '.depositId == '"$DEP_A"
file zzdep443-a '[]' '[]'
ok 'closed, empty lists: same deposit' '. == {success: true, depositId: '"$DEP_A"'}'
expect_eq 'closed, nothing to change: nothing written' "$(state)" "$BEFORE"

# --- Closed deposit and something to change: refused ---
CLOSED_BODY='{success: false, error: "Deposit refused", fields: {deposit: "closed"}}'
for lists in "$(keys "$KD") []" "[] $(keys "$KA")" "$(keys "$KA" "$KD") $(keys "$KB")"; do
    file zzdep443-a ${lists}
    status_is "closed deposit with a change ($lists): 409" 409
    ok "closed ($lists): the exact body" ". == $CLOSED_BODY"
done
expect_eq 'closed: nothing written' "$(state)" "$BEFORE"
close_deposit "$DEP_A" 0

# --- remove: payments leave the deposit and still exist ---
CONTENT="$(content)"
PROBES="$(probe_total)"
file zzdep443-a "$(keys "$KD")" "$(keys "$KA" "$KE")"
status_is 'add one and remove one: 200' 200
ok 'add and remove: same deposit' '. == {success: true, depositId: '"$DEP_A"'}'
expect_eq 'remove: every row of the payment left the deposit, the added one entered' "$(deposits_of "$KA")-$(deposits_of "$KD")-$(deposits_of "$KE")" "null,null-$DEP_A-null"
expect_eq 'remove: the payments still exist, unchanged' "$(content)" "$CONTENT"
expect_eq 'remove: an audit entry for each changed payment, none for the other' "$(updates_of "$KA")-$(updates_of "$KD")-$(updates_of "$KE")" '2-1-0'
expect_eq 'remove: no hook' "$(probe_total)" "$PROBES"
file zzdep443-a '[]' "$(keys "$KB" "$KC" "$KD")"
status_is 'remove every payment: 200' 200
expect_eq 'an emptied deposit stays, open and unchanged' "$(all_deposits)-$(deposit_record "$DEP_A")" "1-Bank/$DEP_DATE/$DEP_COMMENT/0"

# --- Refusals: unknown key, then another deposit, then closed deposit ---
file zzdep443-a "$(keys "$KA")" '[]'
file zzdep443-b "$(keys "$KB")" '[]'
DEP_B="$(deposit_id zzdep443-b)"
OTHER_BODY='{success: false, error: "Deposit refused", fields: {add: "already in another deposit"}}'
BEFORE="$(state)"
for target in zzdep443-a zzdep443-new; do
    file "$target" "$(keys "$KD" "$KB" "$KE")" '[]'
    if [ "$target" = zzdep443-new ]; then file "$target" "$(keys "$KD" "$KA")" '[]'; fi
    status_is "a key on another deposit ($target): 409" 409
    ok "another deposit ($target): the exact body" ". == $OTHER_BODY"
done
expect_eq 'another deposit: none of the other keys is filed, no deposit created' "$(state)" "$BEFORE"

UNKNOWN_BODY='{success: false, error: "Invalid data", fields: {add: "unknown payment"}}'
for unknown in 'zzkey443|unknown' "$KPLEDGE" 'ZZKEY443|D|2026-12-06' "$KD " ; do
    for target in zzdep443-a zzdep443-new; do
        file "$target" "$(keys "$KE" "$unknown")" '[]'
        status_is "unknown payment [$unknown] ($target): 422" 422
        ok "unknown payment [$unknown]: the exact body" ". == $UNKNOWN_BODY"
    done
done
file zzdep443-a "$(keys "$KB" "zzkey443|unknown")" '[]'
ok 'unknown key and key on another deposit: unknown payment first' ". == $UNKNOWN_BODY"
close_deposit "$DEP_A"
file zzdep443-a "$(keys "$KB" "$KD")" '[]'
ok 'key on another deposit and closed deposit: another deposit first' ". == $OTHER_BODY"
file zzdep443-a "$(keys "zzkey443|unknown")" "$(keys "$KA")"
ok 'unknown key and closed deposit: unknown payment first' ". == $UNKNOWN_BODY"
close_deposit "$DEP_A" 0
expect_eq 'unknown payment: nothing written' "$(state)" "$BEFORE"

# --- All or nothing: a write that fails leaves nothing behind ---
sql <<'SQL' || { echo "FAIL: cannot create the failing trigger"; exit 1; }
DELIMITER //
CREATE TRIGGER kl443_fail BEFORE UPDATE ON pledge_plg FOR EACH ROW
BEGIN IF OLD.plg_plgID = 106 THEN SIGNAL SQLSTATE '45000'; END IF; END//
SQL
BEFORE="$(state)"
file zzdep443-rollback "$(keys "$KD" "$KE")" '[]'
status_is 'a row cannot be written: 500' 500
ok '500: a fixed message' '. == {success: false, error: "Internal error"}'
sql <<<"DROP TRIGGER kl443_fail" || { echo "FAIL: cannot drop the failing trigger"; exit 1; }
expect_eq 'a failed filing leaves no deposit, link, move or audit entry' "$(state)" "$BEFORE"

# --- Validation: 500 keys at most, no key in both lists, then the shapes ---
invalid() { # <description> <fields expected, as a JSON list> <body>
    post "$FIN_KEY" /deposits/payments "$3"
    status_is "$1: 422" 422
    ok "$1: names $2" '.success == false and (.fields | keys) == '"$2"
    no_value "$1: no received value"
}
BEFORE="$(state)"
many() { jq -cn --argjson n "$1" --arg prefix "$2" '[range($n) | "zzkey443|\($prefix)\(.)"]'; }
invalid '501 keys to add' '["add"]' "$(body zzdep443-a "$(many 501 add)" '[]')"
invalid '501 keys to remove' '["remove"]' "$(body zzdep443-a '[]' "$(many 501 rm)")"
invalid '251 keys and 250 keys' '["add","remove"]' "$(body zzdep443-a "$(many 251 add)" "$(many 250 rm)")"
invalid 'a key in add and remove' '["remove"]' "$(body zzdep443-a "$(keys "$KD" "$KE")" "$(keys "$KE")")"
invalid 'add is not a list' '["add"]' "$(body zzdep443-a '{"k": "zzbad443"}' '[]')"
invalid 'add is a text' '["add"]' "$(body zzdep443-a '"zzbad443"' '[]')"
invalid 'add is null' '["add"]' "$(body zzdep443-a 'null' '[]')"
invalid 'a key that is not a text' '["add"]' "$(body zzdep443-a '[7319]' '[]')"
invalid 'an empty key' '["remove"]' "$(body zzdep443-a '[]' '[""]')"
invalid 'a key of 65 characters' '["add"]' "$(body zzdep443-a "[\"zzbad443$(printf 'k%.0s' $(seq 57))\"]" '[]')"
invalid 'an unknown field' '["type"]' "$(body zzdep443-a '[]' '[]' '| .type = "zzbad443"')"
invalid 'no deposit' '["deposit"]' '{"add": [], "remove": []}'
invalid 'a deposit that is not an object' '["deposit"]' "$(body zzdep443-a '[]' '[]' '| .deposit = "zzbad443"')"
invalid 'an invalid deposit externalId' '["deposit.externalId"]' "$(body 'zzbad443 id' '[]' '[]')"
invalid 'an invalid deposit date' '["deposit.date"]' "$(body zzdep443-a '[]' '[]' '| .deposit.date = "2026-02-30"')"
invalid 'an invalid deposit comment' '["deposit.comment"]' "$(body zzdep443-a '[]' '[]' '| .deposit.comment = "zzbad443 \ud83c\udf81"')"
for raw in '"zzbad443"' '["zzbad443"]' '7319'; do
    post "$FIN_KEY" /deposits/payments "$raw"
    status_is "body $raw: 400" 400
    no_value "body $raw: no received value"
done
expect_eq 'invalid requests wrote nothing' "$(state)" "$BEFORE"

# 500 keys are accepted.
sql <<<"INSERT INTO pledge_plg (plg_plgID, plg_FYID, plg_date, plg_amount, plg_method, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey)
    SELECT 1000 + seq, 30, '2026-12-10', 1, 'CASH', '', 'Payment', 1, 0, CONCAT('zzkey443|bulk', seq - 1) FROM seq_1_to_500" \
    || { echo "FAIL: cannot seed 500 payments"; exit 1; }
post "$FIN_KEY" /deposits/payments "$(body zzdep443-bulk "$(many 500 bulk)" '[]')"
status_is '500 keys: 200' 200
DEP_BULK="$(deposit_id zzdep443-bulk)"
expect_eq '500 keys: all on the deposit' "$(sqlval "SELECT COUNT(*) FROM pledge_plg WHERE plg_depID = ${DEP_BULK:-0}")" 500

# --- A deposit deleted in ChurchCRM, and a payment left on a deposit that does not exist ---
curl -sS -m 40 -o /dev/null -X DELETE -H "x-api-key: $FIN_KEY" "$CRM_URL/api/deposits/$DEP_B" || { echo "FAIL: curl error on DELETE /api/deposits/"; exit 1; }
expect_eq 'deleted through ChurchCRM' "$(sqlval "SELECT COUNT(*) FROM deposit_dep WHERE dep_ID = $DEP_B")" 0
get "$FIN_KEY" '/deposits?externalId=zzdep443-b'
ok 'GET a deleted deposit: null' '. == {success: true, deposit: null}'
BEFORE="$(state)"
file zzdep443-b '[]' "$(keys "$KA")"
ok 'remove from a deleted deposit: depositId null' '. == {success: true, depositId: null}'
expect_eq 'remove from a deleted deposit: nothing written' "$(state)" "$BEFORE"
sql <<<"SET FOREIGN_KEY_CHECKS = 0; UPDATE pledge_plg SET plg_depID = 999999 WHERE plg_GroupKey = BINARY '$KE'; SET FOREIGN_KEY_CHECKS = 1" \
    || { echo "FAIL: cannot point a payment to a missing deposit"; exit 1; }
file zzdep443-b "$(keys "$KE")" '[]'
status_is 'file a payment on a missing deposit: 200' 200
DEP_B2="$(deposit_id zzdep443-b)"
ok 'another deposit is created' '.depositId == '"${DEP_B2:-0}"' and .depositId != '"$DEP_B"
expect_eq 'the payment is on the new deposit' "$(deposits_of "$KE")" "$DEP_B2"

# --- Two requests at once for the same payment into two deposits: one succeeds ---
# Two accounts, so that the lock on the acting person does not serialize them.
for round in 1 2 3 4 5 6 7 8; do
    sql <<<"UPDATE pledge_plg SET plg_depID = NULL WHERE plg_GroupKey = BINARY '$KD'" || { echo "FAIL: cannot empty the payment"; exit 1; }
    UPDATES="$(updates_of "$KD")"
    i=1
    for key in "$FIN_KEY" "$FIN2_KEY"; do
        (body "zzdep443-race$round-$i" "$(keys "$KD")" '[]' | curl -sS -m 60 -o "$TMP/body$i" -w '%{http_code}' -X POST -H "x-api-key: $key" \
            -H 'Content-Type: application/json' --data-binary @- "$CRM_URL/plugins/custom-routes/deposits/payments" >"$TMP/status$i") &
        i=$((i + 1))
    done
    wait
    STATUSES="$(cat "$TMP/status1" <(echo) "$TMP/status2" | sort | tr '\n' ' ')"
    expect_eq "round $round: one 200 and one 409" "$STATUSES" '200 409 '
    WINNER=1; [ "$(cat "$TMP/status1")" = 200 ] || WINNER=2
    expect_eq "round $round: the payment is on the winner's deposit, filed once" \
        "$(deposits_of "$KD")-$(($(updates_of "$KD") - UPDATES))-$(deposit_id "zzdep443-race$round-$((3 - WINNER))")" \
        "$(deposit_id "zzdep443-race$round-$WINNER")-1-"
done

# --- The lock of a deposit: when it cannot be taken within 10 seconds, 503 ---
LOCK="$(sqlval "SELECT SHA1('deposit|zzdep443-locked')")"
(sql <<<"SELECT GET_LOCK('$LOCK', 0); SELECT SLEEP(15)" >/dev/null) &
sleep 2
BEFORE="$(state)"
file ZZDEP443-Locked "$(keys "$KA")" '[]'
status_is 'deposit lock not obtained within 10 seconds: 503' 503
no_value '503: no value'
wait
expect_eq 'nothing written while the deposit was locked' "$(state)" "$BEFORE"

# --- No key or value in the log ---
LOG="$(eval "$CRM_LOG" 2>/dev/null)"
if [ -z "$LOG" ]; then
    STATUS='-'; BODY='CRM_LOG printed nothing'; fail 'the ChurchCRM log can be read'
fi
for secret in zzkey443 5550443 zzdep443 zzbad443 "$SECRET_AMOUNT" "$SECRET_COMMENT" "$DEP_COMMENT"; do
    # Here-strings, not pipes: under pipefail, grep -q leaving early breaks the pipe and hides a match.
    if grep -qiF -- "$secret" <<<"$LOG"; then
        STATUS='-'; BODY="the log contains a value: $secret"; fail 'no key or value in the log'
    fi
done
PASSED=$((PASSED + 1))
echo 'ok   no key or value in the log'

echo "all scenarios passed ($PASSED checks)"
