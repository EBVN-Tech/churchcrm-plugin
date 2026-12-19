<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\model\ChurchCRM\DonationFundQuery;
use ChurchCRM\model\ChurchCRM\FamilyQuery;
use ChurchCRM\model\ChurchCRM\Map\PledgeTableMap;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use ChurchCRM\Service\FinancialService;
use ChurchCRM\Utils\FiscalYearUtils;
use Propel\Runtime\ActiveQuery\Criteria;
use Propel\Runtime\Connection\ConnectionInterface;
use Propel\Runtime\Propel;

/**
 * Finance routes: payments (read, create once) and donation funds (read). Each
 * method returns [HTTP code, JSON body] or throws an HttpException.
 *
 * All need the Finance permission of the API key's account, as ChurchCRM's
 * own finance pages do. No amount or comment is ever logged or put in an error.
 *
 * @phpstan-type Line array{fundId: int, amount: string}
 * @phpstan-type Payment array{externalId: string, date: string, familyId: int|null, method: string, lines: list<Line>, comment: string}
 */
class FinanceController
{
    private const EXTERNAL_ID_PATTERN = '/^[A-Za-z0-9_-]{1,50}$/D';
    private const AMOUNT_PATTERN = '/^[0-9]{1,6}(\.[0-9]{1,2})?$/D';
    private const METHODS = ['CASH', 'CHECK', 'BANKDRAFT'];
    private const INSERT_METHOD = 'insertPledgeorPayment';
    private const KEY_PREFIX = 'ext|';
    private const LOCK_SECONDS = 10;
    private const FIELDS = ['externalId', 'date', 'familyId', 'method', 'fundId', 'amount', 'lines', 'comment'];
    private const LINE_KEYS = ['fundId', 'amount'];
    private const MIN_LINES = 2;
    private const MAX_LINES = 10;
    private const MAX_TOTAL_CENTS = 99999999;

    /**
     * Payments dated $from or later, one element per payment (GroupKey).
     *
     * A payment split over several funds has one row (plg_plgID) per fund in
     * ChurchCRM: they become the lines of one element. The GroupKey is the only
     * stable identity: editing a payment deletes its rows and inserts them again
     * under the same GroupKey, with new plg_plgID values.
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

        $rows = PledgeQuery::create()
            ->filterByPledgeOrPayment('Payment')
            ->filterByDate($from, Criteria::GREATER_EQUAL)
            ->orderById()
            ->find();

        $items = [];
        foreach ($rows as $row) {
            $key = (string) $row->getGroupKey();
            if (!isset($items[$key])) {
                $familyId = (int) $row->getFamId();
                $items[$key] = [
                    'key' => $key,
                    'id' => (int) $row->getId(),
                    'date' => (string) $row->getDate('Y-m-d'),
                    'familyId' => $familyId > 0 ? $familyId : null,
                    'method' => $row->getMethod(),
                    'total' => 0.0,
                    'lines' => [],
                ];
            }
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
        foreach ($items as &$item) {
            $item['total'] = round($item['total'], 2);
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
     * Creates one payment, once per externalId. The payment's GroupKey is
     * "ext|<externalId>": the same request again returns it with created=false,
     * a different content under the same externalId is a 409. The payment has one
     * fund line (fundId and amount) or 2 to 10 (lines), one ChurchCRM row per line.
     *
     * ChurchCRM has no unique index on the GroupKey, so the lookup and the
     * creation run under a MySQL named lock (GET_LOCK), which also serializes
     * simultaneous requests.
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
        if (!self::canInsertPayment()) {
            // ChurchCRM 7.9.0 removes this method (see docs/SPEC.md).
            throw new HttpException(501, 'This ChurchCRM version is not supported by this route');
        }

        $groupKey = self::KEY_PREFIX . $payment['externalId'];
        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        // plg_GroupKey is compared without case: the lock must not depend on it either.
        $lockName = sha1(strtolower($groupKey));
        if (!$this->acquireLock($con, $lockName)) {
            throw new HttpException(503, 'Payment creation busy, retry');
        }

        try {
            $con->beginTransaction();
            try {
                $existing = PledgeQuery::create()->filterByGroupKey($groupKey)->orderById()->find($con);
                if (count($existing) > 0) {
                    $created = false;
                    if (!$this->sameContent($existing->getArrayCopy(), $payment, $groupKey)) {
                        throw new HttpException(409, 'externalId already used with another content');
                    }
                } else {
                    $this->insertPayment($payment, $groupKey);
                    $created = true;
                }
                $con->commit();
            } catch (\Throwable $e) {
                $con->rollBack();
                throw $e;
            }
        } finally {
            $this->releaseLock($con, $lockName);
        }

        return [$created ? 201 : 200, ['success' => true, 'key' => $groupKey, 'created' => $created]];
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
        $lines = $this->validateLines($body, $errors);
        // familyId must be present: an explicit null creates a payment without family.
        $familyId = $body['familyId'] ?? null;
        if (!array_key_exists('familyId', $body) || ($familyId !== null && (!is_int($familyId) || FamilyQuery::create()->findPk($familyId) === null))) {
            $errors['familyId'] = 'existing family ID, or null, expected';
        }
        if (!empty($errors)) {
            throw new HttpException(422, 'Invalid data', $errors);
        }

        return [
            'externalId' => (string) $externalId,
            'date' => (string) $date,
            'familyId' => $familyId === null ? null : (int) $familyId,
            'method' => (string) $method,
            'lines' => $lines,
            'comment' => (string) $comment,
        ];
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

    /**
     * Reflection, not method_exists(): the method exists in the ChurchCRM version
     * PHPStan analyses against, and not in a later one.
     */
    private static function canInsertPayment(): bool
    {
        $class = new \ReflectionClass(FinancialService::class);

        return $class->hasMethod(self::INSERT_METHOD) && $class->getMethod(self::INSERT_METHOD)->isPublic();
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
     * many rows as lines, the same fund and amount for each (in any order), and
     * on every row the same GroupKey (to the letter: the database compares it
     * without case), date, family, method and comment.
     *
     * @param array<\ChurchCRM\model\ChurchCRM\Pledge> $rows
     * @param Payment $payment
     */
    private function sameContent(array $rows, array $payment, string $groupKey): bool
    {
        if (count($rows) !== count($payment['lines'])) {
            return false;
        }
        $stored = [];
        foreach ($rows as $row) {
            $familyId = (int) $row->getFamId();
            if (
                (string) $row->getGroupKey() !== $groupKey
                || (string) $row->getDate('Y-m-d') !== $payment['date']
                || ($familyId > 0 ? $familyId : null) !== $payment['familyId']
                || $row->getMethod() !== $payment['method']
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

    /**
     * Creates the rows through ChurchCRM's own service, as its payment editor does
     * (history, DONATION_RECEIVED hook): one row per line, all under the same
     * GroupKey. It skips validateChecks(): a CHECK payment needs no check number.
     *
     * @param Payment $payment
     */
    private function insertPayment(array $payment, string $groupKey): void
    {
        $data = (object) [
            'type' => 'Payment',
            'iMethod' => $payment['method'],
            'FamilyID' => $payment['familyId'],
            'Date' => $payment['date'],
            'FYID' => FiscalYearUtils::getFiscalYearIdForDate($payment['date']),
            'DepositID' => null,
            'FundSplit' => array_map(fn (array $line) => (object) [
                'FundID' => $line['fundId'],
                'Amount' => $line['amount'],
                'Comment' => $payment['comment'],
            ], $payment['lines']),
        ];
        (new FinancialService())->insertPledgeorPayment($data, $groupKey);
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
