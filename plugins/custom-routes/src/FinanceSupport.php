<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;

/** What the finance routes share: the permission, references and amounts. */
class FinanceSupport
{
    private const AMOUNT_PATTERN = '/^[0-9]{1,6}(\.[0-9]{1,2})?$/D';

    /**
     * @throws HttpException 403 without the Finance permission (also when the
     *                       Finance module is turned off in ChurchCRM)
     */
    public static function requireFinance(): void
    {
        if (!AuthenticationManager::getCurrentUser()->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }
    }

    /** A ChurchCRM reference column: NULL or 0 both mean none. */
    public static function idOrNull(int|string|null $id): ?int
    {
        return (int) $id > 0 ? (int) $id : null;
    }

    /** Decimal text, 0.01 to 999999.99, 2 decimals at most, no sign, no exponent. */
    public static function isAmount(string $value): bool
    {
        return preg_match(self::AMOUNT_PATTERN, $value) === 1 && self::cents($value) >= 1;
    }

    public static function cents(string $amount): int
    {
        return (int) round((float) $amount * 100);
    }
}
