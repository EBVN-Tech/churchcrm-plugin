<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\model\ChurchCRM\Deposit;
use ChurchCRM\model\ChurchCRM\DepositQuery;
use ChurchCRM\model\ChurchCRM\Pledge;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use ChurchCRM\Service\FinanceAuditService;
use ChurchCRM\Service\PersonDeletionService;
use Propel\Runtime\Connection\ConnectionInterface;

/**
 * Puts payments in the deposit a calling application names by its own externalId.
 * The deposit is found, or created (type Bank, open). It is never closed,
 * reopened or deleted here.
 *
 * Every write method runs inside the caller's transaction, under the named lock
 * lockName(), with DepositLinks::ensureTable() done before the transaction. To file
 * a payment, rows are locked in this order: the acting person, the payment, then the
 * deposit. For a new payment, open() locks the deposit before PledgeWriter takes
 * its own locks.
 *
 * ChurchCRM 7.9.0 does not lock a deposit when it writes a payment to it, so the
 * share lock taken here is what keeps it open until the commit.
 *
 * @phpstan-type WantedDeposit array{externalId: string, date: string, comment: string}
 */
final class DepositFiling
{
    private const TYPE = 'Bank';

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
        $onRows = array_map(static fn (Pledge $row): int => (int) $row->getDepId(), $rows);
        $existing = self::existing($onRows, $this->con, true);
        $linked = DepositLinks::find($wanted['externalId'], $this->con);
        if (array_diff(array_keys($existing), [(int) $linked]) !== []) {
            throw self::refusal('already in another deposit');
        }
        if ($linked !== null && isset($existing[$linked]) && array_unique($onRows) === [$linked]) {
            return $linked;
        }
        $depositId = $this->open($wanted);
        $this->move($groupKey, $rows, $depositId);

        return $depositId;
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
     */
    private function move(string $groupKey, array $rows, int $depositId): void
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

    private static function refusal(string $reason): HttpException
    {
        return new HttpException(409, 'Deposit refused', ['deposit' => $reason]);
    }
}
