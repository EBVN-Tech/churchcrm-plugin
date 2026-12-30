<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\dto\ChurchMetaData;
use ChurchCRM\dto\PledgeGroupInput;
use ChurchCRM\model\ChurchCRM\DonationFundQuery;
use ChurchCRM\model\ChurchCRM\FamilyQuery;
use ChurchCRM\model\ChurchCRM\Map\PledgeTableMap;
use ChurchCRM\model\ChurchCRM\PersonQuery;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use ChurchCRM\Service\FinancialService;
use ChurchCRM\Service\PledgeWriter;
use ChurchCRM\Utils\FiscalYearUtils;
use Propel\Runtime\ActiveQuery\Criteria;
use Propel\Runtime\Connection\ConnectionInterface;
use Propel\Runtime\Connection\ConnectionWrapper;
use Propel\Runtime\Propel;

/**
 * Finance routes: payments (read, create once), donation funds (read), the
 * persons of the excluded group (read) and the church's tax ID (read). Each method
 * returns [HTTP code, JSON body] or throws an HttpException.
 *
 * All need the Finance permission of the API key's account, as ChurchCRM's
 * own finance pages do. No amount, comment or check number is ever logged or
 * put in an error.
 *
 * @phpstan-type Line array{fundId: int, amount: string}
 * @phpstan-type Payment array{externalId: string, date: string, personId: int|null, familyId: int|null, familySent: bool, method: string, checkNumber: string|null, lines: list<Line>, comment: string}
 */
class FinanceController
{
    private const EXTERNAL_ID_PATTERN = '/^[A-Za-z0-9_-]{1,50}$/D';
    private const AMOUNT_PATTERN = '/^[0-9]{1,6}(\.[0-9]{1,2})?$/D';
    private const METHODS = ['CASH', 'CHECK', 'BANKDRAFT'];
    /** plg_CheckNo is a bigint(16): 16 digits at most. */
    private const CHECK_NUMBER_PATTERN = '/^[0-9]{1,16}$/D';
    private const LOCK_SECONDS = 10;
    /** As PledgeWriter since ChurchCRM 7.9.3: creations can deadlock more than once. */
    private const CREATE_ATTEMPTS = 5;
    /** ER_CHECKREAD and ER_LOCK_DEADLOCK: the database cancelled the transaction. */
    private const CONFLICT_CODES = [1020, 1213];
    private const FIELDS = ['externalId', 'date', 'personId', 'familyId', 'method', 'checkNumber', 'fundId', 'amount', 'lines', 'comment'];
    private const LINE_KEYS = ['fundId', 'amount'];
    private const MIN_LINES = 2;
    private const MAX_LINES = 10;
    private const MAX_TOTAL_CENTS = 99999999;

    public function __construct(private readonly CustomRoutesPlugin $plugin)
    {
    }

    /**
     * Payments dated $from or later, one element per payment (GroupKey).
     *
     * A payment split over several funds has one row (plg_plgID) per fund in
     * ChurchCRM: they become the lines of one element. The GroupKey is the only
     * stable identity: editing a payment keeps its GroupKey (its row ids may change).
     * externalId is the identifier the calling application gave when it created the
     * payment through POST /payments (see PaymentLinks), null for any other payment.
     *
     * @param mixed $from query parameter, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function payments($from): array
    {
        $this->requireFinance();
        if (!is_string($from) || !RecordSchema::isIsoDate($from)) {
            throw new HttpException(422, 'Invalid data', ['from' => 'YYYY-MM-DD date expected']);
        }
        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        PaymentLinks::ensureTable($con);

        $rows = PledgeQuery::create()
            ->filterByPledgeOrPayment('Payment')
            ->filterByDate($from, Criteria::GREATER_EQUAL)
            ->orderById()
            ->find();

        $items = [];
        foreach ($rows as $row) {
            $key = (string) $row->getGroupKey();
            if (!isset($items[$key])) {
                $items[$key] = [
                    'key' => $key,
                    'id' => (int) $row->getId(),
                    'date' => (string) $row->getDate('Y-m-d'),
                    'familyId' => self::idOrNull($row->getFamId()),
                    'personId' => self::idOrNull($row->getPerId()),
                    'method' => $row->getMethod(),
                    'checkNumber' => null,
                    'total' => 0.0,
                    'lines' => [],
                ];
            }
            $items[$key]['checkNumber'] ??= self::canonicalCheckNumber((string) $row->getCheckNo());
            $amount = (float) $row->getAmount();
            $items[$key]['total'] += $amount;
            $items[$key]['lines'][] = [
                'id' => (int) $row->getId(),
                'fundId' => (int) $row->getFundId(),
                'amount' => $amount,
                'comment' => (string) $row->getComment(),
            ];
        }

        $items = array_values($items);
        $externalIds = PaymentLinks::externalIdsByKey(array_column($items, 'key'), $con);
        foreach ($items as &$item) {
            $item['total'] = round($item['total'], 2);
            $item['externalId'] = $externalIds[$item['key']] ?? null;
        }
        unset($item);
        usort($items, fn (array $a, array $b) => [$a['date'], $a['id']] <=> [$b['date'], $b['id']]);

        return [200, ['success' => true, 'count' => count($items), 'items' => $items]];
    }

    /**
     * Every donation fund, active or not, sorted by name.
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function funds(): array
    {
        $this->requireFinance();

        $items = [];
        foreach (DonationFundQuery::create()->orderByName()->find() as $fund) {
            $items[] = [
                'id' => (int) $fund->getId(),
                'name' => (string) $fund->getName(),
                'active' => $fund->getActive() === 'true',
            ];
        }

        return [200, ['success' => true, 'count' => count($items), 'items' => $items]];
    }

    /**
     * The church's tax ID (ChurchCRM's sChurchTaxId), null when it is not set. Its
     * format is not checked: the calling application decides what it accepts.
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function church(): array
    {
        $this->requireFinance();
        $taxId = ChurchMetaData::getChurchTaxId();

        return [200, ['success' => true, 'taxId' => $taxId === '' ? null : $taxId]];
    }

    /**
     * The members of the excluded group, by identifier and name only: the one place
     * their names are returned, so that the calling application can pick the person
     * payouts are credited to.
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function excludedPersons(): array
    {
        $this->requireFinance();
        $ids = $this->plugin->getExcludedPersonIds();
        if ($ids === null) {
            throw new HttpException(503, (string) $this->plugin->getConfigurationError());
        }
        $items = RecordList::names($ids);

        return [200, ['success' => true, 'group' => $this->plugin->getExcludedGroupName(), 'count' => count($items), 'items' => $items]];
    }

    /**
     * Creates one payment, once per externalId. ChurchCRM generates the payment's
     * GroupKey: it is returned as "key" and linked to the externalId in the plugin's
     * own table (PaymentLinks). The same request again returns that key with
     * created=false, a different content under the same externalId is a 409, also
     * when the payment was deleted in ChurchCRM since. The payment has one fund line
     * (fundId and amount) or 2 to 10 (lines), one ChurchCRM row per line.
     *
     * The lookup and the creation run under a MySQL named lock (GET_LOCK), which
     * serializes simultaneous requests for one externalId, and the payment and its
     * link are written in one transaction. A check with a number and a family or a
     * person takes a second lock, so that two requests cannot record it twice.
     * Requests for other payments can still conflict in the database: the whole
     * transaction then runs again, under the same locks. ChurchCRM's rules on check
     * numbers apply to a new payment only. ChurchCRM's hooks (donation.received,
     * gift.recorded) fire after the commit, as ChurchCRM's own payment editor does.
     *
     * @param mixed $body parsed JSON body, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function createPayment($body): array
    {
        $this->requireFinance();
        if (!is_array($body) || (array_is_list($body) && !empty($body))) {
            throw new HttpException(400, 'JSON object body expected');
        }
        $payment = $this->validatePayment($body);
        $payload = $this->paymentPayload($payment);

        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        // Before any transaction: a DDL statement commits the open one.
        PaymentLinks::ensureTable($con);
        // The link table compares externalId without case: the lock must not depend on it either.
        $lockNames = [sha1(strtolower($payment['externalId']))];
        $checkOwner = $payment['familyId'] ?? ($payment['personId'] === null ? null : 'person|' . $payment['personId']);
        if ($payment['checkNumber'] !== null && $checkOwner !== null) {
            // Always after the externalId lock, so two requests cannot wait for each other.
            $lockNames[] = sha1('check|' . $checkOwner . '|' . $payment['checkNumber']);
        }

        $held = [];
        try {
            foreach ($lockNames as $lockName) {
                if (!$this->acquireLock($con, $lockName)) {
                    throw new HttpException(503, 'Payment creation busy, retry');
                }
                $held[] = $lockName;
            }
            // After the locks: the transaction must see what their previous holder committed.
            [$key, $created, $writer] = $this->transactionRetryingConflicts(
                $con,
                fn () => $this->recordPayment($payment, $payload, $con)
            );
        } finally {
            foreach (array_reverse($held) as $lockName) {
                $this->releaseLock($con, $lockName);
            }
        }
        // Only after the commit: a rolled back payment must announce nothing. The writer
        // holds the hooks while a transaction is open, and nothing else releases them.
        $writer?->releaseHooks();

        return [$created ? 201 : 200, ['success' => true, 'key' => $key, 'created' => $created]];
    }

    /**
     * One attempt: the payment already linked to the externalId, or its creation and
     * its link, inside the caller's transaction. The writer of a new payment holds its
     * hooks, for the caller to release after the commit.
     *
     * @param Payment $payment
     *
     * @return array{0: string, 1: bool, 2: PledgeWriter|null} key, created, writer of a new payment
     *
     * @throws HttpException 409 or 422
     */
    private function recordPayment(array $payment, object $payload, ConnectionInterface $con): array
    {
        $link = PaymentLinks::find($payment['externalId'], $con);
        if ($link !== null) {
            $rows = PledgeQuery::create()->filterByGroupKey($link['groupKey'])->orderById()->find($con);
            if ($link['externalId'] !== $payment['externalId'] || !$this->sameContent($rows->getArrayCopy(), $payment)) {
                throw new HttpException(409, 'externalId already used with another content');
            }

            return [$link['groupKey'], false, null];
        }
        $this->refuseRecordedCheck($payment, $con);
        $this->requireCheckNumberRule($payload);
        $writer = PledgeWriter::forCurrentUser();
        $key = $writer->create(PledgeGroupInput::fromPayload($payload));
        $this->refuseJoinedFamily($payment, $key, $con);
        PaymentLinks::insert($payment['externalId'], $key, $con);

        return [$key, true, $writer];
    }

    /**
     * Runs $work in a transaction, and again from the start when the database cancelled
     * it for a conflict, up to CREATE_ATTEMPTS times, as ChurchCRM's TransactionConflict
     * does (7.9.3, absent from 7.9.0). $work must leave nothing outside the database: a
     * cancelled attempt must announce nothing. Instance pooling is off meanwhile, so
     * that an attempt does not reuse a row a cancelled one read or changed.
     *
     * @template T
     *
     * @param \Closure(): T $work
     *
     * @return T
     */
    private function transactionRetryingConflicts(ConnectionInterface $con, \Closure $work): mixed
    {
        $turnedOff = Propel::disableInstancePooling();
        try {
            for ($attempt = 1;; $attempt++) {
                $con->beginTransaction();
                try {
                    $result = $work();
                    $con->commit();

                    return $result;
                } catch (\Throwable $e) {
                    try {
                        $this->cancelTransaction($con);
                    } catch (\Throwable) {
                        // The attempt's error is the one to report, and without a
                        // rollback there is no other attempt.
                        throw $e;
                    }
                    if ($attempt >= self::CREATE_ATTEMPTS || !self::isConflict($e)) {
                        throw $e;
                    }
                    usleep(random_int(10, 50) * 1000 * $attempt);
                }
            }
        } finally {
            if ($turnedOff) {
                Propel::enableInstancePooling();
            }
        }
    }

    /**
     * forceRollBack() and not rollBack(): after a conflict PDO can answer that no
     * transaction is open, rollBack() then does nothing without an error, and the next
     * beginTransaction() would open none.
     */
    private function cancelTransaction(ConnectionInterface $con): void
    {
        if ($con instanceof ConnectionWrapper) {
            $con->forceRollBack();
        } else {
            $con->rollBack();
        }
    }

    /** True when the error, or one it wraps, is a conflict the database reported. */
    private static function isConflict(\Throwable $e): bool
    {
        for ($cause = $e; $cause !== null; $cause = $cause->getPrevious()) {
            if ($cause instanceof \PDOException && in_array((int) ($cause->errorInfo[1] ?? 0), self::CONFLICT_CODES, true)) {
                return true;
            }
        }

        return false;
    }

    /**
     * The payload ChurchCRM's own payment editor sends (FinancialService), without a
     * deposit. PersonID is present only for a payment credited to a person: its mere
     * presence tells PledgeWriter that the caller chose who gave.
     *
     * @param Payment $payment
     */
    private function paymentPayload(array $payment): object
    {
        $payload = (object) [
            'type' => 'Payment',
            'iMethod' => $payment['method'],
            'FamilyID' => $payment['familyId'],
            'iCheckNo' => $payment['checkNumber'],
            'Date' => $payment['date'],
            'FYID' => FiscalYearUtils::getFiscalYearIdForDate($payment['date']),
            'DepositID' => null,
            'FundSplit' => array_map(fn (array $line) => (object) [
                'FundID' => $line['fundId'],
                'Amount' => $line['amount'],
                'Comment' => $payment['comment'],
            ], $payment['lines']),
        ];
        if ($payment['personId'] !== null) {
            $payload->PersonID = $payment['personId'];
        }

        return $payload;
    }

    /**
     * ChurchCRM's duplicate rule, one check number per family at any date, extended
     * to the person credited: they may have no family, or have changed family. Asked
     * apart from validateChecks(), so that this refusal has its own fixed message,
     * which the calling application relies on. For a new payment only: the rows of
     * a replayed one would match themselves.
     *
     * @param Payment $payment
     *
     * @throws HttpException 422 when the family or the person already has a row with this number
     */
    private function refuseRecordedCheck(array $payment, ConnectionInterface $con): void
    {
        ['checkNumber' => $number, 'familyId' => $familyId, 'personId' => $personId] = $payment;
        if ($number === null) {
            return;
        }
        if (
            ($familyId !== null && (new FinancialService())->locateFamilyCheck($number, (string) $familyId) > 0)
            || ($personId !== null && PledgeQuery::create()->filterByCheckNo($number)->filterByPerId($personId)->count($con) > 0)
        ) {
            throw new HttpException(422, 'Invalid data', ['checkNumber' => 'already recorded for this family']);
        }
    }

    /**
     * PledgeWriter refuses a family that is no longer the person's, but a person
     * without a family who joined one since the request was read would be credited
     * with it: unseen by the check number rule, and against a "familyId": null sent.
     *
     * @param Payment $payment
     *
     * @throws \RuntimeException so that the payment is rolled back; a retry reads the new family
     */
    private function refuseJoinedFamily(array $payment, string $key, ConnectionInterface $con): void
    {
        if ($payment['personId'] === null || $payment['familyId'] !== null) {
            return;
        }
        if (PledgeQuery::create()->filterByGroupKey($key)->filterByFamId(null, Criteria::ISNOTNULL)->count($con) > 0) {
            throw new \RuntimeException('The person joined a family during the request');
        }
    }

    /**
     * ChurchCRM's rules on check numbers, as its own payment editor applies them.
     * The one left to fail here is bRequireCheckNumber: a CHECK payment without a
     * number is refused when the setting is on. Nothing from ChurchCRM's message
     * goes out.
     *
     * Asked without PersonID: the family is already the person's and duplicates are
     * refuseRecordedCheck()'s. With it, ChurchCRM reads the person again under a
     * shared lock, which deadlocks two payments of one person, and refuses here a
     * number of a family they have joined since.
     *
     * @throws HttpException 422 on a CHECK payment the rule refuses, 403 if the
     *                       Finance permission is refused here
     */
    private function requireCheckNumberRule(object $payload): void
    {
        $withoutPerson = clone $payload;
        unset($withoutPerson->PersonID);
        try {
            (new FinancialService())->validateChecks($withoutPerson);
        } catch (\Throwable $e) {
            if (self::isConflict($e)) {
                throw $e;
            }
            if ($e->getCode() === 401) {
                throw new HttpException(403, 'Finance permission required');
            }
            throw new HttpException(422, 'Invalid data', ['checkNumber' => 'check number required by this ChurchCRM for a CHECK payment']);
        }
    }

    /**
     * Both forms become one list of lines, sorted by fund: the single fund form
     * (fundId and amount) is one line.
     *
     * @param array<mixed> $body
     *
     * @return Payment
     */
    private function validatePayment(array $body): array
    {
        $errors = [];
        foreach (array_keys($body) as $key) {
            if (!in_array($key, self::FIELDS, true)) {
                $errors[(string) $key] = 'unknown field';
            }
        }

        $externalId = $body['externalId'] ?? null;
        if (!is_string($externalId) || preg_match(self::EXTERNAL_ID_PATTERN, $externalId) !== 1) {
            $errors['externalId'] = 'required, 1 to 50 characters from A-Z a-z 0-9 _ -';
        }
        $date = $body['date'] ?? null;
        if (!is_string($date) || !RecordSchema::isIsoDate($date)) {
            $errors['date'] = 'YYYY-MM-DD date expected';
        }
        $method = $body['method'] ?? null;
        if (!is_string($method) || !in_array($method, self::METHODS, true)) {
            $errors['method'] = 'one of ' . implode(', ', self::METHODS);
        }
        $comment = $body['comment'] ?? '';
        // plg_comment is a 3-byte utf8 column: a 4-byte character (emoji) cannot be stored.
        if (!is_string($comment) || mb_strlen($comment) > 200 || preg_match('/[\x{10000}-\x{10FFFF}]/u', $comment) === 1) {
            $errors['comment'] = 'text of 200 characters at most, without emoji';
        }
        $checkNumber = $this->validateCheckNumber($body, $errors);
        $lines = $this->validateLines($body, $errors);
        $donor = $this->validateDonor($body, $errors);
        if (!empty($errors)) {
            throw new HttpException(422, 'Invalid data', $errors);
        }

        return [
            'externalId' => (string) $externalId,
            'date' => (string) $date,
            'personId' => $donor['personId'],
            'familyId' => $donor['familyId'],
            'familySent' => array_key_exists('familyId', $body),
            'method' => (string) $method,
            'checkNumber' => $checkNumber,
            'lines' => $lines,
            'comment' => (string) $comment,
        ];
    }

    /**
     * Who the payment is credited to. With a "personId", the family is the one that
     * person has (or none) and "familyId" may be left out; sent, it must be that
     * family. Without one, "familyId" must be present: an explicit null creates a
     * payment without family. A person of the excluded group is accepted: payouts
     * are credited to one. Adds the invalid fields to $errors, with a fixed message.
     *
     * @param array<mixed> $body
     * @param array<string, string> $errors
     *
     * @return array{personId: int|null, familyId: int|null}
     */
    private function validateDonor(array $body, array &$errors): array
    {
        $familySent = array_key_exists('familyId', $body);
        $familyId = $body['familyId'] ?? null;
        $hasPerson = array_key_exists('personId', $body);
        $personId = $body['personId'] ?? null;
        $person = is_int($personId) ? PersonQuery::create()->findPk($personId) : null;

        if ($person !== null) {
            // "No family" is 0 before ChurchCRM 7.9.3, NULL since.
            $own = self::idOrNull($person->getFamId());
            if ($familySent && $familyId !== $own) {
                $errors['personId'] = 'not in this family';
            }

            return ['personId' => (int) $person->getId(), 'familyId' => $own];
        }
        if ($hasPerson) {
            $errors['personId'] = 'existing person ID expected';
        }
        $isFamily = is_int($familyId) && FamilyQuery::create()->findPk($familyId) !== null;
        if ((!$familySent && !$hasPerson) || ($familyId !== null && !$isFamily)) {
            $errors['familyId'] = 'existing family ID, or null, expected';
        }

        return ['personId' => null, 'familyId' => $isFamily ? (int) $familyId : null];
    }

    /**
     * The optional "checkNumber" of a CHECK payment, in its canonical form. Adds
     * the invalid field to $errors, with a fixed message.
     *
     * @param array<mixed> $body
     * @param array<string, string> $errors
     *
     * @return string|null null when not sent or not valid
     */
    private function validateCheckNumber(array $body, array &$errors): ?string
    {
        if (!array_key_exists('checkNumber', $body)) {
            return null;
        }
        $raw = $body['checkNumber'];
        $number = is_string($raw) && preg_match(self::CHECK_NUMBER_PATTERN, $raw) === 1 ? self::canonicalCheckNumber($raw) : null;
        if ($number === null) {
            $errors['checkNumber'] = 'text of 1 to 16 digits, not only zeros';
        } elseif (in_array($body['method'] ?? null, ['CASH', 'BANKDRAFT'], true)) {
            $errors['checkNumber'] = 'only for a CHECK payment';
        }

        return $number;
    }

    /**
     * The fund lines of the body: "lines", or "fundId" and "amount" (one line),
     * never both. Adds the invalid fields to $errors, with a fixed message.
     *
     * @param array<mixed> $body
     * @param array<string, string> $errors
     *
     * @return list<Line> sorted by fund
     */
    private function validateLines(array $body, array &$errors): array
    {
        $hasLines = array_key_exists('lines', $body);
        $hasSingle = array_key_exists('fundId', $body) || array_key_exists('amount', $body);
        if ($hasLines && $hasSingle) {
            $errors['lines'] = 'send either lines, or fundId and amount, not both';

            return [];
        }
        if ($hasLines) {
            return $this->validateLineList($body['lines'], $errors);
        }

        if (!$hasSingle) {
            $errors['lines'] = 'send lines, or fundId and amount';
        }
        $line = ['fundId' => 0, 'amount' => ''];
        $fundId = $body['fundId'] ?? null;
        if (is_int($fundId) && DonationFundQuery::create()->findPk($fundId) !== null) {
            $line['fundId'] = $fundId;
        } else {
            $errors['fundId'] = 'existing fund ID expected';
        }
        $amount = $body['amount'] ?? null;
        if (is_string($amount) && self::isAmount($amount)) {
            $line['amount'] = $amount;
        } else {
            $errors['amount'] = 'decimal text from 0.01 to 999999.99, 2 decimals at most';
        }

        return [$line];
    }

    /**
     * @param mixed $raw the "lines" value, validated here
     * @param array<string, string> $errors
     *
     * @return list<Line> sorted by fund
     */
    private function validateLineList($raw, array &$errors): array
    {
        if (!is_array($raw) || !array_is_list($raw) || count($raw) < self::MIN_LINES || count($raw) > self::MAX_LINES) {
            $errors['lines'] = 'list of ' . self::MIN_LINES . ' to ' . self::MAX_LINES . ' lines expected';

            return [];
        }

        $lines = [];
        $totalCents = 0;
        foreach ($raw as $item) {
            $line = $this->validateLine($item);
            if ($line === null) {
                $errors['lines'] = 'each line must be an object with an existing fundId (integer) and an amount (decimal text from 0.01 to 999999.99), and nothing else';

                return [];
            }
            $lines[] = $line;
            $totalCents += self::cents($line['amount']);
        }
        if (count(array_unique(array_column($lines, 'fundId'))) !== count($lines)) {
            $errors['lines'] = 'each fund at most once';

            return [];
        }
        if ($totalCents > self::MAX_TOTAL_CENTS) {
            $errors['lines'] = 'sum of the amounts of 999999.99 at most';

            return [];
        }
        usort($lines, fn (array $a, array $b) => $a['fundId'] <=> $b['fundId']);

        return $lines;
    }

    /**
     * @param mixed $item one element of "lines"
     *
     * @return Line|null null when the element is not valid
     */
    private function validateLine($item): ?array
    {
        if (!is_array($item) || array_is_list($item) || array_diff(array_keys($item), self::LINE_KEYS) !== []) {
            return null;
        }
        $fundId = $item['fundId'] ?? null;
        $amount = $item['amount'] ?? null;
        if (!is_int($fundId) || !is_string($amount) || !self::isAmount($amount) || DonationFundQuery::create()->findPk($fundId) === null) {
            return null;
        }

        return ['fundId' => $fundId, 'amount' => $amount];
    }

    /** A ChurchCRM reference column: NULL or 0 both mean none. */
    private static function idOrNull(int|string|null $id): ?int
    {
        return (int) $id > 0 ? (int) $id : null;
    }

    /**
     * A check number without its leading zeros, as ChurchCRM's integer column keeps
     * it, or null for none (empty, or zeros only).
     */
    private static function canonicalCheckNumber(string $number): ?string
    {
        $number = ltrim($number, '0');

        return $number === '' ? null : $number;
    }

    /** Decimal text, 0.01 to 999999.99, 2 decimals at most, no sign, no exponent. */
    private static function isAmount(string $value): bool
    {
        return preg_match(self::AMOUNT_PATTERN, $value) === 1 && self::cents($value) >= 1;
    }

    private static function cents(string $amount): int
    {
        return (int) round((float) $amount * 100);
    }

    /**
     * True when the stored rows are exactly the payment that was asked for: as
     * many rows as lines (so none when the payment was deleted in ChurchCRM), the
     * same fund and amount for each (in any order), and on every row the same
     * date, person, method, check number and comment. The family is compared only
     * when the request sent it: without it, a person who changed family since still
     * matches. The identity (externalId and key) is the link's, checked by the caller.
     *
     * @param array<\ChurchCRM\model\ChurchCRM\Pledge> $rows
     * @param Payment $payment
     */
    private function sameContent(array $rows, array $payment): bool
    {
        if (count($rows) !== count($payment['lines'])) {
            return false;
        }
        $stored = [];
        foreach ($rows as $row) {
            if (
                (string) $row->getDate('Y-m-d') !== $payment['date']
                || self::idOrNull($row->getPerId()) !== $payment['personId']
                || ($payment['familySent'] && self::idOrNull($row->getFamId()) !== $payment['familyId'])
                || $row->getMethod() !== $payment['method']
                || self::canonicalCheckNumber((string) $row->getCheckNo()) !== $payment['checkNumber']
                || (string) $row->getComment() !== $payment['comment']
            ) {
                return false;
            }
            $stored[] = [(int) $row->getFundId(), self::cents((string) $row->getAmount())];
        }
        sort($stored);
        $asked = array_map(fn (array $line) => [$line['fundId'], self::cents($line['amount'])], $payment['lines']);
        sort($asked);

        return $stored === $asked;
    }

    private function acquireLock(ConnectionInterface $con, string $name): bool
    {
        $stmt = $con->prepare('SELECT GET_LOCK(?, ' . self::LOCK_SECONDS . ')');
        $stmt->execute([$name]);
        $row = $stmt->fetch(\PDO::FETCH_NUM);

        return is_array($row) && (int) $row[0] === 1;
    }

    private function releaseLock(ConnectionInterface $con, string $name): void
    {
        $stmt = $con->prepare('SELECT RELEASE_LOCK(?)');
        $stmt->execute([$name]);
    }

    /**
     * @throws HttpException 403 without the Finance permission (also when the
     *                       Finance module is turned off in ChurchCRM)
     */
    private function requireFinance(): void
    {
        if (!AuthenticationManager::getCurrentUser()->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }
    }
}
