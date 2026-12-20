<?php

namespace ChurchCRM\Plugins\HookProbe;

use ChurchCRM\Plugin\AbstractPlugin;
use ChurchCRM\Plugin\Hook\HookManager;
use ChurchCRM\Plugin\Hooks;
use ChurchCRM\Utils\LoggerUtils;

/**
 * Test-only probe, used by scripts/test-finance-routes.sh. It writes one fixed
 * line per hook call: "HOOKPROBE <hook name> <payment group key>", never an
 * amount, a comment or a name. Lives outside plugins/, so it is never released.
 */
class HookProbePlugin extends AbstractPlugin
{
    public function getId(): string
    {
        return 'hook-probe';
    }

    public function getName(): string
    {
        return 'Hook probe (tests only)';
    }

    public function getDescription(): string
    {
        return 'Writes one fixed line per donation.received and gift.recorded call.';
    }

    public function boot(): void
    {
        HookManager::addAction(Hooks::DONATION_RECEIVED, function ($row): void {
            LoggerUtils::getAppLogger()->info('HOOKPROBE ' . Hooks::DONATION_RECEIVED . ' ' . $row->getGroupKey());
        });
        HookManager::addAction(Hooks::GIFT_RECORDED, function ($groupKey): void {
            LoggerUtils::getAppLogger()->info('HOOKPROBE ' . Hooks::GIFT_RECORDED . ' ' . $groupKey);
        });
    }
}
