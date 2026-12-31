<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\dto\SystemConfig;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use Propel\Runtime\ActiveQuery\Criteria;

/**
 * Pledge routes: the pledges of one year, with what was paid to the pledged funds.
 * A pledge is never counted as a payment. Each method returns [HTTP code, JSON
 * body] or throws an HttpException.
 *
 * All need the Finance permission of the API key's account. No amount, name or
 * group key is ever logged or put in an error.
 *
 * @phpstan-type PledgeLine array{key: string, fundId: int, personId: int|null, familyId: int|null, amount: string, date: string}
 * @phpstan-type Given array{personId: int|null, familyId: int|null, fundId: int, amount: string}
 */
class PledgeController
{
    private const YEAR_PATTERN = '/^[0-9]{4}$/D';
    private const MIN_YEAR = 1997;
    private const MAX_YEAR = 2155;
    /** As ChurchCRM's FiscalYearUtils when the fiscal year starts in January: ID = year - 1996. */
    private const FISCAL_YEAR_OFFSET = 1996;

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
        $this->requireFinance();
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
                'personId' => self::idOrNull($row->getPerId()),
                'familyId' => self::idOrNull($row->getFamId()),
                'amount' => '',
                'date' => (string) $row->getDate('Y-m-d'),
            ];
            $cents[$id] = ($cents[$id] ?? 0) + self::cents((string) $row->getAmount());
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
            $personId = self::idOrNull($row->getPerId());
            $familyId = self::idOrNull($row->getFamId());
            $fundId = (int) $row->getFundId();
            $id = $personId . '|' . $familyId . '|' . $fundId;
            $given[$id] ??= ['personId' => $personId, 'familyId' => $familyId, 'fundId' => $fundId, 'amount' => ''];
            $cents[$id] = ($cents[$id] ?? 0) + self::cents((string) $row->getAmount());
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

    /**
     * @throws HttpException 403 without the Finance permission
     */
    private function requireFinance(): void
    {
        if (!AuthenticationManager::getCurrentUser()->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }
    }

    /** A ChurchCRM reference column: NULL or 0 both mean none. */
    private static function idOrNull(int|string|null $id): ?int
    {
        return (int) $id > 0 ? (int) $id : null;
    }

    /** One stored decimal(8,2) amount in cents, so that sums stay exact. */
    private static function cents(string $amount): int
    {
        return (int) round((float) $amount * 100);
    }

    private static function decimal(int $cents): string
    {
        return number_format($cents / 100, 2, '.', '');
    }
}
