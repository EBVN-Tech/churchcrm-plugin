<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\model\ChurchCRM\Deposit;
use ChurchCRM\model\ChurchCRM\DepositQuery;
use ChurchCRM\model\ChurchCRM\Pledge;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use ChurchCRM\Service\FinanceAuditService;
use ChurchCRM\Service\PersonDeletionService;
use Propel\Runtime\ActiveQuery\Criteria;
use Propel\Runtime\Connection\ConnectionInterface;

/**
 * Puts payments in the deposit a calling application names by its own externalId.
 * The deposit is found, or created (type Bank, open). It is never closed,
 * reopened or deleted here.
 *
 * Every write method runs inside the caller's transaction, under the named lock
 * lockName(), with DepositLinks::ensureTable() done before the transaction. To file
 * a payment, rows are locked in this order: the acting person, the payment, then the
 * deposit. For a new payment, lockParties() comes before open(): the family, then the
 * donor and the acting person, then the deposit. PledgeWriter takes the family before
 * the person: taking one of them after the other would deadlock with it.
 *
 * ChurchCRM 7.9.0 does not lock a deposit when it writes a payment to it, so the
 * share lock taken here is what keeps it open until the commit.
 *
 * @phpstan-type WantedDeposit array{externalId: string, date: string, comment: string}
 */
final class DepositFiling
{
    private const TYPE = 'Bank';
    private const KEYS = ['externalId', 'date', 'comment'];

    public function __construct(
        private readonly ConnectionInterface $con,
        private readonly int $actorPersonId
    ) {
    }

    /** Never equal to a payment lock: "|" is not a character of an externalId. */
    public static function lockName(string $externalId): string
    {
        return sha1('deposit|' . strtolower($externalId));
    }

    /**
     * The "deposit" of a request body. Its date and comment have the rules of a
     * payment's. Adds the invalid fields to $errors, with a fixed message.
     *
     * @param mixed $raw the "deposit" value, validated here
     * @param array<string, string> $errors
     *
     * @return WantedDeposit|null null when not of the right types; any error added
     *         here refuses the request
     */
    public static function validate(mixed $raw, array &$errors): ?array
    {
        if (!is_array($raw) || array_is_list($raw) || array_diff(array_keys($raw), self::KEYS) !== []) {
            $errors['deposit'] = 'object with externalId, date and an optional comment expected';

            return null;
        }
        $externalId = $raw['externalId'] ?? null;
        if (!FinanceSupport::isExternalId($externalId)) {
            $errors['deposit.externalId'] = FinanceSupport::EXTERNAL_ID_RULE;
        }
        $date = $raw['date'] ?? null;
        if (!is_string($date) || !RecordSchema::isIsoDate($date)) {
            $errors['deposit.date'] = 'YYYY-MM-DD date expected';
        }
        $comment = $raw['comment'] ?? '';
        if (!FinanceSupport::isComment($comment)) {
            $errors['deposit.comment'] = FinanceSupport::COMMENT_RULE;
        }
        if (!FinanceSupport::isExternalId($externalId) || !is_string($date) || !FinanceSupport::isComment($comment)) {
            return null;
        }

        return ['externalId' => $externalId, 'date' => $date, 'comment' => $comment];
    }

    /**
     * The deposit of this externalId, or null when it was never created or no
     * longer exists.
     *
     * @return array{id: int, closed: bool}|null
     */
    public static function state(string $externalId, ConnectionInterface $con): ?array
    {
        $id = DepositLinks::find($externalId, $con);
        $closed = $id === null ? null : (self::existing([$id], $con)[$id] ?? null);

        return $closed === null ? null : ['id' => (int) $id, 'closed' => $closed];
    }

    /**
     * The deposit a payment is on: that of its first row whose deposit exists.
     *
     * @param list<int> $depositIds plg_depID of each row, 0 for none
     * @param array<int, bool> $existing as returned by existing()
     */
    public static function depositOf(array $depositIds, array $existing): ?int
    {
        foreach ($depositIds as $id) {
            if (isset($existing[$id])) {
                return $id;
            }
        }

        return null;
    }

    /**
     * Which of these deposits exist, each with its closed flag.
     *
     * @param list<int> $depositIds
     * @param bool $lock share lock, as ChurchCRM 7.9.3: the deposits cannot be
     *                   closed or deleted until the transaction ends
     *
     * @return array<int, bool> deposit number => closed
     */
    public static function existing(array $depositIds, ConnectionInterface $con, bool $lock = false): array
    {
        $depositIds = array_values(array_unique(array_filter($depositIds, static fn (int $id): bool => $id > 0)));
        if ($depositIds === []) {
            return [];
        }
        $query = DepositQuery::create()->filterById($depositIds)->orderById();
        if ($lock) {
            $query->lockForShare();
        }
        $found = [];
        foreach ($query->select(['Id', 'Closed'])->find($con) as $deposit) {
            $found[(int) $deposit['Id']] = (bool) $deposit['Closed'];
        }

        return $found;
    }

    /**
     * The rows of a payment, locked until the transaction ends. The acting person
     * is locked first, as ChurchCRM's own finance writes do: the audit entry of
     * a filing points to them.
     *
     * @return list<Pledge>
     */
    public function lockPayment(string $groupKey): array
    {
        PersonDeletionService::lockPeople([$this->actorPersonId], $this->con);
        $rows = PledgeQuery::create()->filterByGroupKey($groupKey)->orderById()->lockForUpdate()->find($this->con);

        return array_values($rows->getArrayCopy());
    }

    /**
     * Locks who a new payment is credited to, in PledgeWriter's order: the family,
     * then the donor and the acting person together.
     */
    public function lockParties(?int $personId, ?int $familyId): void
    {
        PersonDeletionService::lockFamily((int) $familyId, $this->con);
        PersonDeletionService::lockPeople([(int) $personId, $this->actorPersonId], $this->con);
    }

    /**
     * The number of the open deposit of this externalId, to put a payment in:
     * the linked one, or a new one when there is none or it was deleted.
     *
     * @param WantedDeposit $wanted date and comment are used for a new deposit only
     *
     * @throws HttpException 409 when the deposit is closed
     */
    public function open(array $wanted): int
    {
        $id = DepositLinks::find($wanted['externalId'], $this->con);
        $closed = $id === null ? null : (self::existing([$id], $this->con, true)[$id] ?? null);
        if ($closed === true) {
            throw self::refusal('closed');
        }

        return $closed === false ? (int) $id : $this->create($wanted);
    }

    /**
     * Puts an existing payment in the deposit, changing only the deposit of its
     * rows and who edited them when. A payment already there is left as it is,
     * even on a closed deposit. No hook: the payment was announced when created.
     *
     * @param list<Pledge> $rows as returned by lockPayment()
     * @param WantedDeposit $wanted
     *
     * @return int the deposit the payment is on
     *
     * @throws HttpException 409 when it is on another deposit, or the deposit is closed
     */
    public function file(string $groupKey, array $rows, array $wanted): int
    {
        $onRows = self::depositsOfRows($rows);
        $existing = self::existing($onRows, $this->con, true);
        $linked = DepositLinks::find($wanted['externalId'], $this->con);
        if (self::isElsewhere($onRows, $existing, $linked)) {
            throw self::refusal('already in another deposit');
        }
        if ($linked !== null && isset($existing[$linked]) && array_unique($onRows) === [$linked]) {
            return $linked;
        }
        $depositId = $this->open($wanted);
        $this->move($groupKey, $rows, $depositId);

        return $depositId;
    }

    /**
     * Puts the payments of $add in the deposit and takes those of $remove out of it,
     * all or nothing. A key of $add already in it, and a key of $remove not in it,
     * change nothing, even on a closed deposit. The deposit is created only when a
     * payment has to enter it. As file(), it changes only the deposit of the rows
     * and who edited them when, and fires no hook.
     *
     * Everything is checked before the first write, and refused in this order:
     * unknown payment, another deposit, closed deposit.
     *
     * @param WantedDeposit $wanted
     * @param list<string> $add payment keys, without duplicates
     * @param list<string> $remove payment keys, without duplicates, none of $add
     *
     * @return int|null the deposit of this externalId, null when there is none
     *
     * @throws HttpException 422 or 409
     */
    public function fileAll(array $wanted, array $add, array $remove): ?int
    {
        $payments = $this->lockPayments([...$add, ...$remove]);
        foreach ($add as $key) {
            if (!isset($payments[$key])) {
                throw new HttpException(422, 'Invalid data', ['add' => 'unknown payment']);
            }
        }
        $linked = DepositLinks::find($wanted['externalId'], $this->con);
        $onRows = array_merge([], ...array_map(self::depositsOfRows(...), array_values($payments)));
        $existing = self::existing([(int) $linked, ...$onRows], $this->con, true);
        $current = $linked !== null && isset($existing[$linked]) ? $linked : null;

        $entering = [];
        foreach ($add as $key) {
            $on = self::depositsOfRows($payments[$key]);
            if (self::isElsewhere($on, $existing, $current)) {
                throw self::refusal('already in another deposit', 'add');
            }
            if ($current === null || array_unique($on) !== [$current]) {
                $entering[$key] = $payments[$key];
            }
        }
        $leaving = [];
        foreach ($current === null ? [] : $remove as $key) {
            $rows = array_filter($payments[$key] ?? [], static fn (Pledge $row): bool => (int) $row->getDepId() === $current);
            if ($rows !== []) {
                $leaving[$key] = array_values($rows);
            }
        }
        if ($entering === [] && $leaving === []) {
            return $current;
        }
        if ($current !== null && $existing[$current]) {
            throw self::refusal('closed');
        }

        $depositId = $current ?? $this->create($wanted);
        foreach ($entering as $key => $rows) {
            $this->move((string) $key, $rows, $depositId);
        }
        foreach ($leaving as $key => $rows) {
            $this->move((string) $key, $rows, null);
        }

        return $depositId;
    }

    /**
     * As lockPayment(), for several payments at once, locked in key order. A key
     * that is not a payment's (unknown, or a pledge's) is absent. The database
     * compares keys without case or trailing spaces: only the exact key is found.
     *
     * @param list<string> $keys
     *
     * @return array<string, list<Pledge>> key => rows
     */
    private function lockPayments(array $keys): array
    {
        if ($keys === []) {
            return [];
        }
        PersonDeletionService::lockPeople([$this->actorPersonId], $this->con);
        $rows = PledgeQuery::create()
            ->filterByGroupKey($keys, Criteria::IN)
            ->filterByPledgeOrPayment('Payment')
            ->orderByGroupKey()
            ->orderById()
            ->lockForUpdate()
            ->find($this->con);
        $payments = [];
        foreach ($rows as $row) {
            $payments[(string) $row->getGroupKey()][] = $row;
        }

        return $payments;
    }

    /**
     * @param list<Pledge> $rows
     *
     * @return list<int> plg_depID of each row, 0 for none
     */
    private static function depositsOfRows(array $rows): array
    {
        return array_map(static fn (Pledge $row): int => (int) $row->getDepId(), $rows);
    }

    /**
     * True when a row is on a deposit that exists and is not $wanted.
     *
     * @param list<int> $onRows
     * @param array<int, bool> $existing as returned by existing()
     */
    private static function isElsewhere(array $onRows, array $existing, ?int $wanted): bool
    {
        foreach ($onRows as $id) {
            if ($id !== $wanted && isset($existing[$id])) {
                return true;
            }
        }

        return false;
    }

    /** @param WantedDeposit $wanted */
    private function create(array $wanted): int
    {
        $deposit = (new Deposit())
            ->setType(self::TYPE)
            ->setDate($wanted['date'])
            ->setComment($wanted['comment'])
            ->setEnteredby($this->actorPersonId)
            ->setClosed(false);
        $deposit->save($this->con);
        $id = (int) $deposit->getId();
        DepositLinks::save($wanted['externalId'], $id, $this->con);

        return $id;
    }

    /**
     * Not PledgeWriter::replace(): it rewrites every row and refuses a payment
     * without a donor. The audit entry is the one it would write.
     *
     * @param list<Pledge> $rows
     * @param int|null $depositId null to take the rows out of their deposit
     */
    private function move(string $groupKey, array $rows, ?int $depositId): void
    {
        $before = array_map([FinanceAuditService::class, 'snapshotRow'], $rows);
        foreach ($rows as $row) {
            $row->setDepId($depositId)
                ->setDateLastEdited(date('Y-m-d'))
                ->setEditedBy($this->actorPersonId)
                ->save($this->con);
        }
        (new FinanceAuditService())->record(
            'payment.update',
            FinanceAuditService::ENTITY_PLEDGE_GROUP,
            $groupKey,
            $before,
            array_map([FinanceAuditService::class, 'snapshotRow'], $rows),
            $this->actorPersonId,
            $this->con
        );
    }

    private static function refusal(string $reason, string $field = 'deposit'): HttpException
    {
        return new HttpException(409, 'Deposit refused', [$field => $reason]);
    }
}
