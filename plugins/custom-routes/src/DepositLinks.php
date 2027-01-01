<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use Propel\Runtime\Connection\ConnectionInterface;

/**
 * The plugin's own table custom_routes_deposit_link: the externalId a calling
 * application chose for a deposit, and the number ChurchCRM gave it.
 *
 * A ChurchCRM deposit has no field for an external identifier, so the link lives
 * here, as for payments (PaymentLinks). The table is created on first use. No
 * ChurchCRM table is changed. A link whose deposit was deleted in ChurchCRM is
 * stale: the next filing replaces it.
 *
 * Every statement is prepared, with bound values.
 */
final class DepositLinks
{
    private const TABLE = 'custom_routes_deposit_link';

    /**
     * Creates the table when it is missing. A DDL statement commits the open
     * transaction in MySQL: call it before beginTransaction().
     *
     * external_id has no case: two identifiers that differ only by case are one deposit.
     */
    public static function ensureTable(ConnectionInterface $con): void
    {
        $con->exec(
            'CREATE TABLE IF NOT EXISTS ' . self::TABLE . ' ('
            . 'external_id VARCHAR(50) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL PRIMARY KEY, '
            . 'deposit_id INT UNSIGNED NOT NULL UNIQUE, '
            . 'created_at DATETIME NOT NULL'
            . ') ENGINE=InnoDB'
        );
    }

    /** The number of the deposit linked to an externalId, or null. The deposit may be gone. */
    public static function find(string $externalId, ConnectionInterface $con): ?int
    {
        $stmt = $con->prepare('SELECT deposit_id FROM ' . self::TABLE . ' WHERE external_id = ?');
        $stmt->execute([$externalId]);
        $row = $stmt->fetch(\PDO::FETCH_NUM);

        return is_array($row) ? (int) $row[0] : null;
    }

    /**
     * Links the externalId to a deposit just created. REPLACE drops the stale link
     * of the externalId, and one that held the same number.
     */
    public static function save(string $externalId, int $depositId, ConnectionInterface $con): void
    {
        $stmt = $con->prepare('REPLACE INTO ' . self::TABLE . ' (external_id, deposit_id, created_at) VALUES (?, ?, NOW())');
        $stmt->execute([$externalId, $depositId]);
    }
}
