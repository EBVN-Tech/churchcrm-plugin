<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\model\ChurchCRM\FamilyQuery;
use ChurchCRM\model\ChurchCRM\ListOptionQuery;
use ChurchCRM\model\ChurchCRM\Map\FamilyTableMap;
use ChurchCRM\model\ChurchCRM\PersonQuery;
use Propel\Runtime\Connection\ConnectionInterface;
use Propel\Runtime\Propel;

/**
 * Companies: the families whose "company" custom field is true. The method
 * returns [HTTP code, JSON body] or throws an HttpException. No value is ever
 * logged or put in an error.
 */
class CompanyController
{
    /** Response key => plugin setting that names the family field, in the order of unavailableFields. */
    private const FIELD_SETTINGS = [
        'company' => 'familyCompanyField',
        'registrationNumber' => 'familyRegistrationField',
        'legalForm' => 'familyLegalFormField',
        'email' => 'familyEmailField',
    ];

    /** ChurchCRM custom field types. */
    private const TYPE_BOOLEAN = 1;
    private const TYPE_DROPDOWN = 12;

    public function __construct(private CustomRoutesPlugin $plugin)
    {
    }

    /**
     * Every company, active or not, sorted by id. A field that cannot be used
     * (not set, not found, duplicated, forbidden to the account) is listed in
     * "unavailableFields" and is null; without the company field there is no company.
     *
     * The excluded group does not apply: the list names no person.
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function companies(): array
    {
        $user = AuthenticationManager::getCurrentUser();
        if (!$user->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }

        $con = Propel::getReadConnection(FamilyTableMap::DATABASE_NAME);
        $unavailable = [];
        $values = [];
        foreach (self::FIELD_SETTINGS as $key => $setting) {
            $field = CustomFields::usableByName('family', $this->plugin->getFieldName($setting), $user);
            if ($field === null || ($key === 'company' && $field['typeId'] !== self::TYPE_BOOLEAN)) {
                $unavailable[] = $key;
                $values[$key] = [];
            } else {
                $values[$key] = $this->valuesByFamily($con, $field);
            }
        }

        $ids = array_keys($values['company'], 'true', true);
        $memberCounts = $this->memberCounts($ids);
        $companies = [];
        foreach (FamilyQuery::create()->filterById($ids)->orderById()->find() as $family) {
            $id = (int) $family->getId();
            $envelope = (int) $family->getEnvelope();
            $companies[] = [
                'id' => $id,
                'name' => $family->getName(),
                'address1' => $this->nullIfEmpty($family->getAddress1()),
                'address2' => $this->nullIfEmpty($family->getAddress2()),
                'zip' => $this->nullIfEmpty($family->getZip()),
                'city' => $this->nullIfEmpty($family->getCity()),
                'active' => $family->getDateDeactivated() === null,
                'memberCount' => $memberCounts[$id] ?? 0,
                'envelope' => $envelope > 0 ? $envelope : null,
                'registrationNumber' => $values['registrationNumber'][$id] ?? null,
                'legalForm' => $values['legalForm'][$id] ?? null,
                'email' => $values['email'][$id] ?? null,
            ];
        }

        return [200, ['success' => true, 'unavailableFields' => $unavailable, 'companies' => $companies]];
    }

    /**
     * Filled values of one family field: family id => value. A drop-down gives the
     * label of the chosen option, and nothing if that option no longer exists.
     *
     * @param array{code: string, typeId: int, special: int} $field
     *
     * @return array<int, string>
     */
    private function valuesByFamily(ConnectionInterface $con, array $field): array
    {
        $values = array_column(CustomFields::valuesOfField($con, 'family', $field['code']), 'value', 'id');
        if ($field['typeId'] !== self::TYPE_DROPDOWN) {
            return $values;
        }

        $labels = [];
        foreach (ListOptionQuery::create()->filterById($field['special'])->find() as $option) {
            $labels[(int) $option->getOptionId()] = (string) $option->getOptionName();
        }
        $chosen = [];
        foreach ($values as $familyId => $optionId) {
            if (isset($labels[(int) $optionId])) {
                $chosen[$familyId] = $labels[(int) $optionId];
            }
        }

        return $chosen;
    }

    /**
     * Every person of these families, inactive and excluded ones included.
     *
     * @param int[] $familyIds
     *
     * @return array<int, int> family id => number of persons
     */
    private function memberCounts(array $familyIds): array
    {
        $counts = [];
        foreach (PersonQuery::create()->filterByFamId($familyIds)->select(['Id', 'FamId'])->find() as $row) {
            $familyId = (int) $row['FamId'];
            $counts[$familyId] = ($counts[$familyId] ?? 0) + 1;
        }

        return $counts;
    }

    private function nullIfEmpty(?string $value): ?string
    {
        return $value === '' ? null : $value;
    }
}
