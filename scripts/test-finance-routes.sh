#!/usr/bin/env bash
# Behavior tests for GET /payments, POST /payments, GET /funds, GET /excluded-persons and
# GET /persons/custom/{code}.
#
#   scripts/test-finance-routes.sh seed    # once: fictional accounts, fields, funds
#   scripts/test-finance-routes.sh         # runs the scenarios
#
# Run it ONLY against a disposable ChurchCRM 7.9.0 or later test instance
# (for example a local Docker one) with the custom-routes plugin enabled. It writes to the
# database: "seed" adds records, a run replaces every payment and deposit (and drops the
# plugin's two link tables, created again on first use), then creates some.
#
# The hook scenarios need the test-only probe plugin of tests/hook-probe/ (never
# released, not under plugins/): copy that folder to plugins/community/hook-probe
# of the test instance. "seed" enables it (config plugin.hook-probe.enabled).
# For every donation.received and gift.recorded call it writes one line to the
# ChurchCRM log: "HOOKPROBE <hook name> <payment group key>", no amount.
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
    (2, 'Svc', 'Finance', DEFAULT, 0, 1, NOW()), (3, 'Svc', 'Nofinance', DEFAULT, 0, 1, NOW()), (4, 'Tech', 'Account', DEFAULT, 0, 1, NOW()),
    (5, 'Alice', 'Donor', 1, 1, 1, NOW()), (6, 'Bob', 'Donor', 2, 1, 1, NOW()), (7, 'Carol', 'Empty', 2, 2, 1, NOW());
-- Person 4 is in the excluded group and has a donor number: it must not be returned.
INSERT INTO person_custom (per_ID, c7) VALUES (5, '0042'), (6, '17'), (7, NULL), (4, '9999');
INSERT INTO user_usr (usr_per_ID, usr_UserName, usr_apiKey, usr_Finance, usr_AddRecords, usr_EditRecords, usr_NeedPasswordChange)
    VALUES (2, 'svc-fin', 'kl40-fin-key', 1, 1, 1, 0), (3, 'svc-nofin', 'kl40-nofin-key', 0, 1, 1, 0);
-- Since ChurchCRM 7.9.1 the column holds the SHA-256 of the key.
SET @hash = IF((SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = DATABASE()
    AND table_name = 'user_usr' AND column_name = 'usr_apiKeyPrefix') = 0, 'DO 0',
    'UPDATE user_usr SET usr_apiKey = SHA2(usr_apiKey, 256) WHERE usr_per_ID IN (2, 3)');
PREPARE hash_keys FROM @hash;
EXECUTE hash_keys;
-- For payments credited to a person: two more members of family 1 (8, 11) and two persons
-- without a family (9, 10). DEFAULT is "no family" (0 before ChurchCRM 7.9.3, NULL since).
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered) VALUES
    (8, 'Dana', 'Donor', 1, 2, 1, NOW()), (9, 'Erin', 'Solo', DEFAULT, 0, 1, NOW()), (10, 'Finn', 'Solo', DEFAULT, 0, 1, NOW()),
    (11, 'Gail', 'Mover', 1, 3, 1, NOW());
-- More excluded persons: a first name only with spaces around it, no name at all, a namesake of
-- 4, alone in family 3.
INSERT INTO family_fam (fam_ID, fam_Name, fam_DateEntered) VALUES (3, 'Techfamily', NOW());
INSERT INTO person_per (per_ID, per_FirstName, per_LastName, per_fam_ID, per_fmr_ID, per_cls_ID, per_DateEntered) VALUES
    (12, '  alpha bot ', '', DEFAULT, 0, 1, NOW()), (13, '', '', DEFAULT, 0, 1, NOW()), (14, 'Tech', 'Account', 3, 1, 1, NOW());
INSERT INTO group_grp (grp_ID, grp_Name, grp_Type, grp_RoleListID) VALUES (1, 'Technical accounts', 0, 0);
INSERT INTO person2group2role_p2g2r (p2g2r_per_ID, p2g2r_grp_ID, p2g2r_rle_ID) VALUES (4, 1, 1), (12, 1, 1), (13, 1, 1), (14, 1, 1);
UPDATE donationfund_fun SET fun_Name = 'General' WHERE fun_ID = 1;
INSERT INTO donationfund_fun (fun_ID, fun_Active, fun_Name, fun_Description, fun_Order)
    VALUES (2, 'true', 'Missions', '', 2), (3, 'false', 'Archive', '', 3);
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES
    ('plugin.custom-routes.enabled', '1'),
    ('plugin.hook-probe.enabled', '1'),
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
DELETE FROM deposit_dep;
DROP TABLE IF EXISTS custom_routes_payment_link;
DROP TABLE IF EXISTS custom_routes_deposit_link;
DELETE FROM donationfund_fun WHERE fun_ID > 3;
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
ok 'payments: element shape (key, id, date, familyId, personId, method, checkNumber, total, lines, externalId, depositId)' \
    '.items[0] == {key: "k2", id: 12, date: "2026-12-01", familyId: null, personId: null, method: "CHECK", checkNumber: null, total: 25, lines: [{id: 12, fundId: 1, amount: 25, comment: ""}], externalId: null, depositId: null}'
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

# --- POST /payments: create a payment once (ChurchCRM 7.9.0: the key is ChurchCRM's) ---
# Distinctive values, to prove they never reach an error or the log.
PAY_COMMENT='zz-secret-comment-pay-52'
PAY_AMOUNT='731.29'
CHECK_MESSAGE='Must specify non-zero check number'

# post <key> <path> <json body>: sets STATUS and BODY.
post() {
    local out
    out="$(curl -sS -m 40 -w '\n%{http_code}' -X POST -H "x-api-key: $1" -H 'Content-Type: application/json' --data "$3" "$CRM_URL/plugins/custom-routes$2")" || { echo "FAIL: curl error on POST $2"; exit 1; }
    STATUS="${out##*$'\n'}"
    BODY="${out%$'\n'*}"
}
# payload <externalId> [jq filter applied to the valid body]
payload() {
    jq -nc --arg e "$1" --arg c "$PAY_COMMENT" \
        '{externalId: $e, date: "2026-12-03", familyId: 1, method: "BANKDRAFT", fundId: 1, amount: "'"$PAY_AMOUNT"'", comment: $c}'" ${2:-}"
}
# sqlval <query>: first column of the last row.
sqlval() { sql <<<"$1" | tail -n 1; }
# The plugin's link table: externalId (no case) to the key ChurchCRM generated.
link_key() { sqlval "SELECT group_key FROM custom_routes_payment_link WHERE external_id = '$1'"; }
links_of() { sqlval "SELECT COUNT(*) FROM custom_routes_payment_link WHERE external_id = '$1'"; }
all_links() { sqlval "SELECT COUNT(*) FROM custom_routes_payment_link"; }
# rows_of <externalId>: ChurchCRM rows under the key linked to that externalId (0 without a link).
rows_of() {
    local key
    key="$(link_key "$1")"
    if [ -z "$key" ]; then echo 0; else sqlval "SELECT COUNT(*) FROM pledge_plg WHERE plg_GroupKey = BINARY '$key'"; fi
}
all_rows() { sqlval "SELECT COUNT(*) FROM pledge_plg"; }
last_row_key() { sqlval "SELECT plg_GroupKey FROM pledge_plg ORDER BY plg_plgID DESC LIMIT 1"; }
# Hook probe lines in the ChurchCRM log.
probe_total() { eval "$CRM_LOG" 2>/dev/null | grep -cF 'HOOKPROBE '; }
probe_count() { eval "$CRM_LOG" 2>/dev/null | grep -cF "HOOKPROBE $1 $2 "; }
expect_eq() { # <description> <actual> <expected>
    if [ "$2" = "$3" ]; then
        PASSED=$((PASSED + 1))
        echo "ok   $1"
    else
        STATUS='-'; BODY="expected '$3', got '$2'"; fail "$1"
    fi
}

# Created once: the response carries the key ChurchCRM generated, never ext|<externalId>.
PROBE_BEFORE="$(probe_total)"
post "$FIN_KEY" /payments "$(payload kl67-a1)"
status_is 'POST /payments: 201 on creation' 201
KEY_A1="$(printf '%s' "$BODY" | jq -r '.key')"
ok 'POST /payments: success, created true and a ChurchCRM key (method|n|family|fund|date), not ext|<externalId>' \
    'keys == ["created", "depositId", "key", "success"] and .depositId == null and .success == true and .created == true and (.key | test("^draft\\|[0-9]+\\|1\\|1\\|2026-12-03$"))'
expect_eq 'POST /payments: the key is the plg_GroupKey written in the database' "$(last_row_key)" "$KEY_A1"
expect_eq 'POST /payments: one row in the database' "$(rows_of kl67-a1)" 1
expect_eq 'POST /payments: the link table holds the externalId and that key' "$(link_key kl67-a1)" "$KEY_A1"
expect_eq 'POST /payments: one link row' "$(links_of kl67-a1)" 1
get "$FIN_KEY" '/payments?from=2026-12-03'
ok 'POST /payments: GET /payments returns one payment under the same key, with the sent values' \
    '[.items[] | select(.key == "'"$KEY_A1"'")] as $p | ($p | length) == 1 and $p[0].date == "2026-12-03" and $p[0].familyId == 1 and $p[0].method == "BANKDRAFT" and $p[0].total == '"$PAY_AMOUNT"' and $p[0].lines == [{id: $p[0].id, fundId: 1, amount: '"$PAY_AMOUNT"', comment: "'"$PAY_COMMENT"'"}]'
ok 'GET /payments: the payment created by the route carries its externalId' \
    '[.items[] | select(.key == "'"$KEY_A1"'")][0].externalId == "kl67-a1"'
ok 'GET /payments: a payment inserted outside the plugin has externalId null' \
    'all(.items[] | select(.key == "k2" or .key == "k5"); has("externalId") and .externalId == null)'

# The same request again: the same payment and key, nothing new.
BEFORE_ROWS="$(all_rows)"
post "$FIN_KEY" /payments "$(payload kl67-a1)"
status_is 'POST /payments: the same request again answers 200' 200
ok 'POST /payments: same key, created false' '. == {success: true, key: "'"$KEY_A1"'", created: false, depositId: null}'
expect_eq 'POST /payments: still one row and one group after the replay' "$(all_rows)-$(rows_of kl67-a1)" "$BEFORE_ROWS-1"
expect_eq 'POST /payments: still one link row after the replay' "$(links_of kl67-a1)" 1

# Simultaneous requests with the same externalId.
PAYTMP="$(mktemp -d)"
trap 'rm -rf "$PAYTMP"' EXIT
for i in 1 2 3 4; do
    (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
        --data "$(payload kl67-race)" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/race$i") &
done
wait
expect_eq 'POST /payments: four simultaneous requests create one payment' "$(rows_of kl67-race)" 1
expect_eq 'POST /payments: four simultaneous requests create one link' "$(links_of kl67-race)" 1
expect_eq 'POST /payments: simultaneous requests answer one 201 and three 200' \
    "$(cat "$PAYTMP"/race? | tr -d '\n' | fold -w3 | sort | uniq -c | tr -s ' ' | tr '\n' ';')" ' 3 200; 1 201;'

# The same externalId with a different content: 409, nothing written.
BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
for change in '| .date = "2026-12-04"' '| .familyId = 2' '| .method = "CASH"' '| .fundId = 2' '| .amount = "731.30"' '| .comment = "other text"'; do
    post "$FIN_KEY" /payments "$(payload kl67-a1 "$change")"
    status_is "POST /payments: same externalId, different content ($change): 409" 409
    ok "POST /payments: 409 body without a received value ($change)" \
        '.success == false and ((tostring | contains("other text")) | not)'
done
expect_eq 'POST /payments: the 409 requests wrote no row and no link' "$(all_rows)-$(all_links)" "$BEFORE_ROWS-$BEFORE_LINKS"
get "$FIN_KEY" '/payments?from=2026-12-03'
ok 'POST /payments: the stored payment keeps its first values after the 409 requests' \
    '[.items[] | select(.key == "'"$KEY_A1"'")] as $p | $p[0].date == "2026-12-03" and $p[0].familyId == 1 and $p[0].method == "BANKDRAFT" and $p[0].total == '"$PAY_AMOUNT"' and $p[0].lines[0].fundId == 1'

# Hooks: one creation fired donation.received once (one line) and gift.recorded once, with the
# returned key; the replays and the 409 requests above fired none.
expect_eq 'hooks: the hook probe is installed (see the header of this script)' "$([ "$(probe_total)" -gt "$PROBE_BEFORE" ] && echo yes || echo no)" yes
expect_eq 'hooks: donation.received once for the created payment, with the returned key' "$(probe_count donation.received "$KEY_A1")" 1
expect_eq 'hooks: gift.recorded once for the created payment, with the returned key' "$(probe_count gift.recorded "$KEY_A1")" 1

# externalIds that differ only by case are the same link: the second one is refused (409),
# never answered as the first one.
post "$FIN_KEY" /payments "$(payload kl67-EdgeAbc)"
status_is 'POST /payments: externalId with capitals: 201' 201
post "$FIN_KEY" /payments "$(payload kl67-edgeabc)"
status_is 'POST /payments: same externalId in lowercase: 409, not the first payment returned as its own' 409
expect_eq 'POST /payments: the lowercase externalId created no second row' "$(rows_of kl67-edgeabc)" 1
expect_eq 'POST /payments: the lowercase externalId created no second link' \
    "$(sqlval "SELECT COUNT(*) FROM custom_routes_payment_link WHERE LOWER(external_id) = 'kl67-edgeabc'")" 1
expect_eq 'POST /payments: the stored externalId is the one first sent' \
    "$(sqlval "SELECT external_id = BINARY 'kl67-EdgeAbc' FROM custom_routes_payment_link WHERE external_id = 'kl67-edgeabc'")" 1
post "$FIN_KEY" /payments "$(payload kl67-EdgeAbc)"
status_is 'POST /payments: the exact externalId still answers 200' 200
i=0
for name in kl67-RaceCase kl67-racecase; do
    i=$((i + 1))
    (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
        --data "$(payload "$name")" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/case-$i") &
done
wait
expect_eq 'POST /payments: simultaneous externalIds that differ by case create one payment' "$(rows_of kl67-racecase)" 1
expect_eq 'POST /payments: simultaneous externalIds that differ by case create one link' \
    "$(sqlval "SELECT COUNT(*) FROM custom_routes_payment_link WHERE LOWER(external_id) = 'kl67-racecase'")" 1
expect_eq 'POST /payments: simultaneous externalIds that differ by case answer one 201 and one 409' \
    "$(cat "$PAYTMP"/case-* | tr -d '\n' | fold -w3 | sort | tr '\n' ' ')" '201 409 '

# A payment deleted in ChurchCRM after its creation: the same request is a 409, never a second payment.
post "$FIN_KEY" /payments "$(payload kl193-deleted)"
status_is 'POST /payments: payment to be deleted: 201' 201
KEY_DEL="$(printf '%s' "$BODY" | jq -r '.key')"
sql <<<"DELETE FROM pledge_plg WHERE plg_GroupKey = BINARY '$KEY_DEL'" || { echo "FAIL: cannot delete the payment"; exit 1; }
BEFORE_ROWS="$(all_rows)"
post "$FIN_KEY" /payments "$(payload kl193-deleted)"
status_is 'POST /payments: the same request after the payment was deleted in ChurchCRM: 409' 409
expect_eq 'POST /payments: no new row after the deletion' "$(all_rows)" "$BEFORE_ROWS"
expect_eq 'POST /payments: the link row is kept after the deletion' "$(links_of kl193-deleted)" 1

# CHECK without a check number: ChurchCRM's bRequireCheckNumber decides. With the setting
# on the request is refused (422, field checkNumber) and nothing is written, no hook fired;
# with it off the same payment is created.
sql <<'SQL' || { echo "FAIL: cannot set bRequireCheckNumber"; exit 1; }
DELETE FROM config_cfg WHERE cfg_name = 'bRequireCheckNumber';
INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('bRequireCheckNumber', '1');
SQL
BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
PROBE_BEFORE="$(probe_total)"
post "$FIN_KEY" /payments "$(payload kl67-nofamily '| .familyId = null | .method = "CHECK" | .comment = ("c" * 200)')"
status_is 'POST /payments: CHECK without a check number while ChurchCRM requires one: 422' 422
ok 'POST /payments: 422 names checkNumber with the fixed message, nothing else' \
    '. == {success: false, error: "Invalid data", fields: {checkNumber: "check number required by this ChurchCRM for a CHECK payment"}}'
ok 'POST /payments: the 422 holds neither the ChurchCRM text nor a received value' \
    '(tostring | contains("'"$CHECK_MESSAGE"'") or contains("'"$PAY_AMOUNT"'") or contains("cccccccccc")) | not'
expect_eq 'POST /payments: the CHECK refusal wrote no row and no link' "$(all_rows)-$(all_links)" "$BEFORE_ROWS-$BEFORE_LINKS"
expect_eq 'hooks: a refusal (422) fires no hook' "$(probe_total)" "$PROBE_BEFORE"
sql <<'SQL' || { echo "FAIL: cannot set bRequireCheckNumber"; exit 1; }
UPDATE config_cfg SET cfg_value = '0' WHERE cfg_name = 'bRequireCheckNumber';
SQL
post "$FIN_KEY" /payments "$(payload kl67-nofamily '| .familyId = null | .method = "CHECK" | .comment = ("c" * 200)')"
status_is 'POST /payments: the same CHECK payment with bRequireCheckNumber off: 201' 201
get "$FIN_KEY" '/payments?from=2026-12-03'
ok 'POST /payments: the payment has no family and the CHECK method' \
    '[.items[] | select(.externalId == "kl67-nofamily")] as $p | ($p | length) == 1 and $p[0].familyId == null and $p[0].method == "CHECK"'
expect_eq 'POST /payments: a 200-character comment is stored whole' \
    "$(sqlval "SELECT CHAR_LENGTH(plg_comment) FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key kl67-nofamily)'")" 200
sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'bRequireCheckNumber'" || { echo "FAIL: cannot reset bRequireCheckNumber"; exit 1; }

# 422: the field is named, the received value is not echoed, nothing is written.
BEFORE_ROWS="$(all_rows)"
case422() { # <description> <field> <received value that must not come back> <jq filter on the valid body>
    post "$FIN_KEY" /payments "$(payload kl67-bad "$4")"
    status_is "POST /payments: $1: 422" 422
    ok "POST /payments: $1: names $2 and not the received value" \
        '.success == false and (.fields | has("'"$2"'")) and ((tostring | contains("'"$3"'")) | not)'
}
case422 'externalId absent' externalId 'zz-absent-needle' '| del(.externalId)'
case422 'externalId with a forbidden character' externalId 'bad id!' '| .externalId = "bad id!"'
case422 'externalId of 51 characters' externalId 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' '| .externalId = ("a" * 51)'
case422 'externalId that is not a text' externalId '8675309' '| .externalId = 8675309'
case422 'date absent' date 'zz-absent-needle' '| del(.date)'
case422 'date that is not a date' date 'zz-bad-7' '| .date = "zz-bad-7"'
case422 'date that does not exist' date '2026-02-30' '| .date = "2026-02-30"'
case422 'method outside CASH, CHECK, BANKDRAFT' method 'CREDITCARD' '| .method = "CREDITCARD"'
case422 'method in lowercase' method 'zz-bad-7' '| .method = "zz-bad-7"'
case422 'unknown fund' fundId '987' '| .fundId = 987'
case422 'fundId that is not an integer' fundId 'zz-bad-7' '| .fundId = "zz-bad-7"'
case422 'unknown family' familyId '986' '| .familyId = 986'
case422 'familyId that is not an integer' familyId 'zz-bad-7' '| .familyId = "zz-bad-7"'
case422 'familyId absent' familyId 'zz-absent-needle' '| del(.familyId)'
case422 'amount absent' amount 'zz-absent-needle' '| del(.amount)'
case422 'amount that is a number, not a text' amount '12.5' '| .amount = 12.5'
case422 'amount of zero' amount '0.00' '| .amount = "0.00"'
case422 'amount above 999999.99' amount '7777777.77' '| .amount = "7777777.77"'
case422 'amount with three decimals' amount '5.123' '| .amount = "5.123"'
case422 'negative amount' amount '-5.00' '| .amount = "-5.00"'
case422 'amount in exponent notation' amount '1e3' '| .amount = "1e3"'
case422 'amount with a comma' amount '5,50' '| .amount = "5,50"'
case422 'comment of 201 characters' comment 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc' '| .comment = ("c" * 201)'
case422 'comment that is not a text' comment '4242' '| .comment = 4242'
case422 'unknown field' note 'zz-bad-7' '| .note = "zz-bad-7"'
case422 'externalId with a trailing newline' externalId 'kl67-nl' '| .externalId = "kl67-nl\n"'
case422 'amount with a trailing newline' amount '10.00' '| .amount = "10.00\n"'
case422 'comment with a 4-byte character (emoji)' comment 'gift' '| .comment = "gift \ud83c\udf81"'
expect_eq 'POST /payments: refused requests wrote nothing' "$(all_rows)" "$BEFORE_ROWS"
post "$FIN_KEY" /payments 'not json'
status_is 'POST /payments: unreadable JSON: 400' 400

# Boundary amounts are accepted.
post "$FIN_KEY" /payments "$(payload kl67-min '| .amount = "0.01"')"
status_is 'POST /payments: amount 0.01: 201' 201
post "$FIN_KEY" /payments "$(payload kl67-max '| .amount = "999999.99"')"
status_is 'POST /payments: amount 999999.99: 201' 201

# Permission: checked before anything is read or written.
BEFORE_ROWS="$(all_rows)"
post "$NOFIN_KEY" /payments "$(payload kl67-nofin)"
status_is 'POST /payments without the Finance permission: 403' 403
post "$NOFIN_KEY" /payments '{}'
status_is 'POST /payments without the Finance permission, invalid body: 403' 403
expect_eq 'POST /payments: the refused requests wrote nothing' "$(all_rows)" "$BEFORE_ROWS"

# Fiscal year of the payment date (iFYMonth 9: a fiscal year starts in September).
sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'iFYMonth'; INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('iFYMonth', '9')" || { echo "FAIL: cannot set iFYMonth"; exit 1; }
post "$FIN_KEY" /payments "$(payload kl67-fy-after '| .date = "2026-10-15"')"
post "$FIN_KEY" /payments "$(payload kl67-fy-before '| .date = "2026-06-15"')"
expect_eq 'POST /payments: plg_FYID of a date after the fiscal year start' "$(sqlval "SELECT plg_FYID FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key kl67-fy-after)'")" 31
expect_eq 'POST /payments: plg_FYID of a date before the fiscal year start' "$(sqlval "SELECT plg_FYID FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key kl67-fy-before)'")" 30
sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'iFYMonth'" || { echo "FAIL: cannot reset iFYMonth"; exit 1; }

# The lock: when it cannot be taken within 10 seconds, 503 and nothing is created.
LOCK_NAME="$(sqlval "SELECT SHA1(LOWER('kl67-locked'))")"
(sql <<<"SELECT GET_LOCK('$LOCK_NAME', 0); SELECT SLEEP(15)" >/dev/null) &
sleep 2
post "$FIN_KEY" /payments "$(payload kl67-locked)"
status_is 'POST /payments: lock not obtained within 10 seconds: 503' 503
ok 'POST /payments: 503 body without a received value' '.success == false and ((tostring | contains("'"$PAY_COMMENT"'")) | not)'
wait
expect_eq 'POST /payments: nothing created when the lock was not obtained' "$(rows_of kl67-locked)-$(links_of kl67-locked)" 0-0
post "$FIN_KEY" /payments "$(payload kl67-locked)"
status_is 'POST /payments: the same request once the lock is free: 201' 201

# --- POST /payments with lines: one payment over several funds (KL-152) ---
# Distinctive amounts, to prove they never reach an error or the log.
LINE_A='80.41'
LINE_B='39.59'
LINES_TOTAL='120'
# payload_lines <externalId> [jq filter applied to the valid body]: the lines form (no fundId, no amount).
payload_lines() {
    jq -nc --arg e "$1" --arg c "$PAY_COMMENT" \
        '{externalId: $e, date: "2026-12-03", familyId: 1, method: "BANKDRAFT", lines: [{fundId: 1, amount: "'"$LINE_A"'"}, {fundId: 2, amount: "'"$LINE_B"'"}], comment: $c}'" ${2:-}"
}

# Created: one ChurchCRM row per line, one group key, same date, family, method and comment.
post "$FIN_KEY" /payments "$(payload_lines kl152-a1)"
status_is 'POST /payments lines: 201 on creation' 201
KEY_L1="$(printf '%s' "$BODY" | jq -r '.key')"
ok 'POST /payments lines: success, one ChurchCRM key, created true' \
    'keys == ["created", "depositId", "key", "success"] and .depositId == null and .success == true and .created == true and (.key | test("^draft\\|[0-9]+\\|1\\|1\\|2026-12-03$"))'
expect_eq 'POST /payments lines: one row per line' "$(rows_of kl152-a1)" 2
expect_eq 'POST /payments lines: the two rows share one plg_GroupKey, the returned key' \
    "$(sqlval "SELECT COUNT(DISTINCT plg_GroupKey) FROM pledge_plg WHERE plg_amount IN ($LINE_A, $LINE_B) AND plg_comment = '$PAY_COMMENT'")-$(link_key kl152-a1)" "1-$KEY_L1"
expect_eq 'POST /payments lines: one link row for the payment' "$(links_of kl152-a1)" 1
expect_eq 'POST /payments lines: every row has the same date, family, method and comment' \
    "$(sqlval "SELECT COUNT(DISTINCT plg_date, plg_FamID, plg_method, plg_comment, plg_PledgeOrPayment) FROM pledge_plg WHERE plg_GroupKey = BINARY '$KEY_L1'")" 1
expect_eq 'hooks: donation.received once per line and gift.recorded once, with the returned key' \
    "$(probe_count donation.received "$KEY_L1")-$(probe_count gift.recorded "$KEY_L1")" '2-1'
get "$FIN_KEY" '/payments?from=2026-12-03'
ok 'POST /payments lines: GET /payments returns one payment under its key with one line per fund, at the sent amounts' \
    '[.items[] | select(.key == "'"$KEY_L1"'")] as $p | ($p | length) == 1 and $p[0].date == "2026-12-03" and $p[0].familyId == 1 and $p[0].method == "BANKDRAFT" and $p[0].total == '"$LINES_TOTAL"' and ([$p[0].lines[] | {fundId, amount, comment}] == [{fundId: 1, amount: '"$LINE_A"', comment: "'"$PAY_COMMENT"'"}, {fundId: 2, amount: '"$LINE_B"', comment: "'"$PAY_COMMENT"'"}])'

# Lines sent in the other order are stored by fund.
post "$FIN_KEY" /payments "$(payload_lines kl152-order '| .lines |= reverse')"
status_is 'POST /payments lines: lines in descending fund order: 201' 201
get "$FIN_KEY" '/payments?from=2026-12-03'
ok 'POST /payments lines: the lines are stored and returned in fund order' \
    '[.items[] | select(.externalId == "kl152-order")][0] | [.lines[].fundId] == [1, 2]'

# The same request again, in any order: the same payment, nothing new.
post "$FIN_KEY" /payments "$(payload_lines kl152-a1)"
status_is 'POST /payments lines: the same request again answers 200' 200
ok 'POST /payments lines: same key, created false' '. == {success: true, key: "'"$KEY_L1"'", created: false, depositId: null}'
post "$FIN_KEY" /payments "$(payload_lines kl152-a1 '| .lines |= reverse')"
status_is 'POST /payments lines: the same lines in another order answer 200' 200
ok 'POST /payments lines: the same lines in another order: same key, created false' '. == {success: true, key: "'"$KEY_L1"'", created: false, depositId: null}'
expect_eq 'POST /payments lines: still two rows and one link after the replays' "$(rows_of kl152-a1)-$(links_of kl152-a1)" '2-1'
expect_eq 'hooks: the replays fired no hook' "$(probe_count donation.received "$KEY_L1")-$(probe_count gift.recorded "$KEY_L1")" '2-1'

# The same externalId with other lines: 409, nothing changed.
BEFORE_LINKS_L="$(all_links)"
for change in '| .lines[1].fundId = 3' '| .lines[0].amount = "80.42"' '| .lines += [{fundId: 3, amount: "1.00"}]' '| .comment = "other text"'; do
    post "$FIN_KEY" /payments "$(payload_lines kl152-a1 "$change")"
    status_is "POST /payments lines: same externalId, different lines ($change): 409" 409
    ok "POST /payments lines: 409 body without a received value ($change)" \
        '.success == false and ((tostring | contains("other text")) | not)'
done
post "$FIN_KEY" /payments "$(payload kl152-a1)"
status_is 'POST /payments lines: a payment created with lines, replayed with one fund: 409' 409
post "$FIN_KEY" /payments "$(payload_lines kl67-a1)"
status_is 'POST /payments lines: a payment created with one fund, replayed with lines: 409' 409
expect_eq 'POST /payments lines: the 409 requests changed nothing' "$(rows_of kl152-a1)-$(rows_of kl67-a1)-$(all_links)" "2-1-$BEFORE_LINKS_L"
expect_eq 'hooks: the 409 requests fired no hook' "$(probe_count donation.received "$KEY_L1")-$(probe_count gift.recorded "$KEY_L1")" '2-1'
get "$FIN_KEY" '/payments?from=2026-12-03'
ok 'POST /payments lines: the stored payments keep their first lines after the 409 requests' \
    '([.items[] | select(.key == "'"$KEY_L1"'")][0].lines | map({fundId, amount})) == [{fundId: 1, amount: '"$LINE_A"'}, {fundId: 2, amount: '"$LINE_B"'}] and ([.items[] | select(.key == "'"$KEY_A1"'")][0].lines | length) == 1'

# 422: `lines` is named, the received value is not echoed, nothing is written.
BEFORE_ROWS="$(all_rows)"
case422lines() { # <description> <received value that must not come back> <jq filter on the valid body>
    post "$FIN_KEY" /payments "$(payload_lines kl152-bad "$3")"
    status_is "POST /payments lines: $1: 422" 422
    ok "POST /payments lines: $1: names lines and not the received value" \
        '.success == false and (.fields | has("lines")) and ((tostring | contains("'"$2"'")) | not)'
}
case422lines 'lines and fundId together' 'zz-needle-7' '| .fundId = 1'
case422lines 'lines and amount together' '4.44' '| .amount = "4.44"'
case422lines 'lines, fundId and amount together' '4.44' '| .fundId = 1 | .amount = "4.44"'
post "$FIN_KEY" /payments "$(payload_lines kl152-bad '| del(.lines)')"
status_is 'POST /payments lines: neither lines nor fundId and amount: 422' 422
ok 'POST /payments lines: neither lines nor fundId and amount: names lines' '.success == false and (.fields | has("lines"))'
case422lines 'lines that is a text' 'zz-bad-7' '| .lines = "zz-bad-7"'
case422lines 'lines that is null' 'zz-needle-7' '| .lines = null'
case422lines 'lines that is an object, not a list' 'zz-bad-7' '| .lines = {a: "zz-bad-7"}'
case422lines 'lines that is empty' 'zz-needle-7' '| .lines = []'
case422lines 'a single line' '80.41' '| .lines = [.lines[0]]'
case422lines 'eleven lines' 'zz-needle-7' '| .lines = [range(11) | {fundId: 1, amount: "1.00"}]'
case422lines 'a line that is a text' 'zz-bad-7' '| .lines[1] = "zz-bad-7"'
case422lines 'a line that is a number' '5151' '| .lines[1] = 5151'
case422lines 'a line that is a list' 'zz-bad-7' '| .lines[1] = ["zz-bad-7"]'
case422lines 'a line with an unknown key' 'zz-bad-7' '| .lines[1].note = "zz-bad-7"'
case422lines 'a line without fundId' 'zz-needle-7' '| del(.lines[1].fundId)'
case422lines 'a line without amount' 'zz-needle-7' '| del(.lines[1].amount)'
case422lines 'a line fundId that is not an integer' 'zz-bad-7' '| .lines[1].fundId = "zz-bad-7"'
case422lines 'a line with an unknown fund' '987' '| .lines[1].fundId = 987'
case422lines 'a line amount that is a number, not a text' '12.5' '| .lines[1].amount = 12.5'
case422lines 'a line amount of zero' '0.00' '| .lines[1].amount = "0.00"'
case422lines 'a line amount with three decimals' '5.123' '| .lines[1].amount = "5.123"'
case422lines 'a negative line amount' '-5.00' '| .lines[1].amount = "-5.00"'
case422lines 'a line amount in exponent notation' '1e3' '| .lines[1].amount = "1e3"'
case422lines 'a line amount with a trailing newline' '10.00' '| .lines[1].amount = "10.00\n"'
case422lines 'the same fund twice' '80.41' '| .lines[1].fundId = 1'
case422lines 'a sum above 999999.99' '600000.00' '| .lines[0].amount = "600000.00" | .lines[1].amount = "500000.00"'
expect_eq 'POST /payments lines: refused requests wrote nothing' "$(all_rows)" "$BEFORE_ROWS"

# Boundary: the sum may be exactly 999999.99; ten lines are accepted.
post "$FIN_KEY" /payments "$(payload_lines kl152-max '| .lines[0].amount = "999999.98" | .lines[1].amount = "0.01"')"
status_is 'POST /payments lines: a sum of 999999.99: 201' 201
sql <<'SQL' || { echo "FAIL: cannot add funds 4 to 10"; exit 1; }
INSERT INTO donationfund_fun (fun_ID, fun_Active, fun_Name, fun_Description, fun_Order)
    VALUES (4, 'true', 'F4', '', 4), (5, 'true', 'F5', '', 5), (6, 'true', 'F6', '', 6), (7, 'true', 'F7', '', 7),
           (8, 'true', 'F8', '', 8), (9, 'true', 'F9', '', 9), (10, 'true', 'F10', '', 10);
SQL
post "$FIN_KEY" /payments "$(payload_lines kl152-ten '| .lines = [range(1; 11) | {fundId: ., amount: "1.00"}]')"
status_is 'POST /payments lines: ten lines over ten funds: 201' 201
expect_eq 'POST /payments lines: ten rows' "$(rows_of kl152-ten)" 10
# The rows first: since ChurchCRM 7.9.3 a fund with payments cannot be deleted.
sql <<<"DELETE FROM pledge_plg WHERE plg_fundID > 3; DELETE FROM donationfund_fun WHERE fun_ID > 3" || { echo "FAIL: cannot remove funds 4 to 10"; exit 1; }

# Permission: checked before anything is read or written.
BEFORE_ROWS="$(all_rows)"
post "$NOFIN_KEY" /payments "$(payload_lines kl152-nofin)"
status_is 'POST /payments lines without the Finance permission: 403' 403
expect_eq 'POST /payments lines: the refused request wrote nothing' "$(all_rows)" "$BEFORE_ROWS"

# --- GET /payments: externalId of a payment created through ChurchCRM's own API is null ---
curl -sS -m 40 -o /dev/null -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
    --data '{"type":"Payment","iMethod":"CASH","FamilyID":1,"Date":"2026-12-11","FundSplit":"[{\"FundID\":1,\"Amount\":\"12.50\",\"Comment\":\"\"}]"}' \
    "$CRM_URL/api/payments/" || { echo "FAIL: curl error on POST /api/payments/"; exit 1; }
KEY_API="$(last_row_key)"
expect_eq "POST /api/payments: ChurchCRM's own API created a payment (outside the plugin)" "$(sqlval "SELECT COUNT(*) FROM pledge_plg WHERE plg_GroupKey = BINARY '$KEY_API'")" 1
get "$FIN_KEY" '/payments?from=2026-12-11'
ok 'GET /payments: a payment created by ChurchCRM API has externalId null' \
    '[.items[] | select(.key == "'"$KEY_API"'")] as $p | ($p | length) == 1 and ($p[0] | has("externalId")) and $p[0].externalId == null'
get "$FIN_KEY" '/payments?from=2026-12-01'
ok 'GET /payments: every element has an externalId, a text for the route payments and null for the others' \
    'all(.items[]; has("externalId") and (.externalId == null or (.externalId | type) == "string")) and ([.items[] | select(.externalId != null)] | length) >= 10'

# --- The link table is created on first use, by GET /payments and by POST /payments ---
table_exists() { sqlval "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'custom_routes_payment_link'"; }
sql <<<"DROP TABLE custom_routes_payment_link" || { echo "FAIL: cannot drop the link table"; exit 1; }
expect_eq 'link table: dropped in SQL while the plugin stays enabled' "$(table_exists)" 0
get "$FIN_KEY" '/payments?from=2026-12-01'
status_is 'link table: the first GET /payments answers 200' 200
expect_eq 'link table: the first GET /payments created it, empty' "$(table_exists)-$(all_links)" '1-0'
ok 'link table: GET /payments answers externalId null for every payment without a link' 'all(.items[]; .externalId == null)'
sql <<<"DROP TABLE custom_routes_payment_link" || { echo "FAIL: cannot drop the link table"; exit 1; }
post "$FIN_KEY" /payments "$(payload kl193-table)"
status_is 'link table: the first POST /payments after a drop creates the payment: 201' 201
expect_eq 'link table: the first POST /payments created it, with the link of the new payment' "$(table_exists)-$(all_links)-$(links_of kl193-table)" '1-1-1'
get "$FIN_KEY" '/payments?from=2026-12-01'
post "$FIN_KEY" /payments "$(payload kl193-table)"
status_is 'link table: a second call replays the payment: 200' 200
expect_eq 'link table: a second call does not recreate it (the link row stays)' "$(all_links)-$(links_of kl193-table)" '1-1'

# --- Check number (KL-215): recorded once per family, on a CHECK payment ---
# ChurchCRM stores it as an integer (plg_CheckNo) and puts it first in the payment's key.
DUP_BODY='{success: false, error: "Invalid data", fields: {checkNumber: "already recorded for this family"}}'
FORMAT_MESSAGE='text of 1 to 16 digits, not only zeros'
# check_payload <externalId> <checkNumber> [jq filter applied to the valid CHECK body]
check_payload() { payload "$1" "| .method = \"CHECK\" | .checkNumber = \"$2\" ${3:-}"; }
# numbers_of <externalId>: plg_CheckNo of every row of the linked payment.
numbers_of() { sqlval "SELECT GROUP_CONCAT(IFNULL(plg_CheckNo, 'null') ORDER BY plg_plgID) FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key "$1")'"; }
# rows_with <checkNumber> <familyId>: ChurchCRM rows of that family with that number.
rows_with() { sqlval "SELECT COUNT(*) FROM pledge_plg WHERE plg_CheckNo = $1 AND plg_FamID = $2"; }
# number_of_key <key>: checkNumber of GET /payments, as JSON (null or a text).
number_of_key() { get "$FIN_KEY" '/payments?from=2025-01-01'; printf '%s' "$BODY" | jq -c '.items[] | select(.key == "'"$1"'") | .checkNumber'; }
# screen_payment <method> <checkNumber>: a payment entered through ChurchCRM's own editor API.
screen_payment() {
    curl -sS -m 40 -o /dev/null -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
        --data '{"type":"Payment","iMethod":"'"$1"'","FamilyID":1,"Date":"2025-02-14","iCheckNo":"'"$2"'","FundSplit":"[{\"FundID\":1,\"Amount\":\"12.50\",\"Comment\":\"\"}]"}' \
        "$CRM_URL/api/payments/" || { echo "FAIL: curl error on POST /api/payments/"; exit 1; }
}
sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'bRequireCheckNumber'; INSERT INTO config_cfg (cfg_name, cfg_value) VALUES ('bRequireCheckNumber', '1')" || { echo "FAIL: cannot set bRequireCheckNumber"; exit 1; }

post "$FIN_KEY" /payments "$(check_payload kl215-a 1234567)"
status_is 'check number: CHECK with a checkNumber, while ChurchCRM requires one: 201' 201
KEY_CK="$(printf '%s' "$BODY" | jq -r '.key')"
expect_eq 'check number: plg_CheckNo is written on the row' "$(numbers_of kl215-a)" 1234567
expect_eq 'check number: GET /payments returns it as text' "$(number_of_key "$KEY_CK")" '"1234567"'
expect_eq 'check number: GET /payments returns null for a payment of the route without one' "$(number_of_key "$KEY_A1")" null
sql <<<"UPDATE pledge_plg SET plg_CheckNo = 0 WHERE plg_GroupKey = BINARY '$KEY_A1'" || { echo "FAIL: cannot store a zero check number"; exit 1; }
expect_eq 'check number: GET /payments returns null for a stored 0' "$(number_of_key "$KEY_A1")" null
sql <<<"UPDATE pledge_plg SET plg_CheckNo = NULL WHERE plg_GroupKey = BINARY '$KEY_A1'" || { echo "FAIL: cannot remove the zero check number"; exit 1; }
screen_payment CHECK 0005550001
KEY_SCREEN="$(last_row_key)"
expect_eq "check number: a payment entered in ChurchCRM is returned without leading zeros" "$(number_of_key "$KEY_SCREEN")" '"5550001"'
screen_payment CASH ''
expect_eq "check number: a payment entered in ChurchCRM without one is returned with null" "$(number_of_key "$(last_row_key)")" null
sql <<'SQL' || { echo "FAIL: cannot add a group with a number on its second row only"; exit 1; }
INSERT INTO pledge_plg (plg_FamID, plg_FYID, plg_date, plg_amount, plg_method, plg_CheckNo, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey) VALUES
 (2, 36, '2026-12-07', 5.00, 'CHECK', NULL,    '', 'Payment', 1, 0, 'k-second-row'),
 (2, 36, '2026-12-07', 6.00, 'CHECK', 5550002, '', 'Payment', 2, 0, 'k-second-row');
SQL
expect_eq 'check number: GET /payments takes the number of the first row that has one' "$(number_of_key k-second-row)" '"5550002"'

# Leading zeros: only the canonical form is stored, returned and put in the key.
post "$FIN_KEY" /payments "$(check_payload kl215-zero 0001234)"
status_is 'check number: with leading zeros: 201' 201
KEY_ZERO="$(printf '%s' "$BODY" | jq -r '.key')"
ok 'check number: the generated key starts with the number without its leading zeros' '.key | startswith("1234|")'
expect_eq 'check number: stored without leading zeros' "$(numbers_of kl215-zero)" 1234
expect_eq 'check number: returned without leading zeros' "$(number_of_key "$KEY_ZERO")" '"1234"'

# Replay: its own rows are not a duplicate.
BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
PROBE_BEFORE="$(probe_total)"
for number in 0001234 1234; do
    post "$FIN_KEY" /payments "$(check_payload kl215-zero "$number")"
    status_is "check number: the same request replayed with $number: 200" 200
    ok "check number: replay with $number: same key, created false" '. == {success: true, key: "'"$KEY_ZERO"'", created: false, depositId: null}'
done
expect_eq 'check number: the replays wrote no row and no link' "$(all_rows)-$(all_links)" "$BEFORE_ROWS-$BEFORE_LINKS"
expect_eq 'check number: the replays fired no hook' "$(probe_total)" "$PROBE_BEFORE"

# The same externalId with another number, or without it: 409.
for change in '| .checkNumber = "7654321"' '| del(.checkNumber)'; do
    post "$FIN_KEY" /payments "$(check_payload kl215-a 1234567 "$change")"
    status_is "check number: same externalId ($change): 409" 409
    ok "check number: 409 body without a check number ($change)" '.success == false and ((tostring | contains("1234567") or contains("7654321")) | not)'
done
expect_eq 'check number: the 409 requests changed nothing' "$(all_rows)-$(all_links)-$(numbers_of kl215-a)" "$BEFORE_ROWS-$BEFORE_LINKS-1234567"
expect_eq 'check number: the 409 requests fired no hook' "$(probe_total)" "$PROBE_BEFORE"

# Another externalId, same family, same number: refused at any date, however the first one was entered.
for number in 1234567 0001234567 5550001 0005550001; do
    post "$FIN_KEY" /payments "$(check_payload kl215-dup "$number" '| .date = "2025-01-09"')"
    status_is "check number: $number already recorded for this family: 422" 422
    ok "check number: $number: the exact body, no number in it" ". == $DUP_BODY"
done
expect_eq 'check number: the duplicates wrote no row and no link' "$(all_rows)-$(all_links)" "$BEFORE_ROWS-$BEFORE_LINKS"
expect_eq 'check number: the duplicates fired no hook' "$(probe_total)" "$PROBE_BEFORE"

# The same number is free for another family, and without a family.
post "$FIN_KEY" /payments "$(check_payload kl215-family2 1234567 '| .familyId = 2')"
status_is 'check number: the same number for another family: 201' 201
post "$FIN_KEY" /payments "$(check_payload kl215-nofam1 1234567 '| .familyId = null')"
status_is 'check number: the same number without a family: 201' 201
post "$FIN_KEY" /payments "$(check_payload kl215-nofam2 1234567 '| .familyId = null')"
status_is 'check number: the same number again without a family: 201' 201

# A check split over two funds: every row carries the number, its replay is not a duplicate.
SPLIT="$(payload_lines kl215-split '| .method = "CHECK" | .checkNumber = "4440001"')"
post "$FIN_KEY" /payments "$SPLIT"
status_is 'check number: a check split with lines: 201' 201
expect_eq 'check number: every row of the split check carries the number' "$(numbers_of kl215-split)" '4440001,4440001'
post "$FIN_KEY" /payments "$SPLIT"
status_is 'check number: the split check replayed: 200' 200
expect_eq 'check number: the replay of the split check added no row' "$(rows_of kl215-split)" 2

post "$FIN_KEY" /payments "$(check_payload kl215-long 9999999999999999)"
status_is 'check number: 16 digits: 201' 201
expect_eq 'check number: 16 digits are stored whole' "$(numbers_of kl215-long)" 9999999999999999

# Two requests at once for one check: one payment.
for number in 8880001 8880002 8880003 8880004 8880005; do
    for i in 1 2; do
        (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
            --data "$(check_payload "kl215-race$number-$i" "$number")" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/ck$number-$i") &
    done
    wait
    expect_eq "check number: two simultaneous requests for check $number create one payment" "$(rows_with "$number" 1)" 1
    expect_eq "check number: two simultaneous requests for check $number answer one 201 and one 422" \
        "$(cat "$PAYTMP/ck$number-1" <(echo) "$PAYTMP/ck$number-2" <(echo) | sort | tr '\n' ' ')" '201 422 '
done

# The lock of a check: when it cannot be taken within 10 seconds, 503 and nothing is created.
CHECK_LOCK="$(sqlval "SELECT SHA1('check|1|6660001')")"
(sql <<<"SELECT GET_LOCK('$CHECK_LOCK', 0); SELECT SLEEP(15)" >/dev/null) &
sleep 2
post "$FIN_KEY" /payments "$(check_payload kl215-locked 0006660001)"
status_is 'check number: check lock not obtained within 10 seconds: 503' 503
ok 'check number: the 503 body holds no check number' '.success == false and ((tostring | contains("6660001")) | not)'
wait
expect_eq 'check number: nothing created while the check was locked' "$(rows_with 6660001 1)-$(links_of kl215-locked)" 0-0
post "$FIN_KEY" /payments "$(check_payload kl215-locked 0006660001)"
status_is 'check number: the same request once the check is free: 201' 201

# A check created without a number is still replayed once ChurchCRM requires one again.
sql <<<"UPDATE config_cfg SET cfg_value = '0' WHERE cfg_name = 'bRequireCheckNumber'" || { echo "FAIL: cannot set bRequireCheckNumber"; exit 1; }
post "$FIN_KEY" /payments "$(payload kl215-nonumber '| .method = "CHECK"')"
status_is 'check number: CHECK without a number while ChurchCRM does not require one: 201' 201
sql <<<"UPDATE config_cfg SET cfg_value = '1' WHERE cfg_name = 'bRequireCheckNumber'" || { echo "FAIL: cannot set bRequireCheckNumber"; exit 1; }
post "$FIN_KEY" /payments "$(payload kl215-nonumber '| .method = "CHECK"')"
status_is 'check number: its replay with the setting on again: 200' 200

# 422 with a fixed message, the received value is not echoed, nothing is written.
BEFORE_ROWS="$(all_rows)"
case422check() { # <description> <message> <received value that must not come back, or ''> <jq filter on the valid CHECK body>
    post "$FIN_KEY" /payments "$(check_payload kl215-bad 3330001 "$4")"
    status_is "check number: $1: 422" 422
    ok "check number: $1: fixed message on checkNumber only" \
        '. == {success: false, error: "Invalid data", fields: {checkNumber: "'"$2"'"}}'
    if [ -n "$3" ]; then ok "check number: $1: the received value is not echoed" '(tostring | contains("'"$3"'")) | not'; fi
}
case422check 'a number, not a text' "$FORMAT_MESSAGE" 3330002 '| .checkNumber = 3330002'
case422check 'null' "$FORMAT_MESSAGE" '' '| .checkNumber = null'
case422check 'a list' "$FORMAT_MESSAGE" 3330002 '| .checkNumber = ["3330002"]'
case422check 'empty' "$FORMAT_MESSAGE" '' '| .checkNumber = ""'
case422check 'a letter' "$FORMAT_MESSAGE" '33a0002' '| .checkNumber = "33a0002"'
case422check 'a leading space' "$FORMAT_MESSAGE" 3330002 '| .checkNumber = " 3330002"'
case422check 'a sign' "$FORMAT_MESSAGE" 3330002 '| .checkNumber = "-3330002"'
case422check 'a trailing line break' "$FORMAT_MESSAGE" 3330002 '| .checkNumber = "3330002\n"'
case422check 'digits that are not ASCII' "$FORMAT_MESSAGE" '١٢٣' '| .checkNumber = "١٢٣"'
case422check '17 digits' "$FORMAT_MESSAGE" 12345678901234567 '| .checkNumber = "12345678901234567"'
case422check 'only zeros' "$FORMAT_MESSAGE" 0000 '| .checkNumber = "0000"'
case422check 'sent with CASH' 'only for a CHECK payment' 3330001 '| .method = "CASH"'
case422check 'sent with BANKDRAFT' 'only for a CHECK payment' 3330001 '| .method = "BANKDRAFT"'
expect_eq 'check number: refused requests wrote nothing' "$(all_rows)" "$BEFORE_ROWS"
sql <<<"DELETE FROM config_cfg WHERE cfg_name = 'bRequireCheckNumber'" || { echo "FAIL: cannot reset bRequireCheckNumber"; exit 1; }

# --- POST /payments with personId: a payment credited to a person (KL-293) ---
FAMILY_MESSAGE='not in this family'
PERSON_MESSAGE='existing person ID expected'
# person_payload <externalId> <personId as JSON> [jq filter]: the valid body with personId and no familyId.
person_payload() { payload "$1" "| del(.familyId) | .personId = $2 ${3:-}"; }
# person_check <externalId> <personId> <checkNumber> [jq filter]
person_check() { person_payload "$1" "$2" "| .method = \"CHECK\" | .checkNumber = \"$3\" ${4:-}"; }
# credit_of <externalId>: "person/family" of every row of the linked payment.
credit_of() { sqlval "SELECT GROUP_CONCAT(CONCAT(IFNULL(plg_PerID, 'null'), '/', IFNULL(plg_FamID, 'null')) ORDER BY plg_plgID) FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key "$1")'"; }
# read_as <externalId>: [personId, familyId] of that payment in GET /payments, as JSON.
read_as() { get "$FIN_KEY" '/payments?from=2025-01-01'; printf '%s' "$BODY" | jq -c '.items[] | select(.externalId == "'"$1"'") | [.personId, .familyId]'; }
# move_to <personId> <familyId or DEFAULT>: the person changes family in ChurchCRM.
move_to() { sql <<<"UPDATE person_per SET per_fam_ID = $2 WHERE per_ID = $1" || { echo "FAIL: cannot move person $1"; exit 1; }; }

# personId alone: the person, and the family they have.
post "$FIN_KEY" /payments "$(person_payload kl293-alone 5)"
status_is 'person: personId alone: 201' 201
KEY_P="$(printf '%s' "$BODY" | jq -r '.key')"
expect_eq 'person: the row is credited to the person and their family' "$(credit_of kl293-alone)" '5/1'
expect_eq 'person: GET /payments returns the person and their family' "$(read_as kl293-alone)" '[5,1]'

# A person without family.
post "$FIN_KEY" /payments "$(person_payload kl293-solo 9)"
status_is 'person: a person without family: 201' 201
expect_eq 'person: the row has the person and no family' "$(credit_of kl293-solo)" '9/null'
expect_eq 'person: GET /payments returns personId and familyId null' "$(read_as kl293-solo)" '[9,null]'

# familyId sent with personId: it must be the person's family.
post "$FIN_KEY" /payments "$(person_payload kl293-own 5 '| .familyId = 1')"
status_is 'person: personId with their own family: 201' 201
expect_eq 'person: with their own family, credited to both' "$(credit_of kl293-own)" '5/1'
post "$FIN_KEY" /payments "$(person_payload kl293-ownnull 9 '| .familyId = null')"
status_is 'person: a person without family with familyId null: 201' 201
BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
for case in '5 2' '5 null' '9 1' '5 986' '5 "1"'; do
    post "$FIN_KEY" /payments "$(person_payload kl293-wrong "${case% *}" "| .familyId = ${case#* }")"
    status_is "person: personId ${case% *} with familyId ${case#* }: 422" 422
    ok "person: personId ${case% *} with familyId ${case#* }: fixed message on personId only" \
        '. == {success: false, error: "Invalid data", fields: {personId: "'"$FAMILY_MESSAGE"'"}}'
done

# personId that is not an existing person.
for person in 987654 null '"5"' 4.5 0 -5 true '"zz-person-needle"' '[5]'; do
    post "$FIN_KEY" /payments "$(person_payload kl293-wrong "$person")"
    status_is "person: personId $person: 422" 422
    ok "person: personId $person: fixed message on personId only, value not echoed" \
        '. == {success: false, error: "Invalid data", fields: {personId: "'"$PERSON_MESSAGE"'"}}'
done
post "$FIN_KEY" /payments "$(person_payload kl293-wrong 987654 '| .familyId = 986')"
ok 'person: unknown person and unknown family: both fields are named' \
    '.fields == {personId: "'"$PERSON_MESSAGE"'", familyId: "existing family ID, or null, expected"}'
expect_eq 'person: the refused requests wrote no row and no link' "$(all_rows)-$(all_links)" "$BEFORE_ROWS-$BEFORE_LINKS"
post "$NOFIN_KEY" /payments "$(person_payload kl293-nofin 987654)"
status_is 'person: without the Finance permission: 403 before the person is looked up' 403

# A person of the excluded group is accepted: payouts are credited to one.
post "$FIN_KEY" /payments "$(person_payload kl293-excluded 4)"
status_is 'person: a person of the excluded group: 201' 201
expect_eq 'person: GET /payments returns the excluded person' "$(read_as kl293-excluded)" '[4,null]'
post "$FIN_KEY" /payments "$(person_payload kl293-excluded-family 14)"
status_is 'person: a person of the excluded group who has a family: 201' 201
expect_eq 'person: GET /payments returns the excluded person and their family' "$(read_as kl293-excluded-family)" '[14,3]'

# Without personId: no person is written or returned.
post "$FIN_KEY" /payments "$(payload kl293-family)"
status_is 'person: without personId: 201' 201
expect_eq 'person: without personId the row has no person' "$(credit_of kl293-family)" 'null/1'
expect_eq 'person: without personId GET /payments returns personId null' "$(read_as kl293-family)" '[null,1]'

# A family without any member (a company) is credited like any family (KL-301).
sql <<<"INSERT IGNORE INTO family_fam (fam_ID, fam_Name, fam_DateEntered) VALUES (20, 'Testcompany', NOW())" || { echo "FAIL: cannot add a family without member"; exit 1; }
post "$FIN_KEY" /payments "$(payload kl301-company '| .familyId = 20')"
status_is 'company: familyId of a family without member, no personId: 201' 201
expect_eq 'company: the row has the family and no person' "$(credit_of kl301-company)" 'null/20'
expect_eq 'company: GET /payments returns familyId and personId null' "$(read_as kl301-company)" '[null,20]'
sql <<<"DELETE FROM pledge_plg WHERE plg_FamID = 20; DELETE FROM family_fam WHERE fam_ID = 20" || { echo "FAIL: cannot remove the family without member"; exit 1; }

# Replay: the person is part of the content.
BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
post "$FIN_KEY" /payments "$(person_payload kl293-alone 5)"
status_is 'person replay: the same request again: 200' 200
ok 'person replay: same key, created false' '. == {success: true, key: "'"$KEY_P"'", created: false, depositId: null}'
post "$FIN_KEY" /payments "$(person_payload kl293-alone 5 '| .familyId = 1')"
status_is "person replay: the same request with the person's family added: 200" 200
for change in '8' '8 | .familyId = 1'; do
    post "$FIN_KEY" /payments "$(person_payload kl293-alone "$change")"
    status_is "person replay: another person ($change): 409" 409
done
post "$FIN_KEY" /payments "$(payload kl293-alone)"
status_is 'person replay: a payment with a person replayed without one: 409' 409
post "$FIN_KEY" /payments "$(person_payload kl293-family 5)"
status_is 'person replay: a payment without a person replayed with one: 409' 409

# The person changes family after the creation: the request without familyId still matches.
move_to 5 2
post "$FIN_KEY" /payments "$(person_payload kl293-alone 5)"
status_is 'person replay: after the person changed family: 200' 200
ok 'person replay: after the family change: same key, created false' '. == {success: true, key: "'"$KEY_P"'", created: false, depositId: null}'
post "$FIN_KEY" /payments "$(person_payload kl293-alone 5 '| .familyId = 2')"
status_is 'person replay: a familyId that is sent is compared with the stored one: 409' 409
move_to 5 1
expect_eq 'person replay: nothing was written' "$(all_rows)-$(all_links)-$(credit_of kl293-alone)" "$BEFORE_ROWS-$BEFORE_LINKS-5/1"

# One check number per family AND per person.
post "$FIN_KEY" /payments "$(person_check kl293-ck-a 5 7700001)"
status_is 'person check: first check of a person with a family: 201' 201
BEFORE_ROWS="$(all_rows)"
post "$FIN_KEY" /payments "$(person_check kl293-ck-b 8 7700001)"
status_is 'person check: the same number for another person of the family: 422' 422
ok 'person check: another person of the family: the exact body' ". == $DUP_BODY"
post "$FIN_KEY" /payments "$(check_payload kl293-ck-c 7700001)"
status_is 'person check: the same number for that family without a person: 422' 422
expect_eq 'person check: the family duplicates wrote nothing' "$(all_rows)" "$BEFORE_ROWS"
post "$FIN_KEY" /payments "$(check_payload kl293-ck-d 7700002)"
post "$FIN_KEY" /payments "$(person_check kl293-ck-e 5 7700002)"
status_is 'person check: a number recorded for the family without a person: 422 for its person' 422

post "$FIN_KEY" /payments "$(person_check kl293-ck-f 9 7700003)"
status_is 'person check: first check of a person without family: 201' 201
BEFORE_ROWS="$(all_rows)"
post "$FIN_KEY" /payments "$(person_check kl293-ck-g 9 0007700003 '| .date = "2025-01-09"')"
status_is 'person check: the same number again for a person without family: 422' 422
ok 'person check: a person without family: the exact body' ". == $DUP_BODY"
expect_eq 'person check: the duplicate wrote nothing' "$(all_rows)" "$BEFORE_ROWS"
post "$FIN_KEY" /payments "$(person_check kl293-ck-f 9 7700003)"
status_is 'person check: the replay of that check is not a duplicate: 200' 200
post "$FIN_KEY" /payments "$(person_check kl293-ck-h 10 7700003)"
status_is 'person check: the same number for another person without family: 201' 201

post "$FIN_KEY" /payments "$(person_check kl293-ck-i 11 7700004)"
status_is 'person check: check of a person who will change family: 201' 201
move_to 11 2
post "$FIN_KEY" /payments "$(person_check kl293-ck-j 11 7700004)"
status_is 'person check: the same number for the same person in another family: 422' 422
ok 'person check: same person, other family: the exact body' ". == $DUP_BODY"
move_to 11 1

# Two requests at once for one check of a person without family.
for number in 7710001 7710002 7710003 7710004 7710005; do
    for i in 1 2; do
        (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
            --data "$(person_check "kl293-race$number-$i" 9 "$number")" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/p$number-$i") &
    done
    wait
    expect_eq "person check: two simultaneous requests for check $number without family answer one 201 and one 422" \
        "$(cat "$PAYTMP/p$number-1" <(echo) "$PAYTMP/p$number-2" <(echo) | sort | tr '\n' ' ')" '201 422 '
    expect_eq "person check: check $number is recorded once" "$(sqlval "SELECT COUNT(*) FROM pledge_plg WHERE plg_CheckNo = $number")" 1
done
PERSON_LOCK="$(sqlval "SELECT SHA1('check|person|9|7720001')")"
(sql <<<"SELECT GET_LOCK('$PERSON_LOCK', 0); SELECT SLEEP(15)" >/dev/null) &
sleep 2
post "$FIN_KEY" /payments "$(person_check kl293-locked 9 7720001)"
status_is 'person check: check lock of a person without family not obtained: 503' 503
wait
expect_eq 'person check: nothing created while the check was locked' "$(links_of kl293-locked)" 0

# The person changes family between the reading of the request and the writing: nothing is written.
# The externalId lock holds the request back while the person moves.
# moved_while_waiting <externalId> <body> <personId> <new family>: sets STATUS.
moved_while_waiting() {
    local lock
    lock="$(sqlval "SELECT SHA1(LOWER('$1'))")"
    (sql <<<"SELECT GET_LOCK('$lock', 0); SELECT SLEEP(6)" >/dev/null) &
    sleep 1
    (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
        --data "$2" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/moved") &
    sleep 2
    move_to "$3" "$4"
    wait
    STATUS="$(cat "$PAYTMP/moved")"
    BODY=''
}
BEFORE_ROWS="$(all_rows)"
moved_while_waiting kl293-moved "$(person_payload kl293-moved 11)" 11 2
status_is 'person moved during the request (family to family): 500' 500
moved_while_waiting kl293-joined "$(person_payload kl293-joined 9)" 9 1
status_is 'person joined a family during the request: 500' 500
expect_eq 'person moved: no row and no link' "$(all_rows)-$(links_of kl293-moved)-$(links_of kl293-joined)" "$BEFORE_ROWS-0-0"
post "$FIN_KEY" /payments "$(person_payload kl293-joined 9)"
status_is 'person moved: the next try passes: 201' 201
expect_eq 'person moved: with the new family' "$(credit_of kl293-joined)" '9/1'
move_to 9 DEFAULT
move_to 11 1

# Lines: the person on every row.
post "$FIN_KEY" /payments "$(payload_lines kl293-lines '| del(.familyId) | .personId = 5')"
status_is 'person lines: 201' 201
expect_eq 'person lines: the person and family on every row' "$(credit_of kl293-lines)" '5/1,5/1'
post "$FIN_KEY" /payments "$(payload_lines kl293-lines '| del(.familyId) | .personId = 5')"
status_is 'person lines: replay: 200' 200

# A payment entered outside the route.
sql <<'SQL' || { echo "FAIL: cannot insert payments with a person"; exit 1; }
INSERT INTO pledge_plg (plg_FamID, plg_PerID, plg_FYID, plg_date, plg_amount, plg_method, plg_comment, plg_PledgeOrPayment, plg_fundID, plg_NonDeductible, plg_GroupKey) VALUES
 (2,    6,    36, '2026-12-08', 4.00, 'CASH', '', 'Payment', 1, 0, 'k-person'),
 (NULL, NULL, 36, '2026-12-08', 3.00, 'CASH', '', 'Payment', 1, 0, 'k-nobody');
SQL
get "$FIN_KEY" '/payments?from=2026-12-08'
ok 'person: a payment entered outside the route returns its personId' '[.items[] | select(.key == "k-person") | .personId] == [6]'
ok 'person: a payment without a person returns personId null' '[.items[] | select(.key == "k-nobody") | has("personId") and .personId == null] == [true]'

# --- GET /excluded-persons: the excluded group, for the choice of the payout person ---
# excluded_group <name>: the plugin's excludedGroupName setting.
excluded_group() { sql <<<"UPDATE config_cfg SET cfg_value = '$1' WHERE cfg_name = 'plugin.custom-routes.excludedGroupName'" || { echo "FAIL: cannot set excludedGroupName"; exit 1; }; }
get "$FIN_KEY" '/excluded-persons'
status_is 'excluded-persons: 200' 200
ok 'excluded-persons: the group, and per person id and name only, sorted by name then id' \
    '. == {success: true, group: "Technical accounts", count: 4, items: [{id: 13, name: ""}, {id: 12, name: "alpha bot"}, {id: 4, name: "Tech Account"}, {id: 14, name: "Tech Account"}]}'
get "$NOFIN_KEY" '/excluded-persons'
status_is 'excluded-persons without the Finance permission: 403' 403
ok 'excluded-persons: the 403 names no person' '(tostring | contains("Tech")) | not'
get "$FIN_KEY" '/persons'
ok 'persons: the excluded persons are still not returned' '([.items[].id] | (index(4) == null) and (index(12) == null) and (index(13) == null) and (index(14) == null)) and ([.items[].id] | index(5) != null)'
get "$FIN_KEY" '/families'
ok 'families: a family of excluded persons only is still not returned' '[.items[].id] == [1, 2]'
excluded_group ''
get "$FIN_KEY" '/excluded-persons'
status_is 'excluded-persons without a group set: 200' 200
ok 'excluded-persons without a group set: empty group, no item' '. == {success: true, group: "", count: 0, items: []}'
excluded_group 'zz-missing-group'
get "$FIN_KEY" '/excluded-persons'
status_is 'excluded-persons with a group that does not exist: 503' 503
ok 'excluded-persons: the 503 names no person' '.success == false and ((tostring | contains("Tech Account")) | not)'
excluded_group 'Technical accounts'
sql <<<"INSERT INTO group_grp (grp_ID, grp_Name, grp_Type, grp_RoleListID) VALUES (2, 'Technical accounts', 0, 0)" || { echo "FAIL: cannot duplicate the group"; exit 1; }
get "$FIN_KEY" '/excluded-persons'
status_is 'excluded-persons with two groups of that name: 503' 503
sql <<<"DELETE FROM group_grp WHERE grp_ID = 2" || { echo "FAIL: cannot remove the second group"; exit 1; }

# --- Check payments sent at once are all recorded (KL-298) ---
# pairs <externalId prefix> <check number base> <jq filter>: 25 pairs of simultaneous CHECK
# payments, each with its own externalId and check number. Prints the statuses, counted.
pairs() {
    local i j n
    for i in $(seq 1 25); do
        for j in 1 2; do
            n=$((i * 2 + j - 2))
            (curl -sS -m 40 -o /dev/null -w '%{http_code}\n' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
                --data "$(check_payload "$1-$n" "$(($2 + n))" "${3:-}")" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/$1-$n") &
        done
        wait
    done
    cat "$PAYTMP/$1"-* | sort | uniq -c | tr -s ' ' | tr '\n' ';'
}
# written <externalId prefix>: links, and rows joined to them.
written() {
    sqlval "SELECT CONCAT(COUNT(DISTINCT l.external_id), ' links, ', COUNT(p.plg_plgID), ' rows, ', COUNT(DISTINCT p.plg_GroupKey), ' payments')
        FROM custom_routes_payment_link l LEFT JOIN pledge_plg p ON p.plg_GroupKey = BINARY l.group_key WHERE l.external_id LIKE '$1-%'"
}
ALL_WRITTEN='50 links, 50 rows, 50 payments'
PROBE_BEFORE="$(probe_total)"
expect_eq 'concurrency: 25 pairs of checks of one family at once: 50 answers 201' "$(pairs kl298-fam 9100000)" ' 50 201;'
expect_eq 'concurrency: the checks of the family are all recorded and linked' "$(written kl298-fam)" "$ALL_WRITTEN"
expect_eq 'concurrency: 25 pairs of checks of one person without family at once: 50 answers 201' \
    "$(pairs kl298-solo 9200000 '| del(.familyId) | .personId = 10')" ' 50 201;'
expect_eq 'concurrency: the checks of the person are all recorded and linked' "$(written kl298-solo)" "$ALL_WRITTEN"
# One line per payment: each announces donation.received once and gift.recorded once, and an
# attempt the database cancelled announces nothing.
HOOKS_SENT="$(eval "$CRM_LOG" 2>/dev/null | grep -F 'HOOKPROBE ' | tail -n +$((PROBE_BEFORE + 1)) | grep -o 'HOOKPROBE [^ ]* [^ ]*' | sort)"
HOOKS_DUE="$(sql <<<"SELECT group_key FROM custom_routes_payment_link WHERE external_id LIKE 'kl298-%'" | tail -n +2 |
    while read -r key; do printf 'HOOKPROBE donation.received %s\nHOOKPROBE gift.recorded %s\n' "$key" "$key"; done | sort)"
expect_eq 'concurrency hooks: 100 payments, two hooks each, nothing else' \
    "$(printf '%s\n' "$HOOKS_SENT" | wc -l | tr -d ' ')-$([ "$HOOKS_SENT" = "$HOOKS_DUE" ] && echo same || echo different)" '200-same'

# A conflict the database reports is retried: a trigger raises the given error on the first
# attempts to write the link. Its counter is a MyISAM table, which a rollback leaves alone.
# fail_link <error number> <attempts that fail> [second error number, for the second attempt]
fail_link() {
    sql <<SQL || { echo "FAIL: cannot add the failing trigger"; exit 1; }
DROP TRIGGER IF EXISTS kl298_fail;
DROP TABLE IF EXISTS kl298_attempts;
CREATE TABLE kl298_attempts (n int) ENGINE=MyISAM;
DELIMITER //
CREATE TRIGGER kl298_fail BEFORE INSERT ON custom_routes_payment_link FOR EACH ROW
BEGIN
    DECLARE attempt int;
    INSERT INTO kl298_attempts VALUES (1);
    SELECT COUNT(*) INTO attempt FROM kl298_attempts;
    IF attempt = 2 AND $2 >= 2 THEN
        SIGNAL SQLSTATE '45000' SET MYSQL_ERRNO = ${3:-$1};
    ELSEIF attempt <= $2 THEN
        SIGNAL SQLSTATE '45000' SET MYSQL_ERRNO = $1;
    END IF;
END//
SQL
}
attempts() { sqlval "SELECT COUNT(*) FROM kl298_attempts"; }

BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
fail_link 1213 2 1020
post "$FIN_KEY" /payments "$(payload_lines kl298-retry)"
status_is 'conflict: a deadlock then a changed record, then success: 201' 201
KEY_RETRY="$(printf '%s' "$BODY" | jq -r '.key')"
expect_eq 'conflict: the third attempt is the one written' "$(attempts)-$(rows_of kl298-retry)-$(links_of kl298-retry)" '3-2-1'
expect_eq 'conflict: the cancelled attempts wrote nothing' "$(all_rows)-$(all_links)" "$((BEFORE_ROWS + 2))-$((BEFORE_LINKS + 1))"
expect_eq 'conflict: hooks of the successful attempt only' \
    "$(probe_count donation.received "$KEY_RETRY")-$(probe_count gift.recorded "$KEY_RETRY")" '2-1'

BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
PROBE_BEFORE="$(probe_total)"
fail_link 1213 99
post "$FIN_KEY" /payments "$(payload kl298-always)"
status_is 'conflict: at every attempt: 500' 500
ok 'conflict: at every attempt: Internal error' '. == {success: false, error: "Internal error"}'
expect_eq 'conflict: five attempts at most' "$(attempts)" 5
fail_link 1644 99
post "$FIN_KEY" /payments "$(payload kl298-other)"
status_is 'conflict: another database error: 500' 500
expect_eq 'conflict: another database error is not retried' "$(attempts)" 1
expect_eq 'conflict: the failed requests wrote nothing and fired no hook' \
    "$(all_rows)-$(all_links)-$(probe_total)" "$BEFORE_ROWS-$BEFORE_LINKS-$PROBE_BEFORE"
sql <<<"DROP TRIGGER kl298_fail; DROP TABLE kl298_attempts" || { echo "FAIL: cannot remove the failing trigger"; exit 1; }
post "$FIN_KEY" /payments "$(payload kl298-always)"
status_is 'conflict: the lock was released, the same request then passes: 201' 201

# A person without family joins, during the request, a family that already has that number.
post "$FIN_KEY" /payments "$(check_payload kl298-taken 9300001)"
status_is 'joined family: the family records the check number: 201' 201
BEFORE_ROWS="$(all_rows)"
BEFORE_LINKS="$(all_links)"
moved_while_waiting kl298-joined "$(person_check kl298-joined 9 9300001)" 9 1
status_is 'joined family: during the request, with a check number the family has: 500, not the 422 of a required number' 500
expect_eq 'joined family: nothing written' "$(all_rows)-$(all_links)" "$BEFORE_ROWS-$BEFORE_LINKS"
post "$FIN_KEY" /payments "$(person_check kl298-joined 9 9300001)"
status_is 'joined family: the next request: 422' 422
ok 'joined family: the next request: already recorded for this family' ". == $DUP_BODY"
move_to 9 DEFAULT

# --- POST /payments with deposit, and depositId (KL-441) ---
DEP_COMMENT='zz-secret-deposit-441'
DEP_DATE='2026-12-31'
# with_deposit <deposit externalId> [jq filter applied to the deposit]: a filter for payload().
with_deposit() { printf '| .deposit = ({externalId: "%s", date: "%s", comment: "%s"} %s)' "$1" "$DEP_DATE" "$DEP_COMMENT" "${2:-}"; }
deposit_table_exists() { sqlval "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'custom_routes_deposit_link'"; }
all_deposits() { sqlval "SELECT COUNT(*) FROM deposit_dep"; }
# deposit_id <deposit externalId>: the ChurchCRM deposit linked to it (nothing without a link).
deposit_id() { sql <<<"SELECT deposit_id FROM custom_routes_deposit_link WHERE external_id = '$1'" | sed -n 2p; }
deposit_record() { sqlval "SELECT CONCAT_WS('/', dep_Type, dep_Date, dep_Comment, dep_Closed) FROM deposit_dep WHERE dep_ID = ${1:-0}"; }
# deposits_of <payment externalId>: plg_depID of every row of the payment.
deposits_of() { sqlval "SELECT GROUP_CONCAT(IFNULL(plg_depID, 'null') ORDER BY plg_plgID) FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key "$1")'"; }
# content_of <payment externalId>: everything a filing must leave alone.
content_of() { sqlval "SELECT GROUP_CONCAT(CONCAT_WS('/', plg_plgID, plg_FamID, plg_date, plg_amount, plg_fundID, plg_method, plg_comment) ORDER BY plg_plgID) FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key "$1")'"; }
updates_of() { sqlval "SELECT COUNT(*) FROM finance_audit_faud WHERE faud_Action = 'payment.update' AND faud_EntityId = BINARY '$(link_key "$1")'"; }
all_updates() { sqlval "SELECT COUNT(*) FROM finance_audit_faud WHERE faud_Action = 'payment.update'"; }
# state: everything a refused request must not change.
state() { echo "$(all_rows)-$(all_links)-$(all_deposits)-$(all_updates)-$(sqlval "SELECT IFNULL(GROUP_CONCAT(CONCAT(external_id, ':', deposit_id) ORDER BY external_id), '') FROM custom_routes_deposit_link")-$(sqlval "SELECT IFNULL(SUM(plg_depID), 0) FROM pledge_plg")"; }
# read_deposit <payment externalId>: depositId of that payment in GET /payments, as JSON.
read_deposit() { get "$FIN_KEY" '/payments?from=2025-01-01'; printf '%s' "$BODY" | jq -c '.items[] | select(.externalId == "'"$1"'") | .depositId'; }

sql <<<"DELETE FROM pledge_plg; DELETE FROM deposit_dep; DROP TABLE IF EXISTS custom_routes_payment_link; DROP TABLE IF EXISTS custom_routes_deposit_link" \
    || { echo "FAIL: cannot empty the payments and deposits"; exit 1; }

# Without deposit: as before, and no deposit is made.
post "$FIN_KEY" /payments "$(payload kl441-plain)"
status_is 'deposit: a payment without deposit: 201' 201
ok 'deposit: without deposit, depositId is null in the response' 'keys == ["created", "depositId", "key", "success"] and .depositId == null'
expect_eq 'deposit: without deposit, plg_depID stays NULL and no deposit is created' "$(deposits_of kl441-plain)-$(all_deposits)" 'null-0'
expect_eq 'deposit: without deposit, GET /payments returns depositId null' "$(read_deposit kl441-plain)" null

# Without the Finance permission: nothing read or written, not even the link table.
post "$NOFIN_KEY" /payments "$(payload kl441-nofin "$(with_deposit kl441-dep-nofin)")"
status_is 'deposit: without the Finance permission: 403' 403
post "$NOFIN_KEY" /payments "$(payload kl441-nofin "$(with_deposit kl441-dep-nofin '| .date = "zz"')")"
status_is 'deposit: without the Finance permission, invalid deposit: 403' 403
expect_eq 'deposit: the 403 requests created no payment, deposit or link table' "$(rows_of kl441-nofin)-$(all_deposits)-$(deposit_table_exists)" '0-0-0'

# An invalid deposit: the field is named, the value is not echoed, nothing is written.
BEFORE="$(all_rows)-$(all_links)-$(all_deposits)"
case422dep() { # <description> <field> <received value that must not come back> <jq filter applied to the deposit>
    post "$FIN_KEY" /payments "$(payload kl441-bad "$(with_deposit kl441-dep-bad "$4")")"
    status_is "deposit: $1: 422" 422
    ok "deposit: $1: names $2 and not the received value" \
        '.success == false and (.fields | keys == ["'"$2"'"]) and ((tostring | contains("'"$3"'")) | not)'
}
case422dep 'externalId absent' deposit.externalId 'zz-absent-needle' '| del(.externalId)'
case422dep 'externalId empty' deposit.externalId 'zz-absent-needle' '| .externalId = ""'
case422dep 'externalId of 51 characters' deposit.externalId 'dddddddddddddddddddd' '| .externalId = ("d" * 51)'
case422dep 'externalId with a forbidden character' deposit.externalId 'bad id!' '| .externalId = "bad id!"'
case422dep 'externalId with a trailing newline' deposit.externalId 'kl441-nl' '| .externalId = "kl441-nl\n"'
case422dep 'externalId that is not a text' deposit.externalId '8675309' '| .externalId = 8675309'
case422dep 'date absent' deposit.date 'zz-absent-needle' '| del(.date)'
case422dep 'date that does not exist' deposit.date '2026-02-30' '| .date = "2026-02-30"'
case422dep 'comment of 201 characters' deposit.comment 'dddddddddddddddddddd' '| .comment = ("d" * 201)'
case422dep 'comment with an emoji' deposit.comment 'gift' '| .comment = "gift \ud83c\udf81"'
case422dep 'comment that is not a text' deposit.comment '4242' '| .comment = 4242'
case422dep 'unknown key' deposit 'zz-bad-7' '| .type = "zz-bad-7"'
for value in '"zz-bad-7"' null '[]' '["zz-bad-7"]' 7; do
    post "$FIN_KEY" /payments "$(payload kl441-bad "| .deposit = $value")"
    status_is "deposit: deposit = $value: 422" 422
    ok "deposit: deposit = $value: names deposit and not the received value" \
        '.success == false and (.fields | keys == ["deposit"]) and ((tostring | contains("zz-bad-7")) | not)'
done
expect_eq 'deposit: the invalid requests wrote nothing' "$(all_rows)-$(all_links)-$(all_deposits)" "$BEFORE"

# A refused payment creates no deposit.
post "$FIN_KEY" /payments "$(payload kl441-refused "| .fundId = 987 $(with_deposit kl441-dep-refused)")"
status_is 'deposit: unknown fund: 422' 422
post "$FIN_KEY" /payments "$(check_payload kl441-check-a 44100001)"
status_is 'deposit: first payment of a check: 201' 201
post "$FIN_KEY" /payments "$(check_payload kl441-refused 44100001 "$(with_deposit kl441-dep-refused)")"
status_is 'deposit: a check already recorded: 422' 422
post "$FIN_KEY" /payments "$(payload kl441-plain "| .amount = \"1.00\" $(with_deposit kl441-dep-refused)")"
status_is 'deposit: same externalId with another content: 409' 409
expect_eq 'deposit: the refused payments created no deposit and no deposit link' "$(all_deposits)-$(rows_of kl441-refused)-$(deposits_of kl441-plain)" '0-0-null'

# A failure after the deposit is created: the deposit and its link are rolled back with the payment.
sql <<<"CREATE TRIGGER kl441_fail BEFORE INSERT ON pledge_plg FOR EACH ROW SIGNAL SQLSTATE '45000'" \
    || { echo "FAIL: cannot create the failing trigger"; exit 1; }
BEFORE="$(state)"
post "$FIN_KEY" /payments "$(payload kl441-rollback "$(with_deposit kl441-dep-rollback)")"
sql <<<"DROP TRIGGER kl441_fail" || { echo "FAIL: cannot drop the failing trigger"; exit 1; }
status_is 'deposit: the payment rows cannot be written: 500' 500
expect_eq 'deposit: a failed payment leaves no deposit, link or row' "$(state)" "$BEFORE"

# An unknown deposit: one open Bank deposit, with the date and text sent, holds every row.
PROBE_BEFORE="$(probe_total)"
post "$FIN_KEY" /payments "$(payload_lines kl441-a "$(with_deposit kl441-dep-a)")"
status_is 'deposit: a payment with an unknown deposit: 201' 201
KEY_DA="$(printf '%s' "$BODY" | jq -r '.key')"
DEP_A="$(deposit_id kl441-dep-a)"
ok 'deposit: the response carries the ChurchCRM number of the deposit' '.created == true and .depositId == '"${DEP_A:-0}"
expect_eq 'deposit: one deposit, Bank, with the date and text sent, open' "$(all_deposits)-$(deposit_record "$DEP_A")" "1-Bank/$DEP_DATE/$DEP_COMMENT/0"
expect_eq 'deposit: every row of the payment is on it' "$(deposits_of kl441-a)" "$DEP_A,$DEP_A"
expect_eq 'deposit: GET /payments returns its number' "$(read_deposit kl441-a)" "$DEP_A"
expect_eq 'deposit: a creation fires the hooks once, as without deposit' \
    "$(probe_count donation.received "$KEY_DA")-$(probe_count gift.recorded "$KEY_DA")" '2-1'

# Another payment, same deposit externalId: one deposit, which the second date and text do not change.
post "$FIN_KEY" /payments "$(payload kl441-b "$(with_deposit kl441-dep-a '| .date = "2025-01-02" | .comment = "other text"')")"
status_is 'deposit: a second payment with the same deposit: 201' 201
ok 'deposit: the second payment is on the same deposit' '.depositId == '"$DEP_A"
expect_eq 'deposit: still one deposit, unchanged' "$(all_deposits)-$(deposit_record "$DEP_A")" "1-Bank/$DEP_DATE/$DEP_COMMENT/0"
post "$FIN_KEY" /payments "$(payload kl441-case "$(with_deposit KL441-DEP-A)")"
status_is 'deposit: the deposit externalId is compared without case: 201' 201
ok 'deposit: another spelling is the same deposit' '.depositId == '"$DEP_A"

# Check, cash and transfer in the same Bank deposit.
post "$FIN_KEY" /payments "$(check_payload kl441-check 44100002 "$(with_deposit kl441-dep-a)")"
status_is 'deposit: a check into the deposit: 201' 201
post "$FIN_KEY" /payments "$(payload kl441-cash "| .method = \"CASH\" $(with_deposit kl441-dep-a)")"
status_is 'deposit: cash into the deposit: 201' 201
expect_eq 'deposit: check, cash and transfer are in one Bank deposit' \
    "$(sqlval "SELECT GROUP_CONCAT(DISTINCT plg_method ORDER BY CAST(plg_method AS CHAR)) FROM pledge_plg WHERE plg_depID = $DEP_A")-$(all_deposits)" 'BANKDRAFT,CASH,CHECK-1'

# A replay without deposit does not move the payment and says where it is.
post "$FIN_KEY" /payments "$(payload kl441-b)"
status_is 'deposit: a filed payment replayed without deposit: 200' 200
ok 'deposit: the replay without deposit returns the deposit it is on' '.created == false and .depositId == '"$DEP_A"

# A replay with the deposit files a payment that had none, with its audit entry and no hook.
sql <<<"UPDATE pledge_plg SET plg_DateLastEdited = '2020-01-01', plg_EditedBy = 0 WHERE plg_GroupKey = BINARY '$(link_key kl441-plain)'" \
    || { echo "FAIL: cannot age the payment"; exit 1; }
CONTENT="$(content_of kl441-plain)"
ROWS="$(all_rows)"
PROBE_BEFORE="$(probe_total)"
post "$FIN_KEY" /payments "$(payload kl441-plain "$(with_deposit kl441-dep-a)")"
status_is 'deposit: replay of a payment without deposit: 200' 200
ok 'deposit: the replay files it and returns the deposit' '.created == false and .depositId == '"$DEP_A"
expect_eq 'deposit: the replayed payment is on the deposit' "$(deposits_of kl441-plain)" "$DEP_A"
expect_eq 'deposit: filing changes nothing else and adds no row' "$(content_of kl441-plain)-$(all_rows)" "$CONTENT-$ROWS"
expect_eq 'deposit: filing sets who edited the payment and when' \
    "$(sqlval "SELECT CONCAT(plg_EditedBy, '/', plg_DateLastEdited = CURDATE()) FROM pledge_plg WHERE plg_GroupKey = BINARY '$(link_key kl441-plain)'")" '2/1'
expect_eq 'deposit: one payment.update audit entry' "$(updates_of kl441-plain)" 1
expect_eq 'deposit: the audit entry has the rows before and after' \
    "$(sqlval "SELECT CONCAT(faud_ActorPerId, '/', faud_Before LIKE '%\"depositId\":null%', '/', faud_After LIKE '%\"depositId\":$DEP_A,%') FROM finance_audit_faud WHERE faud_Action = 'payment.update' AND faud_EntityId = BINARY '$(link_key kl441-plain)'")" '2/1/1'
expect_eq 'deposit: filing fires no hook' "$(probe_total)" "$PROBE_BEFORE"

# Already on this deposit: nothing changes, even once it is closed.
sql <<<"UPDATE deposit_dep SET dep_Closed = 1 WHERE dep_ID = $DEP_A" || { echo "FAIL: cannot close the deposit"; exit 1; }
BEFORE="$(state)"
post "$FIN_KEY" /payments "$(payload kl441-plain "$(with_deposit kl441-dep-a)")"
status_is 'deposit: replay of a payment already on a closed deposit: 200' 200
ok 'deposit: same key and deposit, nothing created' '.created == false and .depositId == '"$DEP_A"
expect_eq 'deposit: the replay changed nothing' "$(state)" "$BEFORE"

# Closed deposit and something to file: refused, nothing written.
CLOSED_BODY='{success: false, error: "Deposit refused", fields: {deposit: "closed"}}'
post "$FIN_KEY" /payments "$(payload kl441-late "$(with_deposit kl441-dep-a)")"
status_is 'deposit: a new payment into a closed deposit: 409' 409
ok 'deposit: closed: fields.deposit says closed' ". == $CLOSED_BODY"
expect_eq 'deposit: closed: no payment, link or row' "$(state)-$(rows_of kl441-late)-$(links_of kl441-late)" "$BEFORE-0-0"
post "$FIN_KEY" /payments "$(payload kl441-unfiled)"
status_is 'deposit: a payment without deposit: 201' 201
BEFORE="$(state)"
post "$FIN_KEY" /payments "$(payload kl441-unfiled "$(with_deposit kl441-dep-a)")"
status_is 'deposit: filing an existing payment into a closed deposit: 409' 409
ok 'deposit: closed, on a replay: fields.deposit says closed' ". == $CLOSED_BODY"
expect_eq 'deposit: closed, on a replay: nothing written' "$(state)-$(deposits_of kl441-unfiled)" "$BEFORE-null"
sql <<<"UPDATE deposit_dep SET dep_Closed = 0 WHERE dep_ID = $DEP_A" || { echo "FAIL: cannot reopen the deposit"; exit 1; }

# A deposit being closed while the payment is sent: the send waits for the close, then is refused.
sql <<<"UPDATE deposit_dep SET dep_Closed = 0 WHERE dep_ID = $DEP_A" || { echo "FAIL: cannot reopen the deposit"; exit 1; }
BEFORE="$(state)"
(sql <<<"START TRANSACTION; UPDATE deposit_dep SET dep_Closed = 1 WHERE dep_ID = $DEP_A; SELECT SLEEP(4); COMMIT" >/dev/null) &
sleep 1
post "$FIN_KEY" /payments "$(payload kl441-closing "$(with_deposit kl441-dep-a)")"
status_is 'deposit: a deposit closed while the payment is sent: 409' 409
wait
expect_eq 'deposit: closed meanwhile: nothing written' "$(state)" "$BEFORE"
sql <<<"UPDATE deposit_dep SET dep_Closed = 0 WHERE dep_ID = $DEP_A" || { echo "FAIL: cannot reopen the deposit"; exit 1; }

# The family and the people are locked before the deposit, in the order ChurchCRM takes them
# (family, then person): a writer doing so at the same time is not deadlocked (KL-443). The
# writer locks family 1, waits, runs <its next locks>, then closes the deposit. The waiting
# is what lets the payment take its own locks in between.
deadlocks() { sqlval "SELECT VARIABLE_VALUE FROM information_schema.global_status WHERE VARIABLE_NAME = 'INNODB_DEADLOCKS'"; }
# against_writer <description> <payment externalId> <payload filter> <next locks of the writer>
against_writer() {
    local count before writer
    count="$(deadlocks)"
    before="$(state)"
    (sql <<<"START TRANSACTION; SELECT fam_ID FROM family_fam WHERE fam_ID = 1 FOR UPDATE; SELECT SLEEP(4); $4 UPDATE deposit_dep SET dep_Closed = 1 WHERE dep_ID = $DEP_A; COMMIT" >/dev/null 2>&1) &
    writer=$!
    sleep 1
    post "$FIN_KEY" /payments "$(payload "$2" "$3 $(with_deposit kl441-dep-a)")"
    wait "$writer"
    expect_eq "deposit: $1: the other writer succeeds" "$?" 0
    expect_eq "deposit: $1: no deadlock" "$(deadlocks)" "$count"
    status_is "deposit: $1: the deposit it closed meanwhile refuses the payment: 409" 409
    expect_eq "deposit: $1: nothing written" "$(state)" "$before"
    sql <<<"UPDATE deposit_dep SET dep_Closed = 0 WHERE dep_ID = $DEP_A" || { echo "FAIL: cannot reopen the deposit"; exit 1; }
}
against_writer 'a donor with a family' kl443-donor '| del(.familyId) | .personId = 5' 'SELECT per_ID FROM person_per WHERE per_ID = 5 FOR UPDATE;'
against_writer 'a family without donor' kl443-family '' ''

# Already on another deposit: refused, and no deposit is created for the request.
OTHER_BODY='{success: false, error: "Deposit refused", fields: {deposit: "already in another deposit"}}'
post "$FIN_KEY" /payments "$(payload kl441-c "$(with_deposit kl441-dep-c)")"
status_is 'deposit: a payment into a second deposit: 201' 201
DEP_C="$(deposit_id kl441-dep-c)"
BEFORE="$(state)"
for other in kl441-dep-c kl441-dep-new; do
    post "$FIN_KEY" /payments "$(payload kl441-plain "$(with_deposit "$other")")"
    status_is "deposit: payment already on another deposit ($other): 409" 409
    ok "deposit: another deposit ($other): the exact body" ". == $OTHER_BODY"
done
expect_eq 'deposit: the refusals wrote nothing' "$(state)-$(deposits_of kl441-plain)" "$BEFORE-$DEP_A"

# A deposit deleted in ChurchCRM: its payments are gone with it, and the next send creates another.
post "$FIN_KEY" /payments "$(payload kl441-d "$(with_deposit kl441-dep-d)")"
status_is 'deposit: a payment into a deposit to be deleted: 201' 201
DEP_D="$(deposit_id kl441-dep-d)"
curl -sS -m 40 -o /dev/null -X DELETE -H "x-api-key: $FIN_KEY" "$CRM_URL/api/deposits/$DEP_D" || { echo "FAIL: curl error on DELETE /api/deposits/"; exit 1; }
expect_eq 'deposit: deleted through ChurchCRM' "$(sqlval "SELECT COUNT(*) FROM deposit_dep WHERE dep_ID = $DEP_D")" 0
post "$FIN_KEY" /payments "$(payload kl441-e "$(with_deposit kl441-dep-d)")"
status_is 'deposit: the next send with the same deposit externalId: 201' 201
DEP_D2="$(deposit_id kl441-dep-d)"
ok 'deposit: another deposit is created' '.depositId == '"${DEP_D2:-0}"' and .depositId != '"$DEP_D"
expect_eq 'deposit: the link now holds the new deposit, once' \
    "$(sqlval "SELECT CONCAT(COUNT(*), '/', MAX(deposit_id)) FROM custom_routes_deposit_link WHERE external_id = 'kl441-dep-d'")" "1/$DEP_D2"

# A payment left on a deposit that no longer exists (older data): depositId null, and it can be filed.
sql <<<"SET FOREIGN_KEY_CHECKS = 0; UPDATE pledge_plg SET plg_depID = 999999 WHERE plg_GroupKey = BINARY '$(link_key kl441-e)'; SET FOREIGN_KEY_CHECKS = 1" \
    || { echo "FAIL: cannot point the payment to a missing deposit"; exit 1; }
expect_eq 'deposit: GET /payments returns null for a deposit that does not exist' "$(read_deposit kl441-e)" null
post "$FIN_KEY" /payments "$(payload kl441-e)"
ok 'deposit: a replay returns null for a deposit that does not exist' '.depositId == null'
post "$FIN_KEY" /payments "$(payload kl441-e "$(with_deposit kl441-dep-d)")"
status_is 'deposit: a payment on a missing deposit can be filed: 200' 200
expect_eq 'deposit: it is on the linked deposit' "$(deposits_of kl441-e)" "$DEP_D2"

# Two sends at once with the same new deposit: one deposit, two payments.
for round in 1 2 3 4 5; do
    DEPOSITS="$(all_deposits)"
    for i in 1 2; do
        (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
            --data "$(payload "kl441-race$round-$i" "$(with_deposit "kl441-dep-race$round")")" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/dep$round-$i") &
    done
    wait
    DEP="$(deposit_id "kl441-dep-race$round")"
    expect_eq "deposit: round $round, two simultaneous sends both create their payment" "$(cat "$PAYTMP/dep$round-1" <(echo) "$PAYTMP/dep$round-2" | tr '\n' ' ')" '201 201'
    expect_eq "deposit: round $round, one deposit holds both payments" \
        "$(($(all_deposits) - DEPOSITS))-$(deposits_of "kl441-race$round-1")-$(deposits_of "kl441-race$round-2")" "1-$DEP-$DEP"
done
# And two replays at once of one unfiled payment: filed once, one audit entry.
for i in 1 2; do
    (curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "x-api-key: $FIN_KEY" -H 'Content-Type: application/json' \
        --data "$(payload kl441-unfiled "$(with_deposit kl441-dep-twice)")" "$CRM_URL/plugins/custom-routes/payments" >"$PAYTMP/twice$i") &
done
wait
expect_eq 'deposit: two simultaneous replays both answer 200' "$(cat "$PAYTMP/twice1" <(echo) "$PAYTMP/twice2" | tr '\n' ' ')" '200 200'
expect_eq 'deposit: they file the payment once' "$(deposits_of kl441-unfiled)-$(updates_of kl441-unfiled)" "$(deposit_id kl441-dep-twice)-1"

# The lock of a deposit: when it cannot be taken within 10 seconds, 503 and nothing is created.
DEP_LOCK="$(sqlval "SELECT SHA1('deposit|kl441-dep-locked')")"
(sql <<<"SELECT GET_LOCK('$DEP_LOCK', 0); SELECT SLEEP(15)" >/dev/null) &
sleep 2
BEFORE="$(state)"
post "$FIN_KEY" /payments "$(payload kl441-locked "$(with_deposit KL441-Dep-Locked)")"
status_is 'deposit: deposit lock not obtained within 10 seconds: 503' 503
wait
expect_eq 'deposit: nothing created while the deposit was locked' "$(state)" "$BEFORE"

# Here-strings, not pipes: under pipefail, grep -q leaving early breaks the pipe and hides a match.
OWN_LOG="$(eval "$CRM_LOG" 2>/dev/null | grep -vF 'HOOKPROBE ')"
for number in 9100001 9200001 9300001; do
    if grep -qF -- "$number" <<<"$OWN_LOG"; then
        STATUS='-'; BODY="the log contains a check number: $number"; fail 'no check number of the concurrent checks in the log'
    fi
done

# --- No value in an error or in the log ---
LOG="$(eval "$CRM_LOG" 2>/dev/null)"
if [ -z "$LOG" ]; then
    STATUS='-'; BODY='CRM_LOG printed nothing'; fail 'the ChurchCRM log can be read'
fi
# The test-only hook probe writes the payment key, which starts with the check number: its own
# lines are left out of the check number search.
OWN_LOG="$(printf '%s' "$LOG" | grep -vF 'HOOKPROBE ')"
for number in 1234567 7654321 5550001 4440001 9999999999999999 8880001 6660001 3330001 3330002 12345678901234567 \
    7700001 7700002 7700003 7700004 7710001 7720001; do
    if grep -qF -- "$number" <<<"$OWN_LOG"; then
        STATUS='-'; BODY="the log contains a check number: $number"; fail 'no check number in the log'
    fi
done
PASSED=$((PASSED + 1))
echo 'ok   no check number in the log'
for secret in "$DEP_COMMENT" "$SECRET_COMMENT" "$SECRET_AMOUNT_A" "$SECRET_AMOUNT_B" "$PAY_COMMENT" "$PAY_AMOUNT" "$LINE_A" "$LINE_B" "$CHECK_MESSAGE" 'cccccccccc' \
    'zz-person-needle' 'zz-missing-group' 'alpha bot' 'Tech Account'; do
    if grep -qF -- "$secret" <<<"$LOG"; then
        STATUS='-'; BODY="the log contains a value: $secret"; fail 'no amount or comment in the log'
    fi
done
if grep -qw -- '0042' <<<"$LOG"; then
    STATUS='-'; BODY='the log contains the donor number'; fail 'no donor number in the log'
fi
PASSED=$((PASSED + 1))
echo 'ok   no amount, comment or donor number in the log'

echo "all scenarios passed ($PASSED checks)"
