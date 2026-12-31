<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use Propel\Runtime\Connection\ConnectionInterface;
use Propel\Runtime\Connection\ConnectionWrapper;
use Propel\Runtime\Propel;

/**
 * How a finance write runs: under a MySQL named lock (GET_LOCK), which serializes
 * the requests that could record the same thing twice, then in a transaction that
 * starts over when the database cancelled it for a conflict.
 */
class FinanceTransaction
{
    private const LOCK_SECONDS = 10;
    /** As PledgeWriter since ChurchCRM 7.9.3: creations can deadlock more than once. */
    private const CREATE_ATTEMPTS = 5;
    /** ER_CHECKREAD and ER_LOCK_DEADLOCK: the database cancelled the transaction. */
    private const CONFLICT_CODES = [1020, 1213];

    public static function acquireLock(ConnectionInterface $con, string $name): bool
    {
        $stmt = $con->prepare('SELECT GET_LOCK(?, ' . self::LOCK_SECONDS . ')');
        $stmt->execute([$name]);
        $row = $stmt->fetch(\PDO::FETCH_NUM);

        return is_array($row) && (int) $row[0] === 1;
    }

    public static function releaseLock(ConnectionInterface $con, string $name): void
    {
        $stmt = $con->prepare('SELECT RELEASE_LOCK(?)');
        $stmt->execute([$name]);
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
    public static function transactionRetryingConflicts(ConnectionInterface $con, \Closure $work): mixed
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
                        self::cancelTransaction($con);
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
    private static function cancelTransaction(ConnectionInterface $con): void
    {
        if ($con instanceof ConnectionWrapper) {
            $con->forceRollBack();
        } else {
            $con->rollBack();
        }
    }

    /** True when the error, or one it wraps, is a conflict the database reported. */
    public static function isConflict(\Throwable $e): bool
    {
        for ($cause = $e; $cause !== null; $cause = $cause->getPrevious()) {
            if ($cause instanceof \PDOException && in_array((int) ($cause->errorInfo[1] ?? 0), self::CONFLICT_CODES, true)) {
                return true;
            }
        }

        return false;
    }
}
