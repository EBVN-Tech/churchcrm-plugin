<?php

namespace ChurchCRM\Plugins\CustomRoutes;

use ChurchCRM\Authentication\AuthenticationManager;
use ChurchCRM\model\ChurchCRM\FamilyQuery;
use ChurchCRM\model\ChurchCRM\PersonQuery;
use ChurchCRM\model\ChurchCRM\User;
use ChurchCRM\Service\EnvelopeService;
use ChurchCRM\Utils\VersionUtils;
use Propel\Runtime\ActiveQuery\Criteria;

/**
 * Donation envelope numbers: every number with its holder (read), and one
 * person's number (write). Each method returns [HTTP code, JSON body] or throws
 * an HttpException.
 *
 * ChurchCRM's EnvelopeService holds the rules (uniqueness, settings, locks).
 * Its messages quote the number: they are never read nor returned. No number is
 * ever logged or put in an error.
 */
class EnvelopeController
{
    /** First ChurchCRM version with person envelope numbers and commitAssignments(). */
    private const MIN_CRM_VERSION = '7.9.2';

    public function __construct(private CustomRoutesPlugin $plugin)
    {
    }

    /**
     * Whether ChurchCRM's person envelope numbers are turned on, or null when
     * this ChurchCRM is too old to have them. Nothing may touch EnvelopeService
     * while this is null.
     */
    public static function personEnvelopesState(): ?bool
    {
        if (version_compare(VersionUtils::getInstalledVersion(), self::MIN_CRM_VERSION, '<')) {
            return null;
        }

        return EnvelopeService::personEnvelopesEnabled();
    }

    /**
     * Every envelope number above 0 with its holder, sorted by number, persons
     * before families, then by id. Excluded persons, and families whose members
     * are all excluded, are not listed but still count in "highest".
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function envelopes(): array
    {
        $enabled = $this->requireEnvelopeSupport();
        $this->requireFinance($this->currentUser());
        $excludedIds = $this->requireExcludedPersonIds();

        $holders = [];
        foreach (PersonQuery::create()->filterByEnvelope(0, Criteria::GREATER_THAN)->find() as $person) {
            $holders[] = ['envelope' => (int) $person->getEnvelope(), 'personId' => (int) $person->getId(), 'familyId' => null];
        }
        foreach (FamilyQuery::create()->filterByEnvelope(0, Criteria::GREATER_THAN)->find() as $family) {
            $holders[] = ['envelope' => (int) $family->getEnvelope(), 'personId' => null, 'familyId' => (int) $family->getId()];
        }

        $hiddenPersons = array_flip($excludedIds);
        $hiddenFamilies = $this->fullyExcludedFamilies(array_filter(array_column($holders, 'familyId')), $hiddenPersons);
        $items = array_values(array_filter($holders, fn (array $holder) => $holder['personId'] === null
            ? !isset($hiddenFamilies[$holder['familyId']])
            : !isset($hiddenPersons[$holder['personId']])));
        usort($items, fn (array $a, array $b) => [$a['envelope'], $a['personId'] === null, $a['personId'] ?? $a['familyId']]
            <=> [$b['envelope'], $b['personId'] === null, $b['personId'] ?? $b['familyId']]);

        return [200, [
            'success' => true,
            'enabled' => $enabled,
            // Over every holder, hidden ones included: their numbers are taken too.
            'highest' => $holders === [] ? 0 : max(array_column($holders, 'envelope')),
            'count' => count($items),
            'items' => $items,
        ]];
    }

    /**
     * Sets one person's envelope number, or removes it (null). Writing the
     * number the person already holds changes nothing. Neither DateLastEdited
     * nor EditedBy is updated, as in ChurchCRM's Envelope Manager.
     *
     * @param mixed $body parsed JSON body, validated here
     *
     * @return array{0: int, 1: array<string, mixed>}
     */
    public function setPersonEnvelope(int $personId, $body): array
    {
        $enabled = $this->requireEnvelopeSupport();
        $user = $this->currentUser();
        // ChurchCRM asks both: Finance on the person editor, EditRecords on the Envelope Manager.
        $this->requireFinance($user);
        if (!$user->isEditRecordsEnabled()) {
            throw new HttpException(403, 'EditRecords permission required');
        }
        $envelope = $this->validateBody($body);
        if (in_array($personId, $this->requireExcludedPersonIds(), true) || !$this->personExists($personId)) {
            throw new HttpException(404, 'Person not found');
        }
        if (!$enabled) {
            throw $this->disabled();
        }

        try {
            // Never setEnvelope() or SQL, and no transaction around it: ChurchCRM
            // takes its locks in a fixed order inside its own transaction.
            $result = EnvelopeService::commitAssignments([$personId => $envelope ?? 0], null, true);
        } catch (\InvalidArgumentException $e) {
            // Turned off, or the person deleted, since the checks above.
            if (!EnvelopeService::personEnvelopesEnabled()) {
                throw $this->disabled();
            }
            if (!$this->personExists($personId)) {
                throw new HttpException(404, 'Person not found');
            }
            throw $e;
        }
        if ($result['conflicts']['people'] !== []) {
            $heldByFamily = FamilyQuery::create()->filterByEnvelope($envelope)->count() > 0;
            throw new HttpException(409, 'Envelope number already assigned', [
                'envelope' => $heldByFamily ? 'assigned_to_family' : 'assigned_to_person',
            ]);
        }

        return [200, ['success' => true, 'id' => $personId]];
    }

    /** @return bool whether person envelope numbers are turned on */
    private function requireEnvelopeSupport(): bool
    {
        $state = self::personEnvelopesState();
        if ($state === null) {
            throw new HttpException(501, 'ChurchCRM ' . self::MIN_CRM_VERSION . ' or later required');
        }

        return $state;
    }

    private function currentUser(): User
    {
        return AuthenticationManager::getCurrentUser();
    }

    /**
     * @throws HttpException 403 without the Finance permission (also when the
     *                       Finance module is turned off in ChurchCRM)
     */
    private function requireFinance(User $user): void
    {
        if (!$user->isFinanceEnabled()) {
            throw new HttpException(403, 'Finance permission required');
        }
    }

    /**
     * @return int[]
     */
    private function requireExcludedPersonIds(): array
    {
        $ids = $this->plugin->getExcludedPersonIds();
        if ($ids === null) {
            throw new HttpException(503, (string) $this->plugin->getConfigurationError());
        }

        return $ids;
    }

    /**
     * Counts in the database: a lookup by key could return the instance pool's
     * copy of a person deleted meanwhile.
     *
     * @phpstan-impure
     */
    private function personExists(int $personId): bool
    {
        return PersonQuery::create()->filterById($personId)->count() > 0;
    }

    /**
     * Families, among those given, that have members and only excluded ones.
     *
     * @param array<int, int> $familyIds
     * @param array<int, int> $hiddenPersons excluded person ids as keys
     *
     * @return array<int, true>
     */
    private function fullyExcludedFamilies(array $familyIds, array $hiddenPersons): array
    {
        if ($familyIds === []) {
            return [];
        }
        $excluded = [];
        $visible = [];
        foreach (PersonQuery::create()->filterByFamId($familyIds, Criteria::IN)->select(['Id', 'FamId'])->find() as $row) {
            if (isset($hiddenPersons[(int) $row['Id']])) {
                $excluded[(int) $row['FamId']] = true;
            } else {
                $visible[(int) $row['FamId']] = true;
            }
        }

        return array_diff_key($excluded, $visible);
    }

    /**
     * @param mixed $body
     *
     * @return int|null the number to store, null to remove it
     */
    private function validateBody($body): ?int
    {
        // Slim's JSON parser returns null on unreadable JSON.
        if (!is_array($body) || (array_is_list($body) && !empty($body))) {
            throw new HttpException(400, 'JSON object body expected');
        }
        $errors = [];
        foreach (array_keys($body) as $key) {
            if ($key !== 'envelope') {
                $errors[(string) $key] = 'unknown field';
            }
        }
        $envelope = $body['envelope'] ?? null;
        if (
            !array_key_exists('envelope', $body)
            || ($envelope !== null && (!is_int($envelope) || $envelope < 1 || $envelope > EnvelopeService::MAX_ENVELOPE))
        ) {
            $errors['envelope'] = 'integer from 1 to ' . EnvelopeService::MAX_ENVELOPE . ', or null, expected';
        }
        if (!empty($errors)) {
            throw new HttpException(422, 'Invalid data', $errors);
        }

        return $envelope;
    }

    private function disabled(): HttpException
    {
        return new HttpException(409, 'Person envelope numbers are turned off', ['envelope' => 'person_envelopes_disabled']);
    }
}
