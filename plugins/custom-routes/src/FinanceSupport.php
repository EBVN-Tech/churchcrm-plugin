<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;

/** What the finance routes share: the permission, identifiers, comments, references and amounts. */
class FinanceSupport
{
    public const EXTERNAL_ID_RULE = 'required, 1 to 50 characters from A-Z a-z 0-9 _ -';
    public const COMMENT_RULE = 'text of 200 characters at most, without emoji';
    private const EXTERNAL_ID_PATTERN = '/^[A-Za-z0-9_-]{1,50}$/D';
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

    /** @phpstan-assert-if-true string $value */
    public static function isExternalId(mixed $value): bool
    {
        return is_string($value) && preg_match(self::EXTERNAL_ID_PATTERN, $value) === 1;
    }

    /**
     * plg_comment is a 3-byte utf8 column: a 4-byte character (emoji) cannot be stored.
     * A deposit's comment follows the same rule.
     *
     * @phpstan-assert-if-true string $value
     */
    public static function isComment(mixed $value): bool
    {
        return is_string($value) && mb_strlen($value) <= 200 && preg_match('/[\x{10000}-\x{10FFFF}]/u', $value) !== 1;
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
