<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\model\ChurchCRM\Map\PledgeTableMap;
use Propel\Runtime\Propel;

/**
 * Deposit routes: whether a deposit exists and is closed, and the filing of
 * payments already recorded (DepositFiling). Each method returns [HTTP code, JSON
 * body] or throws an HttpException.
 *
 * Both need the Finance permission of the API key's account. No payment key or
 * other received value is logged or put in an error.
 *
 * @phpstan-import-type WantedDeposit from DepositFiling
 */
class DepositController
{
    private const FIELDS = ['deposit', 'add', 'remove'];
    private const LISTS = ['add', 'remove'];
    private const MAX_KEYS = 500;
    /** plg_GroupKey is a varchar(64). */
    private const MAX_KEY_LENGTH = 64;

    /**
     * @param mixed $externalId query parameter, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function deposit($externalId): array
    {
        FinanceSupport::requireFinance();
        if (!FinanceSupport::isExternalId($externalId)) {
            throw new HttpException(422, 'Invalid data', ['externalId' => FinanceSupport::EXTERNAL_ID_RULE]);
        }
        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        DepositLinks::ensureTable($con);

        return [200, ['success' => true, 'deposit' => DepositFiling::state($externalId, $con)]];
    }

    /**
     * Files payments in a deposit and takes others out of it, all or nothing, in
     * one transaction under the named lock of the deposit.
     *
     * @param mixed $body parsed JSON body, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function filePayments($body): array
    {
        FinanceSupport::requireFinance();
        if (!is_array($body) || (array_is_list($body) && !empty($body))) {
            throw new HttpException(400, 'JSON object body expected');
        }
        [$wanted, $add, $remove] = $this->validate($body);

        $con = Propel::getWriteConnection(PledgeTableMap::DATABASE_NAME);
        // Before any transaction: a DDL statement commits the open one.
        DepositLinks::ensureTable($con);
        $lockName = DepositFiling::lockName($wanted['externalId']);
        if (!FinanceTransaction::acquireLock($con, $lockName)) {
            throw new HttpException(503, 'Deposit busy, retry');
        }
        try {
            $filing = new DepositFiling($con, (int) AuthenticationManager::getCurrentUser()->getId());
            // After the lock: the transaction must see what its previous holder committed.
            $depositId = FinanceTransaction::transactionRetryingConflicts(
                $con,
                fn () => $filing->fileAll($wanted, $add, $remove)
            );
        } finally {
            FinanceTransaction::releaseLock($con, $lockName);
        }

        return [200, ['success' => true, 'depositId' => $depositId]];
    }

    /**
     * "add" and "remove" may be left out. Their keys come back without duplicates;
     * the limit counts them as sent.
     *
     * @param array<mixed> $body
     *
     * @return array{0: WantedDeposit, 1: list<string>, 2: list<string>}
     *
     * @throws HttpException 422
     */
    private function validate(array $body): array
    {
        $errors = [];
        foreach (array_keys($body) as $key) {
            if (!in_array($key, self::FIELDS, true)) {
                $errors[(string) $key] = 'unknown field';
            }
        }
        $deposit = DepositFiling::validate($body['deposit'] ?? null, $errors);

        $lists = [];
        foreach (self::LISTS as $field) {
            $keys = array_key_exists($field, $body) ? $body[$field] : [];
            if (!self::isKeyList($keys)) {
                $errors[$field] = 'list of payment keys expected';
                $keys = [];
            }
            $lists[$field] = $keys;
        }
        if (count($lists['add']) + count($lists['remove']) > self::MAX_KEYS) {
            foreach (array_filter($lists) as $field => $keys) {
                $errors[$field] = self::MAX_KEYS . ' keys at most in add and remove together';
            }
        } elseif (array_intersect($lists['add'], $lists['remove']) !== []) {
            $errors['remove'] = 'a key cannot be in both add and remove';
        }
        if ($deposit === null || !empty($errors)) {
            throw new HttpException(422, 'Invalid data', $errors);
        }

        return [$deposit, array_values(array_unique($lists['add'])), array_values(array_unique($lists['remove']))];
    }

    /** @phpstan-assert-if-true list<string> $value */
    private static function isKeyList(mixed $value): bool
    {
        if (!is_array($value) || !array_is_list($value)) {
            return false;
        }
        foreach ($value as $key) {
            if (!is_string($key) || $key === '' || mb_strlen($key) > self::MAX_KEY_LENGTH) {
                return false;
            }
        }

        return true;
    }
}
