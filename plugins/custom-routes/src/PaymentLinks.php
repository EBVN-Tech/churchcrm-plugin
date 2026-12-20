<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use Propel\Runtime\Connection\ConnectionInterface;

/**
 * The plugin's own table custom_routes_payment_link: the externalId a calling
 * application chose for a payment, and the key ChurchCRM generated for it.
 *
 * ChurchCRM (7.9.0 and later) generates a payment's GroupKey itself and has no
 * field for an external identifier, so the link lives here. The table is created
 * on first use (CREATE TABLE IF NOT EXISTS): a plugin that is already enabled
 * never runs activate() again after an upgrade. No ChurchCRM table is changed.
 *
 * Every statement is prepared, with bound values.
 */
final class PaymentLinks
{
    private const TABLE = 'custom_routes_payment_link';
    /** Keys per query in externalIdsByKey(): far below the placeholder limit of MySQL. */
    private const KEYS_PER_QUERY = 500;

    /**
     * Creates the table when it is missing. A DDL statement commits the open
     * transaction in MySQL: call it before beginTransaction().
     *
     * external_id has no case (as the former "ext|" key had none): two identifiers
     * that differ only by case are one link. group_key is binary: a key is matched
     * to the letter.
     */
    public static function ensureTable(ConnectionInterface $con): void
    {
        $con->exec(
            'CREATE TABLE IF NOT EXISTS ' . self::TABLE . ' ('
            . 'external_id VARCHAR(50) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL PRIMARY KEY, '
            . 'group_key VARCHAR(64) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL UNIQUE, '
            . 'created_at DATETIME NOT NULL'
            . ') ENGINE=InnoDB'
        );
    }

    /**
     * The link of an externalId (compared without case), or null.
     *
     * @return array{externalId: string, groupKey: string}|null externalId is the one stored,
     *         to the letter
     */
    public static function find(string $externalId, ConnectionInterface $con): ?array
    {
        $stmt = $con->prepare('SELECT external_id, group_key FROM ' . self::TABLE . ' WHERE external_id = ?');
        $stmt->execute([$externalId]);
        $row = $stmt->fetch(\PDO::FETCH_NUM);
        if (!is_array($row)) {
            return null;
        }

        return ['externalId' => (string) $row[0], 'groupKey' => (string) $row[1]];
    }

    /**
     * @throws \PDOException when the externalId or the key already has a link
     */
    public static function insert(string $externalId, string $groupKey, ConnectionInterface $con): void
    {
        $stmt = $con->prepare('INSERT INTO ' . self::TABLE . ' (external_id, group_key, created_at) VALUES (?, ?, NOW())');
        $stmt->execute([$externalId, $groupKey]);
    }

    /**
     * The externalId of each key that has a link; a key without link is absent.
     *
     * @param list<string> $keys
     *
     * @return array<string, string> key => externalId
     */
    public static function externalIdsByKey(array $keys, ConnectionInterface $con): array
    {
        $found = [];
        foreach (array_chunk(array_values(array_unique($keys)), self::KEYS_PER_QUERY) as $chunk) {
            $marks = implode(', ', array_fill(0, count($chunk), '?'));
            $stmt = $con->prepare('SELECT group_key, external_id FROM ' . self::TABLE . ' WHERE group_key IN (' . $marks . ')');
            $stmt->execute($chunk);
            while (($row = $stmt->fetch(\PDO::FETCH_NUM)) !== false) {
                $found[(string) $row[0]] = (string) $row[1];
            }
        }

        return $found;
    }
}
