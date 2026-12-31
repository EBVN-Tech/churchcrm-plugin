<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\dto\PledgeGroupInput;
use ChurchCRM\dto\SystemConfig;
use ChurchCRM\model\ChurchCRM\DonationFundQuery;
use ChurchCRM\model\ChurchCRM\Map\PledgeTableMap;
use ChurchCRM\model\ChurchCRM\PersonQuery;
use ChurchCRM\model\ChurchCRM\Pledge;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use ChurchCRM\Service\FinanceAuditService;
use ChurchCRM\Service\PledgeWriter;
use Propel\Runtime\ActiveQuery\Criteria;
use Propel\Runtime\Connection\ConnectionInterface;
use Propel\Runtime\Propel;

/**
 * Pledge routes: the pledges of one year, with what was paid to the pledged funds,
 * and the creation, change and deletion of a pledge. A pledge is never counted as
 * a payment, and no write touches one. Each method returns [HTTP code, JSON body]
 * or throws an HttpException.
 *
 * Writes go through ChurchCRM's PledgeWriter, under a named lock per donor, fund
 * and fiscal year, in one transaction. One pledge is one group key and fund.
 *
 * All need the Finance permission of the API key's account. No amount, name or
 * group key is ever logged or put in an error.
 *
 * @phpstan-type PledgeLine array{key: string, fundId: int, personId: int|null, familyId: int|null, amount: string, date: string}
 * @phpstan-type Given array{personId: int|null, familyId: int|null, fundId: int, amount: string}
 * @phpstan-type Allocation array{fundId: int, amount: float, nonDeductible: float, comment: string, installmentAmount: float|null, rowId: int|null}
 */
class PledgeController
{
    private const YEAR_PATTERN = '/^[0-9]{4}$/D';
    private const MIN_YEAR = 1997;
    private const MAX_YEAR = 2155;
    /** As ChurchCRM's FiscalYearUtils when the fiscal year starts in January: ID = year - 1996. */
    private const FISCAL_YEAR_OFFSET = 1996;
    /** plg_GroupKey is a varchar(64). */
    private const MAX_KEY_LENGTH = 64;
    /**
     * What PledgeWriter::replace() takes from one input for every row it writes, and
     * the installment amount, which it drops when that input has no period.
     * TransferReference exists since ChurchCRM 7.9.3.
     */
    private const ROW_FIELDS = [
        'Date', 'Method', 'Schedule', 'CheckNo', 'TransferReference', 'ScanString', 'AutId',
        'FirstInstallment', 'LastInstallment', 'InstallmentAmount', 'ImportBatchId',
    ];

    /**
     * The pledges of the fiscal year, one element per group key and fund, and the
     * payments of the same fiscal year summed by person, family and fund, for the
     * pledged funds only. Rows are selected on their fiscal year, never their date.
     * firstYear is the first year that has a pledge, null when there is none.
     *
     * @param mixed $year query parameter, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function pledges($year): array
    {
        FinanceSupport::requireFinance();
        $year = $this->validateYear($year);
        $this->requireCalendarFiscalYear();

        $fiscalYearId = $year - self::FISCAL_YEAR_OFFSET;
        $pledges = $this->pledgeLines($fiscalYearId);
        $fundIds = array_values(array_unique(array_column($pledges, 'fundId')));

        return [200, [
            'success' => true,
            'year' => $year,
            'firstYear' => $this->firstPledgeYear(),
            'pledges' => $pledges,
            'payments' => $this->givenAmounts($fiscalYearId, $fundIds),
        ]];
    }

    /**
     * Records one pledge of a person, in the family they have if any. One per
     * person, fund and year: ChurchCRM itself does not enforce it. ChurchCRM's
     * donation.received hook fires after the commit.
     *
     * @param mixed $body parsed JSON body, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function createPledge($body): array
    {
        FinanceSupport::requireFinance();
        $pledge = $this->validateNewPledge($this->requireObject($body));
        $this->requireCalendarFiscalYear();

        $fiscalYearId = $pledge['year'] - self::FISCAL_YEAR_OFFSET;
        $donor = ['personId' => $pledge['personId'], 'familyId' => null];
        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);

        [$key, $writer] = $this->lockedTransaction(
            $con,
            self::lockName($donor, $pledge['fundId'], $fiscalYearId),
            function () use ($pledge, $donor, $fiscalYearId, $con): array {
                $this->refuseSecondPledge($donor, $pledge['fundId'], $fiscalYearId, $con);
                $writer = PledgeWriter::forCurrentUser();
                $key = $writer->create(new PledgeGroupInput(
                    type: 'Pledge',
                    familyId: null,
                    date: $pledge['date'],
                    funds: [self::allocation($pledge['fundId'], $pledge['cents'], 0, '', null, null)],
                    fyId: $fiscalYearId,
                    personId: $pledge['personId'],
                    personGiven: true,
                ));

                return [$key, $writer];
            }
        );
        $writer->releaseHooks();

        return [201, ['success' => true, 'key' => $key]];
    }

    /**
     * Changes the amount of a pledge, its fund, or both, under the same key. Donor,
     * recorded family, fiscal year, date, comment, schedule and the other funds of
     * the key stay; the non-deductible part is brought down to the new amount if
     * above it. Rows of the same fund become one row. The same request again, after
     * it succeeded, writes nothing.
     *
     * @param mixed $body parsed JSON body, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function updatePledge($body): array
    {
        FinanceSupport::requireFinance();
        $change = $this->validateChange($this->requireObject($body));
        $this->requireCalendarFiscalYear();
        ['key' => $key, 'fundId' => $fundId, 'newFundId' => $newFundId, 'cents' => $cents] = $change;

        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        $rows = $this->keyRows($key, $con);
        $found = [...self::pledgeRows($rows, $fundId), ...self::pledgeRows($rows, $newFundId)];
        if ($found === []) {
            throw self::unknownPledge();
        }

        $writer = $this->lockedTransaction(
            $con,
            self::lockName(self::donorOf($found[0]), $newFundId, (int) $found[0]->getFyId()),
            function () use ($key, $fundId, $newFundId, $cents, $con): ?PledgeWriter {
                $rows = $this->keyRows($key, $con, true);
                $current = self::pledgeRows($rows, $fundId);
                $target = self::pledgeRows($rows, $newFundId);
                if ($current === [] && $target === []) {
                    throw self::unknownPledge();
                }
                self::refuseSharedKey($rows);
                $donor = self::donorOf($rows[0]);
                if (self::isDonorless($donor)) {
                    throw new HttpException(409, 'Pledge cannot be changed', ['donor' => 'missing']);
                }
                // Already as asked: in one row on the fund, and no longer on the fund it came from.
                $stored = array_sum(array_map(self::amountCents(...), $target));
                if ($stored === $cents && ($fundId === $newFundId ? count($target) === 1 : $current === [])) {
                    return null;
                }
                if ($current === []) {
                    throw self::unknownPledge();
                }
                if ($fundId !== $newFundId) {
                    $this->refuseSecondPledge($donor, $newFundId, (int) $rows[0]->getFyId(), $con);
                }

                $allocations = array_map(self::keptAllocation(...), self::rowsOutside($rows, $fundId));
                $allocations[] = self::changedAllocation($current, $newFundId, $cents);
                $writer = PledgeWriter::forCurrentUser();
                $this->rewrite($writer, $key, $rows, $current[0], $allocations, $con);

                return $writer;
            }
        );
        $writer?->releaseHooks();

        return [200, ['success' => true, 'key' => $key]];
    }

    /**
     * Removes one fund from a pledge; the pledge itself goes with its last fund.
     *
     * @param mixed $body parsed JSON body, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function deletePledge($body): array
    {
        FinanceSupport::requireFinance();
        ['key' => $key, 'fundId' => $fundId] = $this->validateDeletion($this->requireObject($body));
        $this->requireCalendarFiscalYear();

        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        $found = self::pledgeRows($this->keyRows($key, $con), $fundId);
        if ($found === []) {
            throw self::unknownPledge();
        }

        $writer = $this->lockedTransaction(
            $con,
            self::lockName(self::donorOf($found[0]), $fundId, (int) $found[0]->getFyId()),
            function () use ($key, $fundId, $con): PledgeWriter {
                $rows = $this->keyRows($key, $con, true);
                $removed = self::pledgeRows($rows, $fundId);
                if ($removed === []) {
                    throw self::unknownPledge();
                }
                self::refuseSharedKey($rows);
                $writer = PledgeWriter::forCurrentUser();
                $kept = self::rowsOutside($rows, $fundId);
                if ($kept === []) {
                    $writer->delete($key);
                } elseif (self::isDonorless(self::donorOf($rows[0]))) {
                    $this->removeRows($key, $rows, $removed, $con);
                } else {
                    $this->rewrite($writer, $key, $rows, $kept[0], array_map(self::keptAllocation(...), $kept), $con);
                }

                return $writer;
            }
        );
        $writer->releaseHooks();

        return [200, ['success' => true, 'key' => $key]];
    }

    /**
     * Runs $work under the named lock, in a transaction run again on a database
     * conflict. $work must announce nothing: hooks are released by the caller.
     *
     * @template T
     *
     * @param \Closure(): T $work
     *
     * @return T
     *
     * @throws HttpException 503 when the lock is not obtained in time
     */
    private function lockedTransaction(ConnectionInterface $con, string $lockName, \Closure $work): mixed
    {
        if (!FinanceTransaction::acquireLock($con, $lockName)) {
            throw new HttpException(503, 'Pledge write busy, retry');
        }
        try {
            return FinanceTransaction::transactionRetryingConflicts($con, $work);
        } finally {
            FinanceTransaction::releaseLock($con, $lockName);
        }
    }

    /**
     * Every row ChurchCRM's writer would act on for this key: the database compares
     * keys without case. Empty unless a row holds exactly the key sent.
     *
     * @return list<Pledge> payments included
     */
    private function keyRows(string $key, ConnectionInterface $con, bool $forUpdate = false): array
    {
        // EQUAL: a "%" in the key must not become a pattern.
        $query = PledgeQuery::create()->filterByGroupKey($key, Criteria::EQUAL)->orderById();
        if ($forUpdate) {
            $query->lockForUpdate();
        }
        $rows = array_values(iterator_to_array($query->find($con)));
        foreach ($rows as $row) {
            if ($row->getGroupKey() === $key) {
                return $rows;
            }
        }

        return [];
    }

    /**
     * Writes the group again through ChurchCRM's writer: the rows left out of
     * $allocations are deleted. Who gave is not sent, so the writer keeps the donor
     * and the recorded family. The writer gives every row the same date, method,
     * schedule…: each row it kept then gets its own back, and a row it added keeps
     * those of $source.
     *
     * @param non-empty-list<Pledge> $rows every row of the key, locked
     * @param Pledge $source the row of $rows the input is made from
     * @param list<Allocation> $allocations
     */
    private function rewrite(PledgeWriter $writer, string $key, array $rows, Pledge $source, array $allocations, ConnectionInterface $con): void
    {
        $own = [];
        foreach ($rows as $row) {
            // "No family" stored as 0 before ChurchCRM 7.9.3: the writer would look for family 0.
            if ($row->getFamId() === 0) {
                $row->setFamId(null)->save($con);
            }
            $own[(int) $row->getId()] = array_intersect_key($row->toArray(), array_flip(self::ROW_FIELDS));
        }
        // By row id, 0 for the row the writer adds: a merged row holds the amounts of several.
        $installments = array_column($allocations, 'installmentAmount', 'rowId');

        $input = PledgeGroupInput::fromPayload((object) [
            'type' => 'Pledge',
            'Date' => $source->getDate('Y-m-d'),
            'FYID' => $source->getFyId(),
            'iMethod' => $source->getMethod(),
            'schedule' => $source->getSchedule(),
            'iCheckNo' => $source->getCheckNo(),
            'tScanString' => $source->getScanString(),
            'iAutID' => $source->getAutId(),
            // Absent from ChurchCRM 7.9.0, so not read through its getter.
            'transferReference' => $source->toArray()['TransferReference'] ?? null,
        ]);
        $input->firstInstallment = $source->getFirstInstallment('Y-m-d');
        $input->lastInstallment = $source->getLastInstallment('Y-m-d');
        $input->funds = $allocations;
        $writer->replace($key, $input);

        $written = (new FinanceAuditService())->snapshotGroup($key, $con);
        $restored = false;
        foreach ($this->keyRows($key, $con, true) as $row) {
            $id = (int) $row->getId();
            $fields = $own[$id] ?? $own[(int) $source->getId()];
            // As the column is read, a decimal text: a float would always look like a change.
            $installment = $installments[isset($own[$id]) ? $id : 0];
            $fields['InstallmentAmount'] = $installment === null ? null : number_format($installment, 2, '.', '');
            $row->fromArray($fields);
            if ($row->isModified()) {
                $row->save($con);
                $restored = true;
            }
        }
        // The writer logged the rows as it wrote them: the log must end on what is stored.
        if ($restored) {
            $this->recordEdit($key, $written, $con);
        }
    }

    /**
     * Deletes some rows of a pledge that has no donor, which PledgeWriter::replace()
     * refuses to write, and records it in the finance audit log.
     *
     * @param list<Pledge> $rows every row of the key, locked
     * @param list<Pledge> $removed
     */
    private function removeRows(string $key, array $rows, array $removed, ConnectionInterface $con): void
    {
        $before = array_map(FinanceAuditService::snapshotRow(...), $rows);
        foreach ($removed as $row) {
            $row->delete($con);
        }
        $this->recordEdit($key, $before, $con);
    }

    /**
     * Logs a change made outside PledgeWriter in the finance audit log, as the
     * writer logs an edit.
     *
     * @param array<int, array<string, mixed>> $before the rows of the key before the change
     */
    private function recordEdit(string $key, array $before, ConnectionInterface $con): void
    {
        $audit = new FinanceAuditService();
        $audit->record(
            'pledge.update',
            FinanceAuditService::ENTITY_PLEDGE_GROUP,
            $key,
            $before,
            $audit->snapshotGroup($key, $con),
            (int) AuthenticationManager::getCurrentUser()->getId(),
            $con
        );
    }

    /**
     * @param array{personId: int|null, familyId: int|null} $donor
     *
     * @throws HttpException 409 when the donor already has a pledge for this fund and year
     */
    private function refuseSecondPledge(array $donor, int $fundId, int $fiscalYearId, ConnectionInterface $con): void
    {
        $query = PledgeQuery::create()
            ->filterByPledgeOrPayment('Pledge')
            ->filterByFundId($fundId)
            ->filterByFyId($fiscalYearId);
        if ($donor['personId'] !== null) {
            $query->filterByPerId($donor['personId']);
        } else {
            $query->filterByFamId($donor['familyId']);
        }
        foreach ($query->find($con) as $row) {
            // A family's own pledge is one without person.
            if (self::donorOf($row)['personId'] === $donor['personId']) {
                throw new HttpException(409, 'Pledge already recorded', ['pledge' => 'already recorded']);
            }
        }
    }

    /**
     * ChurchCRM's writer replaces and deletes every row of a key, and gives them
     * all the donor and fiscal year of the first: a key that mixes them, or a
     * payment with a pledge, is never written.
     *
     * @param list<Pledge> $rows
     *
     * @throws HttpException 409
     */
    private static function refuseSharedKey(array $rows): void
    {
        $owners = array_map(
            fn (Pledge $row) => [$row->getPledgeOrPayment(), self::donorOf($row), (int) $row->getFyId()],
            $rows
        );
        if (count(array_unique(array_map(serialize(...), $owners))) > 1) {
            throw new HttpException(409, 'Pledge cannot be changed', ['key' => 'shared']);
        }
    }

    /**
     * @param list<Pledge> $rows
     *
     * @return list<Pledge> the pledge rows of this fund
     */
    private static function pledgeRows(array $rows, int $fundId): array
    {
        return array_values(array_filter(
            $rows,
            fn (Pledge $row) => $row->getPledgeOrPayment() === 'Pledge' && (int) $row->getFundId() === $fundId
        ));
    }

    /**
     * @param list<Pledge> $rows
     *
     * @return list<Pledge> the rows of the other funds
     */
    private static function rowsOutside(array $rows, int $fundId): array
    {
        return array_values(array_filter($rows, fn (Pledge $row) => (int) $row->getFundId() !== $fundId));
    }

    /**
     * The person who pledged, else the family (a pledge entered in ChurchCRM
     * without a person).
     *
     * @return array{personId: int|null, familyId: int|null}
     */
    private static function donorOf(Pledge $row): array
    {
        return [
            'personId' => FinanceSupport::idOrNull($row->getPerId()),
            'familyId' => FinanceSupport::idOrNull($row->getFamId()),
        ];
    }

    /** @param array{personId: int|null, familyId: int|null} $donor */
    private static function isDonorless(array $donor): bool
    {
        return $donor['personId'] === null && $donor['familyId'] === null;
    }

    /** @param array{personId: int|null, familyId: int|null} $donor */
    private static function lockName(array $donor, int $fundId, int $fiscalYearId): string
    {
        $who = $donor['personId'] !== null ? 'person|' . $donor['personId'] : 'family|' . (int) $donor['familyId'];

        return sha1("pledge|{$who}|{$fundId}|{$fiscalYearId}");
    }

    private static function amountCents(Pledge $row): int
    {
        return FinanceSupport::cents((string) $row->getAmount());
    }

    /** @return Allocation */
    private static function allocation(int $fundId, int $cents, int $nonDeductibleCents, string $comment, ?int $installmentCents, ?int $rowId): array
    {
        return [
            'fundId' => $fundId,
            'amount' => $cents / 100,
            'nonDeductible' => $nonDeductibleCents / 100,
            'comment' => $comment,
            'installmentAmount' => $installmentCents === null ? null : $installmentCents / 100,
            'rowId' => $rowId,
        ];
    }

    /** @return Allocation a row written back as it is */
    private static function keptAllocation(Pledge $row): array
    {
        $installment = $row->getInstallmentAmount();

        return self::allocation(
            (int) $row->getFundId(),
            self::amountCents($row),
            FinanceSupport::cents((string) $row->getNondeductible()),
            (string) $row->getComment(),
            $installment === null ? null : FinanceSupport::cents((string) $installment),
            (int) $row->getId()
        );
    }

    /**
     * The one row that takes the place of the pledge's rows: their comments,
     * non-deductible and installment amounts together, under the new amount.
     *
     * @param non-empty-list<Pledge> $current rows of one fund
     *
     * @return Allocation
     */
    private static function changedAllocation(array $current, int $newFundId, int $cents): array
    {
        $merged = array_map(self::keptAllocation(...), $current);
        $comments = array_unique(array_filter(array_column($merged, 'comment'), fn (string $comment) => $comment !== ''));
        $installments = array_filter(array_column($merged, 'installmentAmount'), fn (?float $amount) => $amount !== null);
        $nonDeductible = array_sum(array_column($merged, 'nonDeductible'));

        return self::allocation(
            $newFundId,
            $cents,
            min($cents, (int) round($nonDeductible * 100)),
            implode(' ', $comments),
            // No installment amount when the first row, whose schedule stays, has none.
            $merged[0]['installmentAmount'] === null ? null : (int) round(array_sum($installments) * 100),
            // PledgeWriter refuses a row id under another fund: 0 asks for a new row.
            (int) $current[0]->getFundId() === $newFundId ? $merged[0]['rowId'] : 0
        );
    }

    private static function unknownPledge(): HttpException
    {
        return new HttpException(404, 'Pledge not found');
    }

    /**
     * @param mixed $body
     *
     * @return array<mixed>
     *
     * @throws HttpException 400
     */
    private function requireObject($body): array
    {
        if (!is_array($body) || (array_is_list($body) && !empty($body))) {
            throw new HttpException(400, 'JSON object body expected');
        }

        return $body;
    }

    /**
     * @param array<mixed> $body
     *
     * @return array{personId: int, fundId: int, year: int, cents: int, date: string}
     *
     * @throws HttpException 422
     */
    private function validateNewPledge(array $body): array
    {
        $errors = self::unknownFields($body, ['personId', 'fundId', 'year', 'amount', 'date']);
        $personId = $body['personId'] ?? null;
        if (!is_int($personId) || PersonQuery::create()->findPk($personId) === null) {
            $errors['personId'] = 'existing person ID expected';
        }
        $fundId = self::validateExistingFund($body, 'fundId', $errors);
        $year = $body['year'] ?? null;
        if (!is_int($year) || $year < self::MIN_YEAR || $year > self::MAX_YEAR) {
            $errors['year'] = 'year from ' . self::MIN_YEAR . ' to ' . self::MAX_YEAR . ' expected, as a number';
        }
        $cents = self::validateAmount($body, $errors);
        $date = $body['date'] ?? null;
        if (!is_string($date) || !RecordSchema::isIsoDate($date)) {
            $errors['date'] = 'YYYY-MM-DD date expected';
        }
        self::refuseInvalid($errors);

        return ['personId' => (int) $personId, 'fundId' => $fundId, 'year' => (int) $year, 'cents' => $cents, 'date' => (string) $date];
    }

    /**
     * The current fund is only checked for its form: one the pledge does not have,
     * existing or not, is a pledge not found.
     *
     * @param array<mixed> $body
     *
     * @return array{key: string, fundId: int, newFundId: int, cents: int}
     *
     * @throws HttpException 422
     */
    private function validateChange(array $body): array
    {
        $errors = self::unknownFields($body, ['key', 'fundId', 'newFundId', 'amount']);
        $key = self::validateKey($body, $errors);
        $fundId = self::validateFundNumber($body, $errors);
        $newFundId = self::validateExistingFund($body, 'newFundId', $errors);
        $cents = self::validateAmount($body, $errors);
        self::refuseInvalid($errors);

        return ['key' => $key, 'fundId' => $fundId, 'newFundId' => $newFundId, 'cents' => $cents];
    }

    /**
     * @param array<mixed> $body
     *
     * @return array{key: string, fundId: int}
     *
     * @throws HttpException 422
     */
    private function validateDeletion(array $body): array
    {
        $errors = self::unknownFields($body, ['key', 'fundId']);
        $key = self::validateKey($body, $errors);
        $fundId = self::validateFundNumber($body, $errors);
        self::refuseInvalid($errors);

        return ['key' => $key, 'fundId' => $fundId];
    }

    /**
     * @param array<mixed> $body
     * @param list<string> $fields
     *
     * @return array<string, string>
     */
    private static function unknownFields(array $body, array $fields): array
    {
        $errors = [];
        foreach (array_keys($body) as $field) {
            if (!in_array($field, $fields, true)) {
                $errors[(string) $field] = 'unknown field';
            }
        }

        return $errors;
    }

    /**
     * @param array<mixed> $body
     * @param array<string, string> $errors
     */
    private static function validateKey(array $body, array &$errors): string
    {
        $key = $body['key'] ?? null;
        if (!is_string($key) || $key === '' || mb_strlen($key) > self::MAX_KEY_LENGTH) {
            $errors['key'] = 'text of 1 to ' . self::MAX_KEY_LENGTH . ' characters expected';

            return '';
        }

        return $key;
    }

    /**
     * @param array<mixed> $body
     * @param array<string, string> $errors
     */
    private static function validateFundNumber(array $body, array &$errors): int
    {
        $fundId = $body['fundId'] ?? null;
        if (!is_int($fundId) || $fundId < 1) {
            $errors['fundId'] = 'fund ID expected';

            return 0;
        }

        return $fundId;
    }

    /**
     * An inactive fund is accepted.
     *
     * @param array<mixed> $body
     * @param array<string, string> $errors
     */
    private static function validateExistingFund(array $body, string $field, array &$errors): int
    {
        $fundId = $body[$field] ?? null;
        if (!is_int($fundId) || DonationFundQuery::create()->findPk($fundId) === null) {
            $errors[$field] = 'existing fund ID expected';

            return 0;
        }

        return $fundId;
    }

    /**
     * @param array<mixed> $body
     * @param array<string, string> $errors
     *
     * @return int the amount in cents, 0 when not valid
     */
    private static function validateAmount(array $body, array &$errors): int
    {
        $amount = $body['amount'] ?? null;
        if (!is_string($amount) || !FinanceSupport::isAmount($amount)) {
            $errors['amount'] = 'decimal text from 0.01 to 999999.99, 2 decimals at most';

            return 0;
        }

        return FinanceSupport::cents($amount);
    }

    /**
     * @param array<string, string> $errors
     *
     * @throws HttpException 422 when there is one
     */
    private static function refuseInvalid(array $errors): void
    {
        if ($errors !== []) {
            throw new HttpException(422, 'Invalid data', $errors);
        }
    }

    /**
     * @return list<PledgeLine> in the order of their first row
     */
    private function pledgeLines(int $fiscalYearId): array
    {
        $rows = PledgeQuery::create()
            ->filterByPledgeOrPayment('Pledge')
            ->filterByFyId($fiscalYearId)
            ->orderById()
            ->find();

        $lines = [];
        $cents = [];
        foreach ($rows as $row) {
            $id = $row->getFundId() . '|' . $row->getGroupKey();
            $lines[$id] ??= [
                'key' => (string) $row->getGroupKey(),
                'fundId' => (int) $row->getFundId(),
                'personId' => FinanceSupport::idOrNull($row->getPerId()),
                'familyId' => FinanceSupport::idOrNull($row->getFamId()),
                'amount' => '',
                'date' => (string) $row->getDate('Y-m-d'),
            ];
            $cents[$id] = ($cents[$id] ?? 0) + FinanceSupport::cents((string) $row->getAmount());
        }
        foreach ($cents as $id => $total) {
            $lines[$id]['amount'] = self::decimal($total);
        }

        return array_values($lines);
    }

    /**
     * Summed here and not by the database: "no person" and "no family" are stored
     * as 0 or NULL, which must end up in one element.
     *
     * @param list<int> $fundIds
     *
     * @return list<Given>
     */
    private function givenAmounts(int $fiscalYearId, array $fundIds): array
    {
        $rows = PledgeQuery::create()
            ->filterByPledgeOrPayment('Payment')
            ->filterByFyId($fiscalYearId)
            ->filterByFundId($fundIds, Criteria::IN)
            ->orderById()
            ->find();

        $given = [];
        $cents = [];
        foreach ($rows as $row) {
            $personId = FinanceSupport::idOrNull($row->getPerId());
            $familyId = FinanceSupport::idOrNull($row->getFamId());
            $fundId = (int) $row->getFundId();
            $id = $personId . '|' . $familyId . '|' . $fundId;
            $given[$id] ??= ['personId' => $personId, 'familyId' => $familyId, 'fundId' => $fundId, 'amount' => ''];
            $cents[$id] = ($cents[$id] ?? 0) + FinanceSupport::cents((string) $row->getAmount());
        }
        foreach ($cents as $id => $total) {
            $given[$id]['amount'] = self::decimal($total);
        }

        return array_values($given);
    }

    private function firstPledgeYear(): ?int
    {
        $first = PledgeQuery::create()
            ->filterByPledgeOrPayment('Pledge')
            ->filterByFyId(1, Criteria::GREATER_EQUAL)
            ->orderByFyId()
            ->findOne();

        return $first === null ? null : (int) $first->getFyId() + self::FISCAL_YEAR_OFFSET;
    }

    /**
     * @param mixed $year
     *
     * @throws HttpException 422
     */
    private function validateYear($year): int
    {
        if (
            !is_string($year) || preg_match(self::YEAR_PATTERN, $year) !== 1
            || (int) $year < self::MIN_YEAR || (int) $year > self::MAX_YEAR
        ) {
            throw new HttpException(422, 'Invalid data', ['year' => 'year from ' . self::MIN_YEAR . ' to ' . self::MAX_YEAR . ' expected']);
        }

        return (int) $year;
    }

    /**
     * A year means a calendar year: ChurchCRM's fiscal year must be the same.
     *
     * @throws HttpException 409 when the fiscal year starts after January
     */
    private function requireCalendarFiscalYear(): void
    {
        if (SystemConfig::getIntValue('iFYMonth') > 1) {
            throw new HttpException(409, 'Fiscal year not supported', ['fiscalYear' => 'must start in January']);
        }
    }

    private static function decimal(int $cents): string
    {
        return number_format($cents / 100, 2, '.', '');
    }
}
