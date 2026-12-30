<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\model\ChurchCRM\PersonQuery;

/**
 * Companies: the persons whose classification is the one the
 * companyClassificationName setting names. The method returns [HTTP code, JSON
 * body] or throws an HttpException. No value is ever logged or put in an error.
 */
class CompanyController
{
    public function __construct(private CustomRoutesPlugin $plugin)
    {
    }

    /**
     * Every company, active or not, sorted by id, without the members of the
     * excluded group. On a company record the first name is the company name, the
     * middle name its registration number and the last name its legal form.
     * Address and email are the person's own, never the family's. Without a usable
     * classification, "company" is listed in "unavailableFields" and there is no
     * company.
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function companies(): array
    {
        if (!AuthenticationManager::getCurrentUser()->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }
        $excludedIds = $this->plugin->getExcludedPersonIds();
        if ($excludedIds === null) {
            throw new HttpException(503, (string) $this->plugin->getConfigurationError());
        }
        $classificationId = RecordList::classificationId($this->plugin->getCompanyClassificationName());
        if ($classificationId === null) {
            return [200, ['success' => true, 'unavailableFields' => ['company'], 'companies' => []]];
        }

        $excluded = array_flip($excludedIds);
        $companies = [];
        foreach (PersonQuery::create()->filterByClsId($classificationId)->orderById()->find() as $person) {
            $id = (int) $person->getId();
            if (isset($excluded[$id])) {
                continue;
            }
            $envelope = (int) $person->getEnvelope();
            $companies[] = [
                'id' => $id,
                'name' => $this->text($person->getFirstName()),
                'address1' => $this->text($person->getAddress1()),
                'address2' => $this->text($person->getAddress2()),
                'zip' => $this->text($person->getZip()),
                'city' => $this->text($person->getCity()),
                'active' => $person->getDateDeactivated() === null,
                'envelope' => $envelope > 0 ? $envelope : null,
                'registrationNumber' => $this->text($person->getMiddleName()),
                'legalForm' => $this->text($person->getLastName()),
                'email' => $this->text($person->getEmail()),
            ];
        }

        return [200, ['success' => true, 'unavailableFields' => [], 'companies' => $companies]];
    }

    /** Trimmed text, null when nothing is left. */
    private function text(?string $value): ?string
    {
        $value = trim((string) $value);

        return $value === '' ? null : $value;
    }
}
