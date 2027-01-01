<div align="center">

# 🧩 Custom Routes

**ChurchCRM plugin: the custom routes the API does not provide.**

Persons, families, custom fields, events, attendance, payments, pledges and envelope numbers, under
`/plugins/custom-routes/`, for an external application (intranet, sync tool).
A route is added when a need arises.

![Version](https://img.shields.io/static/v1?label=version&message=0.15.0&color=blue) <!-- x-release-please-version -->
![ChurchCRM](https://img.shields.io/badge/ChurchCRM-%E2%89%A5%207.9.0-2a6db0)
![PHP](https://img.shields.io/badge/PHP-8.4-777bb4)
[![Release](https://img.shields.io/github/v/release/EBVN-Tech/churchcrm-plugin?filter=custom-routes-*)](https://github.com/EBVN-Tech/churchcrm-plugin/releases?q=custom-routes)
[![CI](https://github.com/EBVN-Tech/churchcrm-plugin/actions/workflows/ci.yml/badge.svg)](https://github.com/EBVN-Tech/churchcrm-plugin/actions/workflows/ci.yml)
[![Buy me a coffee](https://img.shields.io/badge/Buy%20me%20a%20coffee-lideke-FFDD00?logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/lideke)

[Quick start](#-quick-start) · [Routes](#-routes) · [Settings](#%EF%B8%8F-settings) · [Security](#%EF%B8%8F-security) · [Upgrade](#-upgrade) · [Build the zip](#-build-the-zip) · [Support](#-support) · [Specification](docs/SPEC.md)

</div>

---

## Why

The ChurchCRM 7.8.0 API reads records, but cannot list them all, create them,
or update them from an external application. Custom Routes adds what is missing, as needs arise:

| | |
|---|---|
| 🔁 **Idempotent creation** | `POST` requires an `externalId`: retrying after a network failure does not create a duplicate. |
| ✏️ **Partial update** | `PATCH` only writes the fields sent. An unknown field gives `422`, never a silent omission. |
| 🔐 **ChurchCRM permissions** | `x-api-key` key, permissions of the key's account, security of each custom field. |
| 🙈 **Excluded group** | Technical accounts in a configured group are never returned or editable, except to credit them a payment (Finance permission). |
| 🧾 **History kept** | Records are written through the Propel models: ChurchCRM history notes and hooks included. |

## 🚀 Quick start

**1. Create the external ID fields.** In ChurchCRM, a custom field named
`ext-id` ("Text Field (50 char)", Admin security) for persons, and one for families.

**2. Install.** Admin → Plugins → install from URL, with:

- the zip URL of the [latest `custom-routes-v…` release](https://github.com/EBVN-Tech/churchcrm-plugin/releases?q=custom-routes);
- its SHA-256, shown in the release;
- the id `custom-routes`.

ChurchCRM marks the plugin "unverified": this is normal for a plugin that is not in the official registry.

**3. Check**, with the service account's API key:

```bash
curl -H "x-api-key: <key>" https://<churchcrm>/plugins/custom-routes/ping
```

## 🧭 Routes

Base: `/plugins/custom-routes`. Fields, responses and errors in detail: [`docs/SPEC.md`](docs/SPEC.md).

| Method | Route | Purpose | Required permission |
|---|---|---|---|
| `GET` | `/ping` | checks the installation and settings; `pledges` tells that the pledge routes are there, `personEnvelopes` tells whether person envelope numbers are on; `deposits` tells that the deposit routes are there | valid key |
| `GET` | `/{persons,families}` | full lists, excluding the excluded group | valid key |
| `GET` | `/companies` | the persons whose classification marks them as a company, with their address, envelope number, registration number, legal form and email | Finance |
| `GET` | `/church` | the church's tax ID | Finance |
| `POST` | `/{person,family}` | creates a record (idempotent by `externalId`) | AddRecords |
| `PATCH` | `/{person,family}/{id}` | updates the fields sent | EditRecords |
| `GET` | `/{person,family}/{id}/custom` | reads the allowed custom fields | security of each field |
| `PATCH` | `/{person,family}/{id}/custom` | writes custom fields | EditRecords + security of each field |
| `PATCH` | `/person/{id}/properties` | sets or removes "Do not contact" (email, SMS) | EditRecords |
| `PATCH` | `/person/{id}/note/{noteId}` | replaces the text of a public note, whoever wrote it | EditRecords |
| `GET` | `/payments?from=YYYY-MM-DD` | payments since a date, one element per payment (several fund lines), with its `personId`, its `checkNumber`, the `externalId` the route was given and, since 0.16.0, the `depositId` it is on | Finance |
| `POST` | `/payments` | creates a payment once per `externalId`, credited to a family (`familyId`) or a person (`personId`), over one fund (`fundId`, `amount`) or 2 to 10 (`lines`) (the response carries the key ChurchCRM generated; same request again: same payment, `409` if the content differs; a `CHECK` payment takes a `checkNumber`, recorded once per family and per person, and is refused without one when ChurchCRM requires it; the key of a check carries its number: do not log it or put it in a URL; since 0.16.0, an optional `deposit` puts it in a `Bank` deposit named by the application, found or created in the same transaction, `409` when that deposit is closed or the payment is on another one) | Finance |
| `GET` | `/deposits?externalId=` | since 0.16.0, the number of the deposit the application named, and whether it is closed; `null` when it does not exist | Finance |
| `POST` | `/deposits/payments` | since 0.16.0, puts payments already recorded in a deposit (`add`, the deposit is created when missing) and takes others out (`remove`), all or nothing, 500 keys at most, keys in the body; `409` when the deposit is closed and something would change, or a payment is on another one; never closes or deletes a deposit | Finance |
| `GET` | `/pledges?year=YYYY` | the pledges of one year, one element per pledge and fund, with the payments of that year to the pledged funds summed by person, family and fund; `409` when the fiscal year does not start in January | Finance |
| `POST` | `/pledges` | records a pledge of a person for one fund and year, once: a second one is a `409` | Finance |
| `PUT` | `/pledges` | changes the amount or the fund of a pledge, under the same key; the same request again changes nothing | Finance |
| `POST` | `/pledges/delete` | removes one fund from a pledge (a `POST`, so that the key stays out of the URL) | Finance |
| `GET` | `/funds` | donation funds, active or not | Finance |
| `GET` | `/excluded-persons` | the excluded group and its members, `id` and `name` only, to choose who payouts are credited to | Finance |
| `GET` | `/persons/custom/{code}` | one person custom field for every person where it is filled | security of the field |
| `GET` | `/envelopes` | every donation envelope number with its person or family, and the highest one (ChurchCRM 7.9.2+) | Finance |
| `PUT` | `/person/{id}/envelope` | sets or removes a person's envelope number, under ChurchCRM's uniqueness rules (ChurchCRM 7.9.2+) | Finance + EditRecords |
| `GET` | `/lists/{id}` | options of a ChurchCRM list (classification, family role…) | valid key |
| `POST` | `/events` | creates an event | Add Event |
| `PATCH` | `/events/{id}` | updates an event | Add Event |
| `DELETE` | `/events/{id}` | deletes an event with no attendance | Add Event |
| `GET` | `/events/{id}/attendance` | attendance of an event, excluding the excluded group | valid key |

Reading, activating or deleting a record, reading and adding notes, and the photo stay in
the existing ChurchCRM API (see "Outside the plugin" in the
[specification](docs/SPEC.md#outside-the-plugin-existing-churchcrm-api)). Only *editing* a
note needs the plugin: `PUT /api/note/{id}` accepts the author of the note or an
administrator, so a service account cannot correct a note typed in ChurchCRM itself.

> ⚠️ **Limitation: custom field values are written directly to the database.**
> ChurchCRM 7.8.0 offers no model, service or API to write custom field values: it stores
> each field in a column it adds on the fly (`c1`, `c2`… in `person_custom` and
> `family_custom`), which its Propel models do not know. The `/custom` routes and the
> `externalId` lookup therefore use prepared SQL statements on these tables, like
> ChurchCRM's own record editor and CSV import do. Values are validated against the
> field's type and security first, but these writes add no history note and trigger no
> ChurchCRM hook. Persons and families themselves are written through the Propel models.

## ⚙️ Settings

| Key | Default | Purpose |
|---|---|---|
| `personExternalIdField` | `ext-id` | person custom field that holds the external ID |
| `familyExternalIdField` | `ext-id` | family custom field that holds the external ID |
| `excludedGroupName` | empty | group whose members are never returned or editable, with two exceptions for Finance accounts: `/excluded-persons` lists their `id` and `name`, and `/payments` accepts and returns them as `personId` |
| `companyClassificationName` | empty | classification that marks a person as a company; empty: `/companies` lists none |

A company is a person record with that classification: first name = company name, middle name =
registration number, last name = legal form. The label must match exactly, case and accents
included. When it is empty, or no classification or several have it, `/companies` answers an
empty list with `"unavailableFields": ["company"]`; the other routes are not affected.

An external ID field or an excluded group that is not found, or duplicated, makes the routes
that depend on it answer `503`: no write without an external ID, no record that should have been hidden.

## 🛡️ Security

What the plugin can and cannot do:

| Capability | Used | Detail |
|---|---|---|
| New HTTP routes | yes | only behind ChurchCRM's API key check; each write also checks the key account's permissions |
| Database read | yes | persons, families, custom fields, lists, events and attendance; with the Finance permission, payments, deposits, pledges, funds, envelope numbers, companies and the church's tax ID |
| Database write | yes | Propel models; custom field values with prepared SQL statements (values bound, column names taken from ChurchCRM's own field definitions); a person's envelope number through ChurchCRM's `EnvelopeService`; a `Bank` deposit through its Propel model, and the deposit of a payment already recorded (logged in the finance audit log), never closing or deleting a deposit; pledges and payments through ChurchCRM's `PledgeWriter`, serialized by a MySQL named lock (three exceptions go through the Propel model: removing one fund of a pledge that has no donor and giving each row of a key its own date, method and schedule back, both logged in the finance audit log, and setting a family stored as `0` to `NULL`), and the link from each payment's `externalId` to its key in the plugin's own table `custom_routes_payment_link`, and from each deposit's `externalId` to its number in `custom_routes_deposit_link` (both created on first use) |
| Outbound network calls | no | |
| File system writes | no | |
| Shell, `eval`, `unserialize` | no | |
| Stored secrets | no | settings hold field, group and classification names only |
| ChurchCRM hooks, cron, UI injection | no | |

Logs hold the route, the method and the error type, never a value received or an
exception message.

Each release PR carries a checks report on the exact content released: PHPStan against
ChurchCRM 7.9.3, and ChurchCRM's [`plugin-scan.php`](https://github.com/ChurchCRM/CRM/blob/master/scripts/plugin-scan.php),
the scan ChurchCRM maintainers run on community plugins (manifest, file types, dangerous
functions, outbound hosts, file writes). CI runs the same checks on every change.

Report a vulnerability privately: see [SECURITY.md](../../SECURITY.md).

## 🔼 Upgrade

The ChurchCRM installer never overwrites an installed plugin: uninstall the old
version, then install the new one from its URL with its SHA-256.

> ⚠️ Uninstalling erases the plugin settings: enter them again after each upgrade.

**Upgrade from `people-sync` (0.7.1 and earlier).** The plugin used to be called People Sync. The new id
makes `custom-routes` a different plugin for ChurchCRM, and changes the base URL of the routes:

1. install `custom-routes` and enter its settings again;
2. replace `/plugins/people-sync` with `/plugins/custom-routes` in the calling application;
3. uninstall `people-sync`.

## 📦 Build the zip

From the repository root:

```bash
scripts/build.sh custom-routes
```

The script produces `dist/custom-routes-<version>.zip` (a single `custom-routes` root folder,
no hidden files) and prints its SHA-256. Releases are automatic: see
["Releases"](../../README.md#-releases) at the repository root.

Tests: `php -l` with PHP 8.4, then HTTP calls on a test instance (see
"Tests" in the [specification](docs/SPEC.md#tests)).

## ☕ Support

Custom Routes is free and maintained on my own time. If it saved you time, you can buy me
a coffee: it helps keep it tested on new ChurchCRM versions and add the routes churches ask for.

<a href="https://buymeacoffee.com/lideke"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy me a coffee" height="50"></a>
