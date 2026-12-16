<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\model\ChurchCRM\DonationFundQuery;
use ChurchCRM\model\ChurchCRM\PledgeQuery;
use Propel\Runtime\ActiveQuery\Criteria;

/**
 * Read-only finance routes: payments and donation funds. Each method returns
 * [HTTP code, JSON body] or throws an HttpException.
 *
 * Both need the Finance permission of the API key's account, as ChurchCRM's
 * own finance pages do. No amount or comment is ever logged or put in an error.
 */
class FinanceController
{
    /**
     * Payments dated $from or later, one element per payment (GroupKey).
     *
     * A payment split over several funds has one row (plg_plgID) per fund in
     * ChurchCRM: they become the lines of one element. The GroupKey is the only
     * stable identity: editing a payment deletes its rows and inserts them again
     * under the same GroupKey, with new plg_plgID values.
     *
     * @param mixed $from query parameter, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function payments($from): array
    {
        $this->requireFinance();
        if (!is_string($from) || !RecordSchema::isIsoDate($from)) {
            throw new HttpException(422, 'Invalid data', ['from' => 'YYYY-MM-DD date expected']);
        }

        $rows = PledgeQuery::create()
            ->filterByPledgeOrPayment('Payment')
            ->filterByDate($from, Criteria::GREATER_EQUAL)
            ->orderById()
            ->find();

        $items = [];
        foreach ($rows as $row) {
            $key = (string) $row->getGroupKey();
            if (!isset($items[$key])) {
                $familyId = (int) $row->getFamId();
                $items[$key] = [
                    'key' => $key,
                    'id' => (int) $row->getId(),
                    'date' => (string) $row->getDate('Y-m-d'),
                    'familyId' => $familyId > 0 ? $familyId : null,
                    'method' => $row->getMethod(),
                    'total' => 0.0,
                    'lines' => [],
                ];
            }
            $amount = (float) $row->getAmount();
            $items[$key]['total'] += $amount;
            $items[$key]['lines'][] = [
                'id' => (int) $row->getId(),
                'fundId' => (int) $row->getFundId(),
                'amount' => $amount,
                'comment' => (string) $row->getComment(),
            ];
        }

        $items = array_values($items);
        foreach ($items as &$item) {
            $item['total'] = round($item['total'], 2);
        }
        unset($item);
        usort($items, fn (array $a, array $b) => [$a['date'], $a['id']] <=> [$b['date'], $b['id']]);

        return [200, ['success' => true, 'count' => count($items), 'items' => $items]];
    }

    /**
     * Every donation fund, active or not, sorted by name.
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function funds(): array
    {
        $this->requireFinance();

        $items = [];
        foreach (DonationFundQuery::create()->orderByName()->find() as $fund) {
            $items[] = [
                'id' => (int) $fund->getId(),
                'name' => (string) $fund->getName(),
                'active' => $fund->getActive() === 'true',
            ];
        }

        return [200, ['success' => true, 'count' => count($items), 'items' => $items]];
    }

    /**
     * @throws HttpException 403 without the Finance permission (also when the
     *                       Finance module is turned off in ChurchCRM)
     */
    private function requireFinance(): void
    {
        if (!AuthenticationManager::getCurrentUser()->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }
    }
}
