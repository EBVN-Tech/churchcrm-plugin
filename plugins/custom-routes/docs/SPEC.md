# Route specification — Custom Routes 0.9.0

Target: ChurchCRM 7.9.0 (`POST /payments` needs it; the other routes were written against 7.8.0). The envelope routes need 7.9.2 and answer `501` before. Route base: `/plugins/custom-routes`.

## Principle

The plugin only adds what the ChurchCRM API cannot do:
list all persons and families, create and update them, read
and write their custom fields. Everything else goes through the existing API (see "Outside the plugin").

Writes go through the Propel models (`Person`, `Family`). Their
`save()` already creates the history notes (`create`, `edit`) and fires
the `person.created`, `person.updated`, `family.created`,
`family.updated` hooks. The plugin never writes SQL into `person_per` or
`family_fam`.
Payments are written by ChurchCRM's own `FinancialService` (see `POST /payments`),
never by SQL into `pledge_plg`. A person's envelope number is written by ChurchCRM's own
`EnvelopeService` (see `PUT /person/{id}/envelope`). Pledges are written by ChurchCRM's
`PledgeWriter` (see `POST /pledges`). A deposit is written through its Propel model (see
`POST /payments`), and so is the deposit of a payment already recorded (see
`POST /deposits/payments`).

The calling application decides itself between creation and update:
it keeps the ChurchCRM ID returned on creation. No known
ID: `POST`. Known ID: `PATCH`. The plugin never tries to
guess a match (by email or by name).

## Authentication and permissions

- `x-api-key` header, checked by ChurchCRM's `AuthMiddleware`.
- Permissions are those of the key's ChurchCRM account:

| Route | Required permission |
|---|---|
| `GET /persons`, `GET /families` | none beyond a valid key (ChurchCRM gives read access to records to every account) |
| `GET /companies`, `GET /church` | Finance |
| `POST /person`, `POST /family` | AddRecords |
| `PATCH /person/{id}`, `PATCH /family/{id}` | EditRecords |
| `GET /person/{id}/custom`, `GET /family/{id}/custom` | security of each field |
| `PATCH /person/{id}/custom`, `PATCH /family/{id}/custom` | EditRecords, plus the security of each field |
| `PATCH /person/{id}/properties` | EditRecords |
| `GET /lists/{id}` | none beyond a valid key |
| `GET /payments`, `POST /payments`, `GET /funds`, `GET /excluded-persons` | Finance (`User::isFinanceEnabled()`) |
| `GET /deposits`, `POST /deposits/payments` | Finance |
| `GET /pledges`, `POST /pledges`, `PUT /pledges`, `POST /pledges/delete` | Finance |
| `GET /persons/custom/{code}` | security of the field |
| `GET /envelopes` | Finance |
| `PUT /person/{id}/envelope` | Finance **and** EditRecords |
| `GET /events/{id}/attendance` | none beyond a valid key |
| `POST /events`, `PATCH /events/{id}`, `DELETE /events/{id}` | AddEvent |

The security of a custom field (`custom_FieldSec`) is an option
number from ChurchCRM list 5 (`1` bAll, `2` bAdmin, `3` bAddRecords,
`4` bEditRecords, `8` bFinance…). The plugin translates it into a name before
`User::isEnabledSecurity()`, as ChurchCRM's pages do.

`GET /api/person/{id}` in ChurchCRM 7.8.0 does not do this translation
(`Person::getVisibleCustomFieldDefinitions()` passes the raw number): a
non-administrator account sees no custom field there. Hence the plugin's
`GET …/custom` route.

A field the account cannot see cannot be written either:
`403`, with nothing saved.

Records are saved under the service account's name (`EnteredBy`,
`EditedBy`). The calling application keeps its own history of who
did what.

## Plugin settings

| Key | Default | Purpose |
|---|---|---|
| `personExternalIdField` | `ext-id` | Name of the person custom field that holds the external ID |
| `familyExternalIdField` | `ext-id` | Name of the family custom field that holds the external ID |
| `excludedGroupName` | empty | Exact name of a ChurchCRM group whose members (technical accounts…) are never returned or editable (two exceptions for payments, see below) |
| `companyClassificationName` | empty | Exact label of the ChurchCRM classification that marks a person as a company (see `GET /companies`) |

`companyClassificationName` is optional: it changes nothing in `configured` or
`configurationError`, and only `GET /companies` reads it.

Both external ID fields must be created in ChurchCRM (type "Text Field (50 char)"),
with Admin security so that they stay hidden. The plugin finds them
by name; the name must be unique. Otherwise `isConfigured()` returns
`false` and the routes that depend on them answer `503`. Renaming the field
in ChurchCRM gives the same `503`: no write without an external
ID.

Excluded group: its members appear in no list, and any route
that targets them by their `id` answers `404`. A family whose members
are all excluded is not listed. If the configured group does not exist (or if two
groups have that name), the routes answer `503` rather than returning
records that should have been hidden. Settings are erased when the
plugin is uninstalled: enter them again after each upgrade.

Two exceptions, both behind the Finance permission, let payouts be credited to a technical
account:

- `GET /excluded-persons` lists the members of the group, by `id` and `name` only;
- `POST /payments` accepts one of them as `personId`, and `GET /payments` returns that `personId`.

## Idempotent creation

`POST /person` and `POST /family` require an `externalId`: 1 to 50
characters from `A-Z a-z 0-9 _ -` (a UUID works).

- An existing record already has this `externalId`: `200` with its `id`,
  nothing is changed.
- Otherwise: creation, `externalId` written in the same transaction,
  `201` with the new `id`.

Retrying a `POST` after a network failure therefore does not create a duplicate. Known
limit: two simultaneous `POST`s with the same `externalId` can create two
records. The calling application sends its creations one at a time.
`POST /payments` follows the same principle with a stronger guarantee: simultaneous
requests with the same `externalId` create one payment, and the link between the `externalId` and
the payment is a table of the plugin (see its section).

## Routes

### `GET /ping`

Since 0.7.1, the response adds `doNotEmailPropertyId` and `doNotSmsPropertyId` (integer, or `null` if not set).
Since 0.9.0, it adds `noteEdit: true`: a calling application can turn a feature on as soon as
the plugin is installed, without comparing version numbers or probing a route for a `404`.

The response also has `pledges: true` when the four `/pledges` routes below are there, as `noteEdit`
does for the note edit.

Since 0.16.0, `deposits: true` tells that all of this is there: `deposit` and `depositId` of
`POST /payments`, `depositId` of `GET /payments`, `GET /deposits` and `POST /deposits/payments`.

Checks the installation: `personEnvelopes` (see below), `version`, `userId`, `addRecords`, `editRecords`,
`configured`, `configurationError`, `excludedGroup` (configured name) and
`excludedPersons` (number of hidden persons).

`userId` is the ChurchCRM user behind the API key. It tells the calling application
which notes it wrote itself, hence which ones the ChurchCRM API lets it edit
(see `PATCH /person/{id}/note/{noteId}`).

`personEnvelopes` tells whether ChurchCRM's person envelope numbers are turned on: `true` when
both `bUseDonationEnvelopes` and `bPersonEnvelopeNumbers` are on, `false` otherwise, `null`
before ChurchCRM 7.9.2 (the envelope routes then answer `501`).

### `GET /persons`

All persons excluding the excluded group, sorted by last name then first name. No
pagination: a few hundred records fit in one response. No
custom field: the IBAN is read record by record via `…/custom`.

```json
{ "success": true, "count": 1, "items": [ {
  "id": 12, "firstName": "Leah", "lastName": "Moore", "familyId": 3,
  "familyRoleId": 3, "classificationId": 1, "active": true,
  "email": null, "cellPhone": null,
  "birthDay": 2, "birthMonth": 5, "birthYear": 2019,
  "doNotEmail": false, "doNotSms": false
} ] }
```

`doNotEmail` / `doNotSms`: the person has the property set in
ChurchCRM's `iDoNotEmailPropertyId` / `iDoNotSmsPropertyId` (`false` if the
setting is empty).

### `GET /families`

All families, sorted by name, with `memberCount` (excluding the excluded group):
`id`, `name`, `address1`, `address2`, `zip`, `city`, `homePhone`, `active`,
`memberCount`, `weddingDate`. A family has no email: ChurchCRM 7.9.0 drops `fam_Email`, so
the field is neither read nor written (a body that sends it gets a 422).

Since 0.16.0, `weddingDate` is the family's wedding date (`fam_WeddingDate`) as `YYYY-MM-DD`,
`null` when the family has none. The key is always there.

### `GET /companies`

The persons that are companies: those whose classification (ChurchCRM list 1) has the label
set in `companyClassificationName`. Needs the Finance permission (`403` otherwise).

```json
{ "success": true, "unavailableFields": [], "companies": [
  { "id": 412, "name": "Example Bakery", "address1": "12 Example Street", "address2": null,
    "zip": "00000", "city": "Exampletown", "active": true, "envelope": 310,
    "registrationNumber": "123456789", "legalForm": "SARL", "email": null } ] }
```

- Every person with that classification, deactivated ones included (`active: false`), sorted by
  `id`, which is a person id. Families are never listed. Members of the excluded group are not
  returned.
- A company record uses the person's name fields: `name` is the first name,
  `registrationNumber` the middle name, `legalForm` the last name.
- `address1`, `address2`, `zip`, `city` and `email` are the person's own: a family's address is
  never used instead.
- `envelope`: the person's envelope number, `null` without one. It is read from the person, so it
  is returned on any ChurchCRM version and while person envelope numbers are off.
- Text is trimmed; a value with nothing left is `null`, `name` included.
- The label is compared exactly with the setting, case and accents included, once the setting
  is trimmed. When the setting is empty, or no classification or several have that label,
  `unavailableFields` is `["company"]`, `companies` is empty and the answer is still `200`.
  `unavailableFields` is `[]` otherwise, including when no person has the classification.
- Checks, in this order: Finance permission (`403`), excluded group (`503` if it is set but not
  found, even with an empty company setting), classification.

### `GET /church`

The church's tax ID, to issue receipts. Needs the Finance permission (`403` otherwise).

```json
{ "success": true, "taxId": "00-0000000" }
```

`taxId` is ChurchCRM's `sChurchTaxId` setting, trimmed, `null` when it is empty or not set. Its
format is not checked.

### `GET /payments?from=YYYY-MM-DD`

Payments (`plg_PledgeOrPayment = 'Payment'`) dated `from` or later, one element per payment,
sorted by date then `id`. Pledges are never returned. Needs the Finance permission:
`403` otherwise. `isFinanceEnabled()` is also `false` when ChurchCRM's Finance module is
turned off (`bEnabledFinance`), so the routes answer `403` then too.

`from` is required: absent or not a real `YYYY-MM-DD` date, `422` with `fields.from` and
without the received value.

```json
{ "success": true, "count": 1, "items": [ {
  "key": "cash|0|3|1|2026-12-03", "id": 10, "date": "2026-12-03", "familyId": 3,
  "personId": 12, "method": "CASH", "checkNumber": null, "total": 100, "depositId": 7,
  "lines": [
    { "id": 10, "fundId": 1, "amount": 61.37, "comment": "" },
    { "id": 11, "fundId": 2, "amount": 38.63, "comment": "" }
  ]
} ] }
```

- ChurchCRM stores one row (`plg_plgID`) per fund. Rows that share a `plg_GroupKey` are one
  payment: `key` is that GroupKey, `id` the smallest `plg_plgID` of the group, `lines` one entry
  per row (sorted by `id`), `total` the sum of the amounts rounded to 2 decimals.
- `familyId` is an integer, or `null` for a payment with no family.
- `personId` is the person the payment is credited to (`plg_PerID`), an integer, or `null` when it
  is credited to no person, for any payment, created by the route or not. It is returned for a
  person of the excluded group too.
- `method` is ChurchCRM's code (`CASH`, `CHECK`, `BANKDRAFT`, `CREDITCARD`).
- `checkNumber` is text, without leading zeros (ChurchCRM stores an integer), or `null` when there
  is none (a stored `0` is none), for any payment, created by the route or not. It is the number of
  the first row of the payment that has one.
- `externalId` is the identifier the calling application gave to `POST /payments` for this
  payment (text, as it was first sent), or `null` for a payment created any other way (ChurchCRM's
  screens or API, SQL): only payments created by the route have a link (see `POST /payments`).
- Since 0.16.0, `depositId` is the ChurchCRM deposit the payment is on (`plg_depID`), an integer,
  or `null` when it is on none or when that deposit no longer exists, for any payment, created by
  the route or not. It is that of the first row whose deposit exists.
- **`key` is the only stable identity.** ChurchCRM may rewrite the rows of a group when the
  payment is edited (`id` and line `id` values can change), so `id` and the line `id` values must
  not be stored as identifiers. A caller that needs to find a payment again uses `key`, or
  `externalId` for a payment it created through the route. (Because the sort uses `id`, an edited
  payment can change place among payments of the same date.)

### `POST /payments`

Creates one payment, once per `externalId`, over one fund or over several (2 to 10). Needs the
Finance permission (`403` otherwise, checked before the body is read). Body (JSON object):

| Field | Required | Rule |
|---|---|---|
| `externalId` | yes | 1 to 50 characters from `A-Z a-z 0-9 _ -` |
| `date` | yes | real `YYYY-MM-DD` date |
| `personId` | no | ID of an existing person the payment is credited to, see "Person" |
| `familyId` | yes, unless `personId` is sent | without `personId`: ID of an existing family, or `null` for a payment without family. With it: see "Person" |
| `method` | yes | `CASH`, `CHECK` or `BANKDRAFT` |
| `checkNumber` | no, `CHECK` only | **text** of 1 to 16 digits (`0` to `9`), not only zeros; leading zeros are dropped. Required by ChurchCRM's rule, see "Check number" |
| `fundId` | one fund form | ID of an existing donation fund (active or not) |
| `amount` | one fund form | decimal **text** from `"0.01"` to `"999999.99"`, 2 decimals at most (a JSON number is refused: no rounding surprise) |
| `lines` | several funds form | list of 2 to 10 objects `{ "fundId": integer, "amount": "text" }`, each with the rules of `fundId` and `amount` above, nothing else in an object, each fund at most once, the sum of the amounts at most `"999999.99"` |
| `comment` | no | text of 200 characters at most, default empty; no 4-byte character (emoji): ChurchCRM's column is 3-byte `utf8` |
| `deposit` | no | object: the deposit to put the payment in, see "Deposit" |

Send `fundId` and `amount` (one fund) **or** `lines` (several funds), never both and never neither.

```json
{ "externalId": "stmt-2026-12-0042", "date": "2026-12-03", "familyId": 3,
  "method": "BANKDRAFT", "fundId": 1, "amount": "100.00", "comment": "donor:42" }
```

```json
{ "externalId": "stmt-2026-12-0043", "date": "2026-12-03", "familyId": 3,
  "method": "BANKDRAFT", "comment": "donor:42",
  "lines": [ { "fundId": 1, "amount": "80.00" }, { "fundId": 2, "amount": "40.00" } ] }
```

- **Person.** A payment can be credited to a person; its family follows.

  | Body | Effect |
  |---|---|
  | no `personId` | `familyId` is required (`null` allowed), the payment is credited to no person |
  | `personId` integer, no `familyId` | credited to the person, with the family they have (or none) |
  | `personId` integer and `familyId` | `familyId` must be the person's family (`null` if they have none), else `422`, `fields.personId` = `"not in this family"` (any other value, an unknown family included) |
  | `personId` unknown, `null` or not a JSON integer | `422`, `fields.personId` = `"existing person ID expected"` |

  A person of the excluded group is accepted: this is the documented exception, for payouts.
  `personId` and the family are written on every row. If the person changes family between the
  reading of the request and the write, the route answers `500` and writes nothing: the next try
  reads the new family (without `familyId`, the same request passes).

  ```json
  { "externalId": "payout-2026-12-0007", "date": "2026-12-03", "personId": 4,
    "method": "BANKDRAFT", "fundId": 1, "amount": "100.00" }
  ```

- **Several funds.** One ChurchCRM row per line, all under the same GroupKey, with the same
  date, family, method and `comment` on every row. `GET /payments` returns the payment under that
  `key` with one entry in `lines` per fund, at the amounts sent, sorted by fund. The order of
  `lines` in the request does not matter. The one fund form is unchanged.

- **The key is ChurchCRM's.** Since ChurchCRM 7.9.0 the key of a payment is generated by ChurchCRM
  (`PledgeWriter`), not chosen by the caller: `<method>|<n>|<family>|<fund>|<date>`, for example
  `draft|0|12|3|2026-12-20` (`<method>` is `cash`, `check`, `draft` or `credit`, `<fund>` the first
  fund). For a check with a number, `<method>` is that number, without leading zeros:
  `1234|0|12|3|2026-12-20`. **The key of a check therefore carries the check number: a calling
  application must not log it or put it in a URL** (web servers log paths and query strings).
  The route returns it in `key`, and it is the `key` of `GET /payments` and the
  `plg_GroupKey` in the database. It is never `ext|<externalId>`. `externalId` and `amount` are
  matched to the end of the text: a trailing line break is a `422`.
- **The link.** The route records which `externalId` created which key in its own table,
  `custom_routes_payment_link` (`external_id`, `group_key`, `created_at`; InnoDB, utf8mb4), written
  in the same transaction as the payment. No ChurchCRM table or column is changed. The table is
  created on first use (`CREATE TABLE IF NOT EXISTS`, by the first `GET /payments` or
  `POST /payments`), so an upgrade needs no step. If it is dropped, the next call creates it empty:
  the links are lost, so an `externalId` already used is created again as a new payment, and
  `GET /payments` gives `externalId: null` until then. A payment created by an earlier
  version of the route on ChurchCRM 7.8.0 (key `ext|<externalId>`) has no link.
- **Case.** `external_id` is compared without case, so `Abc` and `abc` are one link: the second
  spelling is a `409` (the stored `externalId` is not the one sent), never a `200` that returns a
  payment under an identifier it was not created with. The lock name is built from the lowercased
  `externalId`. A calling application should keep one spelling per `externalId`.
- Created: `201` and `{ "success": true, "key": "<ChurchCRM key>", "created": true, "depositId": null }`
  (`depositId`, since 0.16.0: the deposit the payment is on, as in `GET /payments`).
- The same request again: `200`, the same `key`, `created: false`, nothing new is written (no row,
  no link, no hook), except the filing of a payment that was on no deposit (see "Deposit").
  `deposit` is not part of the content compared.
- The same request again with the lines in another order is the same request: `200`, `created: false`.
- The same `externalId` with another person (with and without `personId` included), date, family,
  method, check number (or none), comment, fund, amount or number of lines: `409`, nothing changed.
  `familyId` is compared only when it is sent: a `personId` request without it still matches after
  the person changed family. (A `familyId` that is sent must first be the person's current family,
  so the former one is a `422`.) This includes a payment created with one fund and replayed with `lines`
  (or the other way round). The same goes for a payment edited in ChurchCRM since its creation: the
  stored payment is the reference, a replay of the original request no longer matches it. A
  payment **deleted** in ChurchCRM since its creation is a `409` as well (nothing left to match),
  never a second payment: the link stays. `"0001234"` and `"1234"` are the same check number.
- `422` with the name of every invalid field in `fields` (never the received value) for: a missing or
  malformed `externalId`, `date`, `familyId` (without `personId`, an absent key is an error: send
  `null`), `personId` (see "Person"), `method`,
  `fundId` or `amount`; a `checkNumber` that is not valid (`"text of 1 to 16 digits, not only zeros"`,
  `null` included) or sent with `CASH` or `BANKDRAFT` (`"only for a CHECK payment"`); a fund or
  family that does not exist; a `comment` over 200 characters or with an emoji; an unknown field. Everything is checked before the first write. The errors of `lines` are
  reported under the single key `lines`, with a fixed message (never which element or value):
  `lines` together with `fundId` or `amount`; neither `lines` nor `fundId` and `amount`; `lines` that
  is not a list; fewer than 2 or more than 10 elements; an element that is not an object, has another
  key, or has no valid `fundId` or `amount`; a fund that does not exist; the same fund twice; a sum
  above `"999999.99"`.
- `400` for a body that is not a JSON object.
- **Check number.** `checkNumber` is written to ChurchCRM's `plg_CheckNo` on every row of the
  payment. ChurchCRM's own rules apply to a new payment (a replay is answered from the link first,
  so its own rows are not a duplicate):
  - One number per family, at any date (`FinancialService::locateFamilyCheck()`), and, for a
    payment with `personId`, one number per person: a row with that number for the same family
    **or** the same person refuses it, whether the first check was entered through this route or in
    ChurchCRM (a pledge row with that number counts too: it is ChurchCRM's rule). The person rule
    covers a person without family, or who changed family. The refusal is a `422` with exactly
    `{ "success": false, "error": "Invalid data", "fields": { "checkNumber": "already recorded for this family" } }`;
    nothing is written, no hook fires. A calling application can rely on this text, which is the
    same for a person. The same number is accepted when neither the family nor the person already
    has it, and for a payment with neither (`familyId: null`, no `personId`).
  - Without `checkNumber` (`FinancialService::validateChecks()`): with ChurchCRM's
    `bRequireCheckNumber` setting on (its default), a `CHECK` payment is refused with `422` and exactly
    `{ "success": false, "error": "Invalid data", "fields": { "checkNumber": "check number required by this ChurchCRM for a CHECK payment" } }`;
    nothing is written. With the setting off, the payment is created.

- **Deposit** (since 0.16.0). Without `deposit`, no deposit is created or changed, and a new
  payment has none (`plg_depID` is `NULL`). With it:

  ```json
  { "externalId": "stmt-2026-12-0044", "date": "2026-12-03", "familyId": 3,
    "method": "CHECK", "checkNumber": "1234", "fundId": 1, "amount": "100.00",
    "deposit": { "externalId": "stmt-2026-12", "date": "2026-12-31", "comment": "December statement" } }
  ```

  | Field of `deposit` | Required | Rule |
  |---|---|---|
  | `externalId` | yes | the identifier the calling application chose for the deposit: same rule as the payment's `externalId`, compared without case |
  | `date` | yes | real `YYYY-MM-DD` date |
  | `comment` | no | same rule as the payment's `comment` |

  - The deposit of this `externalId` is found, or created: type `Bank`, open, with this `date` and
    `comment`. They are used at creation only and never change an existing deposit. Every method
    (`CHECK`, `CASH`, `BANKDRAFT`) goes in the same `Bank` deposit.
  - A new payment is created in it, in one transaction: both are written, or neither. A refused
    payment creates no deposit.
  - A replay of a payment that is on no deposit files it: only the deposit of its rows, the last
    edit date and the editor change, with a `payment.update` entry in ChurchCRM's finance audit log
    and no hook. A replay of a payment already on this deposit changes nothing, even when the
    deposit is closed.
  - `409` `{ "success": false, "error": "Deposit refused", "fields": { "deposit": "closed" } }`
    when the deposit is closed and the payment has to be put in it, and
    `"already in another deposit"` when the payment is on another deposit. Nothing is written. A
    calling application can rely on both texts.
  - `422` for an invalid `deposit`: `fields["deposit.externalId"]`, `fields["deposit.date"]`,
    `fields["deposit.comment"]`, or `fields.deposit` when it is not an object with these keys only
    (`null` included).
  - The link is kept in the plugin's table `custom_routes_deposit_link` (`external_id`,
    `deposit_id`, `created_at`), created on first use: by the first `POST /payments` with a
    `deposit`, `GET /deposits` or `POST /deposits/payments`. A deposit
    deleted in ChurchCRM (which deletes its payments) is replaced by a new one at the next send
    with the same `externalId`. If the table is dropped, the links are lost and the next send
    creates another deposit.
  - The plugin never closes, reopens or deletes a deposit. `GET /ping` announces all the
    deposit routes with `deposits: true`.
  - To file or take out payments already recorded, without sending them again, see
    `POST /deposits/payments`.
- **Hooks.** A creation fires ChurchCRM's `donation.received` hook once per row and
  `gift.recorded` once for the payment (with the returned `key`), after the commit, as ChurchCRM's
  own payment editor does. A replay (`200`) and a refusal (`409`, `422`) fire none. A hook
  subscriber that fails does not change the response.
- `plg_FYID` is the fiscal year of the payment date (`FiscalYearUtils::getFiscalYearIdForDate()`,
  so it follows `iFYMonth`).
- **Concurrency.** ChurchCRM has no unique index on `plg_GroupKey`. The lookup and the creation run
  under a MySQL named lock (`GET_LOCK`, name `sha1(lowercase(externalId))`, 10 seconds) and in one
  transaction with the link; the lock is always released. Two simultaneous requests with the same
  `externalId` create one payment: one answers `201`, the other `200`. A check with a number and a
  family takes a second lock (name `sha1('check|<familyId>|<number>')`), or, for a person without
  family, `sha1('check|person|<personId>|<number>')`, so two simultaneous
  requests with different `externalId` record it once: one answers `201`, the other `422`. Either
  lock not obtained within 10 seconds: `503`, nothing created, retry the same request. ChurchCRM's
  own screens do not take these locks. Payments sent at once can still conflict in the database (a
  deadlock, or a record changed since it was read): the whole transaction then runs again, under the
  same locks, 5 attempts at most with a short random wait. Only the committed attempt fires hooks.
  A conflict at the fifth attempt is a `500` `"Internal error"`, nothing written: retry the same
  request. No other error is retried. With a `deposit`, a further lock (name
  `sha1('deposit|' + lowercase(externalId))`) is taken after these, so two simultaneous sends with
  the same new deposit create one deposit; not obtained within 10 seconds: `503`. The deposit is
  read with a share lock, so it cannot be closed before the payment is committed. A new payment
  with a `deposit` locks its family, then its donor and the account of the key, before the deposit:
  family before person, as ChurchCRM does.
- **ChurchCRM version.** The rows are written by ChurchCRM's `PledgeWriter` (audit log, history,
  hooks), as its own payment editor does; the plugin needs ChurchCRM 7.9.0 (`minimumCRMVersion`),
  where `FinancialService::insertPledgeorPayment()` no longer exists. Any error from ChurchCRM while
  writing is a `500` `"Internal error"` and nothing is written (database conflicts: see above).
- No amount, comment, check number or other received value in an error message or in the plugin's
  log.

### `GET /deposits?externalId=`

Since 0.16.0. Whether the deposit the calling application named `externalId` exists, and whether
it is closed. Needs the Finance permission, checked first (`403` otherwise).

```json
{ "success": true, "deposit": { "id": 7, "closed": false } }
```

- `externalId` is the one sent in `deposit.externalId` (same rule, compared without case).
- `deposit` is `null` when no deposit was ever created for it, or when that deposit was deleted
  in ChurchCRM.
- `422` with `fields.externalId`, without the received value, when it is absent or not valid.
- No deposit is listed, created, closed, reopened or deleted.

### `POST /deposits/payments`

Since 0.16.0. Puts payments already recorded in a deposit, and takes others out of it, all or
nothing. Needs the Finance permission (`403` otherwise, checked before the body is read). Body
(JSON object):

```json
{ "deposit": { "externalId": "stmt-2026-12", "date": "2026-12-31", "comment": "December statement" },
  "add": [ "draft|0|12|3|2026-12-20" ], "remove": [] }
```

| Field | Required | Rule |
|---|---|---|
| `deposit` | yes | as in `POST /payments`, see "Deposit": `externalId`, `date`, optional `comment` |
| `add` | no | list of payment keys (the `key` of `GET /payments`), each a text of 1 to 64 characters |
| `remove` | no | same rule |

`add` and `remove` hold 500 keys at most together, counted as sent, and no key may be in both.
A key sent twice in one list counts once. A key is matched to the letter.

```json
{ "success": true, "depositId": 7 }
```

- **add**: every payment enters the deposit, found by its `externalId` or created (type `Bank`,
  open, with this `date` and `comment`) when it is missing or was deleted. It is created only when
  a payment has to enter it. Any payment is accepted, created by the route or not, with or without
  a donor, of any method.
- **remove**: every payment leaves the deposit (`plg_depID` is `NULL`) and still exists. An
  emptied deposit stays.
- Only the deposit of the rows, the last edit date and the editor change: amounts, funds, donor,
  method, check number and comments do not. Each changed payment has a `payment.update` entry in
  ChurchCRM's finance audit log. No `donation.received` or `gift.recorded` hook fires.
- A key already where it is asked to be changes nothing: a key of `add` already in this deposit, a
  key of `remove` not in it (an unknown key included). When nothing is to change, the answer is
  `200`, even when the deposit is closed, and nothing is written or logged.
- `depositId` is the deposit of this `externalId`, `null` when there is none (nothing to add, and
  no deposit).
- Refusals, nothing written, in this order:
  - `422` `{ "success": false, "error": "Invalid data", "fields": { "add": "unknown payment" } }`
    when a key of `add` is not that of a payment (unknown, or the key of a pledge).
  - `409` `{ "success": false, "error": "Deposit refused", "fields": { "add": "already in another deposit" } }`
    when a payment of `add` is on another deposit that exists.
  - `409` `{ "success": false, "error": "Deposit refused", "fields": { "deposit": "closed" } }`
    when the deposit is closed and at least one payment has to enter or leave it.
  - A calling application can rely on these three texts.
- `422` with the name of every invalid field in `fields` for: an invalid `deposit` (as in
  `POST /payments`), `add` or `remove` that is not a list of keys, more than 500 keys (named on
  each list that has keys), a key in both lists (`fields.remove`), an unknown field. `400` for a
  body that is not a JSON object.
- **Concurrency.** The request runs under the named lock of the deposit (as `POST /payments`, not
  obtained within 10 seconds: `503`, nothing written) and in one transaction, which locks the rows
  of the payments, in key order, then the deposit. It is run again after a database conflict.
  Two requests that file one payment in two deposits: one answers `200`, the other `409`.
- No key or received value in an error message or in the plugin's log. Keys are sent in the body,
  never in the URL.

### `GET /pledges?year=YYYY`

The pledges of one year, with what was paid to the pledged funds. A pledge is never counted as a
payment. Needs the Finance permission, checked before anything is read (`403` otherwise).

```json
{ "success": true, "year": 2026, "firstYear": 2024,
  "pledges": [ { "key": "…", "fundId": 1, "personId": 12, "familyId": 3, "amount": "1200.00", "date": "2026-01-15" } ],
  "payments": [ { "personId": 12, "familyId": 3, "fundId": 1, "amount": "101.30" } ] }
```

- `year` is a calendar year from 1997 to 2155. Absent, not a whole number or out of range: `422`
  with `fields.year`, without the received value.
- A year is ChurchCRM's fiscal year `year - 1996` (`plg_FYID`). Rows are selected on it, never on
  their date: a pledge or payment dated in another calendar year counts where its fiscal year says.
  When the fiscal year starts after January (`iFYMonth` above 1), the calendar year does not match it:
  `409` with `fields.fiscalYear` = `must start in January`.
- `pledges`: the `Pledge` rows of the year, one element per group key (`key`) and fund, so a pledge
  over two funds gives two elements. `amount` is the whole amount pledged for the year. `date` is
  `YYYY-MM-DD`. The same donor may appear twice: ChurchCRM does not make pledges unique.
  `POST /pledges` and `PUT /pledges` refuse to create a second one; ChurchCRM's own screens do not.
- `payments`: the `Payment` rows of the year, summed by person, family and fund, for the funds that
  have a pledge that year. Payments to other funds are left out. Donors who pledged nothing are
  included: the caller decides which elements face a pledge.
- `personId` and `familyId` are integers or `null`, never `0`. Persons of the excluded group are
  returned like any other, as in `GET /payments`.
- Amounts are decimal text with 2 decimals.
- `firstYear` is the first year that has a pledge, `null` when there is none.
- `year` without pledges: `200` with `"pledges": []` and `"payments": []`.
- The order of the elements is not part of the contract.
- `key` identifies a pledge. Do not log it or put it in a URL.

### Writing pledges: what the three routes share

`POST /pledges`, `PUT /pledges` and `POST /pledges/delete` need the Finance permission, checked
before anything is read (`403` otherwise). One pledge is one group key and fund, as in
`GET /pledges`. They write `Pledge` rows only, through ChurchCRM's `PledgeWriter`: a payment is
never created, changed or deleted, and ChurchCRM records each write in its finance audit log.
Three writes go through the Propel model instead, in the same transaction: removing one fund of a
pledge with no donor, which the writer refuses to write; giving each row of a key its own date,
payment method and schedule back after the writer gave them all the same; and turning a family
stored as `0` (data from before ChurchCRM 7.9.3) into `NULL` before the writer runs. The first two
are recorded in the audit log too.

- The body is a JSON object (`400` otherwise). A field that is missing, unknown or of the wrong
  form is a `422` naming it, without the received value, and nothing is written.
- When the fiscal year starts after January (`iFYMonth` above 1): `409` with `fields.fiscalYear` =
  `must start in January`.
- `amount` is decimal text from `"0.01"` to `"999999.99"`, 2 decimals at most: the whole amount
  pledged for the year.
- Each write runs under a MySQL named lock per donor, fund and fiscal year
  (`sha1('pledge|person|<personId>|<fundId>|<fiscal year id>')`, or `family|<familyId>` for a
  pledge without person), in one transaction, run again after a database conflict. Lock not
  obtained within 10 seconds: `503`, nothing is written.
- The donor of a pledge is its person, else its family (a pledge entered in ChurchCRM without
  person). A family's own pledge does not count as a pledge of its members.
- `key` is sent in the body, never in the URL. Do not log it.

### `POST /pledges`

```json
{ "personId": 12, "fundId": 1, "year": 2026, "amount": "1200.00", "date": "2026-01-15" }
```

- `personId`: an existing person. The pledge is recorded in the family they have, or none.
- `fundId`: an existing fund, active or not.
- `year`: the calendar year pledged for, an integer from 1997 to 2155. It sets the fiscal year,
  whatever `date` says.
- `date`: `YYYY-MM-DD`, the date of the pledge.
- `201 { "success": true, "key": "…" }`. The row has no payment method, schedule, comment or
  non-deductible part. ChurchCRM's `donation.received` hook fires after the commit.
- The person already has a pledge for this fund and year, whatever its amount: `409` with
  `fields.pledge` = `already recorded`, nothing is written. Two members of one family may each
  pledge to the same fund. Simultaneous requests give one `201` and one `409`.

### `PUT /pledges`

```json
{ "key": "…", "fundId": 1, "newFundId": 2, "amount": "1500.00" }
```

Sets the amount of the pledge (`key`, `fundId`) and its fund, `newFundId`, equal to `fundId` to
change the amount only. `200 { "success": true, "key": "…" }`, the same key.

- Donor, recorded family, fiscal year, date, payment method, check number, comment, schedule,
  installment amount and the other funds of the key do not change, also when the rows of the key
  differ there (two pledges ChurchCRM 7.8.0 stored under one key). A new fund takes those of the
  pledge it replaces. A non-deductible part above the new amount is
  brought down to it. ChurchCRM's last-edit date and editor are updated on every row of the key.
- Rows the key holds twice for one fund (data from ChurchCRM 7.8.0) become one row of the amount
  sent, with the date, payment method and schedule of the first, and their comments, non-deductible
  and installment amounts together (no installment amount when the first has none).
- The same request again after it succeeded: `200`, nothing is written. A `fundId` the key no
  longer has is accepted when the key holds `newFundId` at that amount.
- `newFundId` already pledged by the same donor for the same year, under this key or another:
  `409` with `fields.pledge` = `already recorded`. Changing the amount only stays possible when
  ChurchCRM already holds such a duplicate.
- A pledge with neither person nor family: `409` with `fields.donor` = `missing`. Its deletion works.

### `POST /pledges/delete`

```json
{ "key": "…", "fundId": 1 }
```

Removes this fund from the pledge: `200 { "success": true, "key": "…" }`. The other funds of the
key stay; the last one takes the pledge with it. The same request again: `404`.

For `PUT /pledges` and `POST /pledges/delete`:

- Unknown key, fund that the key does not have, or key of a payment: `404`.
- A key whose rows mix a payment and a pledge, several donors or several fiscal years: `409` with
  `fields.key` = `shared`, nothing is written. ChurchCRM writes every row of a key at once, so such
  a pledge can only be corrected in ChurchCRM.
- ChurchCRM 7.9.3 refuses to write a key where a fund has a non-deductible part above its amount.
  When that is another fund of the key: `500`, nothing is written, until that fund is corrected in
  ChurchCRM or removed with `POST /pledges/delete`.

### `GET /funds`

Every donation fund, active or not, sorted by name: `id`, `name`, `active` (boolean). Needs the
Finance permission (`403` otherwise).

```json
{ "success": true, "count": 1, "items": [ { "id": 1, "name": "General", "active": true } ] }
```

### `GET /excluded-persons`

The members of the excluded group, so that the calling application can choose the person its
payouts are credited to. Needs the Finance permission (`403` otherwise).

```json
{ "success": true, "group": "Technical accounts", "count": 1,
  "items": [ { "id": 4, "name": "Tech Account" } ] }
```

- `group` is the configured `excludedGroupName`.
- `name` is the first name then the last name, surrounding spaces removed, `""` when the record
  has neither. Sorted by `name` ignoring case, then `id`. No other field.
- No group configured: `group` is `""` and `items` is empty.
- Configured group not found, or two groups with that name: `503`.

### `GET /persons/custom/{code}`

One person custom field (`c7`…) for every person where it is filled, sorted by `id`, without
the members of the excluded group:

```json
{ "success": true, "count": 1, "items": [ { "id": 12, "value": "0042" } ] }
```

`value` is text: leading zeros are kept. Same rules as `GET /person/{id}/custom`: the code must
be a custom field of persons, and not the external ID field (`422` with `fields.code`, without the
received value); a field the account cannot see answers `403`. The code is checked against
ChurchCRM's field definitions before it is used as a column name.

### `GET /envelopes`

Every donation envelope number with its holder, person or family. Needs ChurchCRM 7.9.2
(`501` before) and the Finance permission (`403` otherwise). Excluded group not found: `503`.

```json
{ "success": true, "enabled": true, "highest": 215, "count": 2, "items": [
  { "envelope": 42, "personId": 12, "familyId": null },
  { "envelope": 215, "personId": null, "familyId": 3 } ] }
```

- `enabled`: ChurchCRM's person envelope numbers are turned on (`EnvelopeService::personEnvelopesEnabled()`).
  `items` and `highest` are returned even when it is `false`.
- `items`: every number above `0`, deceased and inactive persons included, sorted by number, then
  persons before families, then by id. One of `personId` and `familyId` is `null`. Persons of the
  excluded group, and families whose members are all excluded, are not listed.
- `highest`: the highest number stored, **every holder included, excluded ones too**; `0` when there
  is none.
- Families may share a number. A person's number should not repeat, but ChurchCRM only checks it
  while person envelope numbers are turned on.

### `PUT /person/{id}/envelope`

Sets or removes one person's envelope number. Needs the Finance permission **and** EditRecords
(ChurchCRM asks Finance on its person editor and EditRecords on its Envelope Manager).

JSON body: `{ "envelope": 42 }`, or `{ "envelope": null }` to remove the number. Response `200`:
`{ "success": true, "id": 12 }`, also when the person already holds that number. A number that another
holder shares already (data written outside ChurchCRM's checks) is refused with `409`, even unchanged.

| Case | Response |
|---|---|
| ChurchCRM before 7.9.2 | `501` |
| Missing permission | `403` |
| Body that is not a JSON object | `400` |
| `envelope` absent, not a JSON integer (`"42"`, `4.5`), or outside 1 to 8388607; unknown field | `422`, `fields.envelope` or the name of the unknown field |
| Excluded group not found (see the plugin settings) | `503` |
| Unknown person, or in the excluded group | `404` |
| Person envelope numbers turned off (set and remove) | `409`, `fields.envelope` = `person_envelopes_disabled` |
| Number held by another person | `409`, `fields.envelope` = `assigned_to_person` |
| Number held by a family (alone or with another person) | `409`, `fields.envelope` = `assigned_to_family` |

- The write goes through ChurchCRM's `EnvelopeService::commitAssignments()`, which checks
  uniqueness and takes its own database locks: two simultaneous requests for one number give one
  `200` and one `409`. A refused request writes nothing.
- The record's `DateLastEdited` and `EditedBy` are **not** updated, as in ChurchCRM's Envelope
  Manager. Known ChurchCRM behavior: on a record edited before, its history gains an "Updated"
  entry that repeats the date and author of that earlier edit.
- ChurchCRM's `person.updated` hook fires when the number changes.
- Family numbers cannot be written, and the two settings cannot be changed, through the plugin.

### `POST /person`

JSON body. `externalId`, `firstName` and `lastName` required. Without
`country`, the default country from the ChurchCRM settings is applied, as
in its editors.

Response `201` (or `200` if the `externalId` already exists):

```json
{ "success": true, "id": 123, "created": true }
```

### `PATCH /person/{id}`

JSON body, all fields optional, at least one. Only the fields
present change. `null` clears a field (`0` for integer fields), except
for required fields. `externalId` cannot be changed. `404` if the
person does not exist.

Response `200`: `{ "success": true, "id": 123 }`.

### Person fields

| JSON field | Column | Rule |
|---|---|---|
| `title` | `per_Title` | text, 50 max |
| `firstName` | `per_FirstName` | text, 50 max, non-empty |
| `middleName` | `per_MiddleName` | text, 50 max |
| `lastName` | `per_LastName` | text, 50 max, non-empty |
| `suffix` | `per_Suffix` | text, 50 max |
| `gender` | `per_Gender` | `0` unknown, `1` male, `2` female |
| `birthDay` | `per_BirthDay` | 0 to 31 |
| `birthMonth` | `per_BirthMonth` | 0 to 12 |
| `birthYear` | `per_BirthYear` | 1900 to the current year, or `null` |
| `email` | `per_Email` | valid email, 50 max |
| `workEmail` | `per_WorkEmail` | valid email, 50 max |
| `cellPhone` | `per_CellPhone` | text, 30 max |
| `homePhone` | `per_HomePhone` | text, 30 max |
| `workPhone` | `per_WorkPhone` | text, 30 max |
| `address1`, `address2` | `per_Address1`, `per_Address2` | text, 50 max |
| `city`, `state`, `zip`, `country` | `per_City`… | text, 50 max |
| `familyId` | `per_fam_ID` | existing family, or `0` for no family |
| `familyRoleId` | `per_fmr_ID` | `0` or existing option of list 2 (family role) |
| `classificationId` | `per_cls_ID` | `0` or existing option of list 1 (classification) |
| `membershipDate` | `per_MembershipDate` | `YYYY-MM-DD` or `null` |
| `friendDate` | `per_FriendDate` | `YYYY-MM-DD` or `null` |

Texts: leading and trailing spaces removed, HTML tags rejected. An
impossible birth day (February 31…) is rejected when day and month
are sent together.

The labels of lists 1 and 2 are set in ChurchCRM. The calling
application does its own mapping (for example status "member" →
classification `1`).

### `POST /family` and `PATCH /family/{id}`

Same rules as for persons. `externalId` and `name` required on
creation.

| JSON field | Column | Rule |
|---|---|---|
| `name` | `fam_Name` | text, 50 max, non-empty |
| `address1`, `address2` | `fam_Address1`, `fam_Address2` | text, 255 max |
| `city`, `state`, `zip`, `country` | `fam_City`… | text, 50 max |
| `homePhone` | `fam_HomePhone` | text, 30 max |
| `weddingDate` | `fam_WeddingDate` | `YYYY-MM-DD` or `null` |

### `PATCH /person/{id}/note/{noteId}`

Since 0.9.0. Replaces the text of a **public** note on a person's record,
whoever wrote it. The ChurchCRM API (`PUT /api/note/{id}`) only lets the
author of a note or an administrator edit it: a calling application using a
service account can therefore never correct, through the API, a note typed in
ChurchCRM itself. Here EditRecords is enough, as for other record changes.

JSON body: `{ "text": "<p>…</p>" }`. HTML, like the note routes of the
ChurchCRM API. **The previous text is lost**: ChurchCRM keeps no history of a
note, only the date and the author of the last edit.

- `404`: unknown or excluded person, note that does not exist, that belongs to
  another person, or that is private. Private notes are never returned by the
  API to a non-author either: the plugin does not open them.
- `422`: missing or empty `text`, unknown field.

Response `200`: `{ "success": true, "id": 123, "noteId": 45 }`. The note's
`DateLastEdited` / `EditedBy` are set, and so are the record's.

### `PATCH /person/{id}/properties`

Sets or removes the "Do not contact" properties set in ChurchCRM
(Admin → Email, `iDoNotEmailPropertyId` and `iDoNotSmsPropertyId`). The equivalent
ChurchCRM API (`/api/people/properties/…`) requires the "Menu
Options" permission; here EditRecords is enough.

JSON body: `{ "doNotEmail": true }`, `{ "doNotSms": false }` or both.
Boolean values only. Idempotent: setting a property already set or
removing an absent property changes nothing.

- `422`: unknown field, non-boolean value, empty body.
- `503`: the requested property is not set in ChurchCRM, or the configured
  id does not point to a person property.

Response `200`: `{ "success": true, "id": 123, "updated": ["doNotEmail"] }`.
The record's `DateLastEdited` / `EditedBy` are updated.

### `GET /lists/{id}`

Options of a ChurchCRM list, sorted by display order: `1`
classification (`per_cls_ID`), `2` family role (`per_fmr_ID`)… Used by
the external application to check its mappings.

```json
{ "success": true, "listId": 2, "count": 4, "items": [
  { "id": 1, "name": "Head of Household", "sequence": 1 }, { "id": 2, "name": "Spouse", "sequence": 2 } ] }
```

`404` if the list does not exist or is empty.

### `POST /events`, `PATCH /events/{id}`, `DELETE /events/{id}`

Calendar events (`events_event`). The ChurchCRM 7.8.0 API does not return
the ID of a created event and requires extra fields; these
routes do the minimum with the "Add Event" permission.

Fields: `title` (255, non-empty), `typeId` (existing type), `start` and `end`
(`YYYY-MM-DD HH:MM:SS`, end after start), `desc` (255), `text`, `active`
(boolean). Creation: the first four are required. Update:
only the fields sent. No HTML in `title`, `desc` and `text`.

- `POST` → `201 { "success": true, "id": 12 }`
- `PATCH` → `200 { "success": true, "id": 12 }`
- `DELETE` → `200 { "success": true, "id": 12, "deleted": true }`; `409` if
  persons are still checked in or a kiosk uses the event.
- `403` without "Add Event", `404` not found, `422` validation.

`/ping` reports `addEvent` since 0.7.1.

### `GET /events/{id}/attendance`

Attendance recorded on an event (`event_attend`), excluding the excluded group.
ChurchCRM's `GET /api/events/{id}/roster` only returns the members of the
groups linked to the event; this route returns all persons
checked in, for example by `POST /api/events/{id}/checkin` ("Add
Event" permission in ChurchCRM, Events module enabled).

```json
{ "success": true,
  "event": { "id": 7, "title": "Sunday service", "start": "2026-10-18 10:30:00", "end": "2026-10-18 12:00:00", "active": true },
  "count": 1, "items": [ { "personId": 12, "checkinDate": "2026-10-18 10:32:10", "checkoutDate": null } ] }
```

`404` if the event does not exist.

### `GET /person/{id}/custom` and `GET /family/{id}/custom`

Fields the account is allowed to see, except the external ID:

```json
{ "success": true, "id": 123, "fields": { "c4": { "name": "IBAN", "value": "FR76…" } } }
```

### `PATCH /person/{id}/custom` and `PATCH /family/{id}/custom`

JSON body: field codes → value, for example
`{ "c4": "FR76…", "c5": "John Smith" }`. `null` or `""` clears the field.

| ChurchCRM type | JSON value |
|---|---|
| 1 True / false | `true` or `false` |
| 2 Date | `"YYYY-MM-DD"` |
| 3, 4, 5 Text 50 / 100 / long | text, max length of the type, no HTML tag |
| 6 Year | 4-digit integer |
| 8 Number | integer |
| 10 Money | number, rounded to 2 decimals |
| 11 Phone | text, 30 max |
| 12 Drop-down list | integer, existing option of the field's list |
| 7 Season, 9 Person from a group | rejected in 0.3.0 |

- Unknown code or external ID field: `422`.
- Written with `INSERT … ON DUPLICATE KEY UPDATE` on `person_custom` /
  `family_custom`, like ChurchCRM's CSV import, then `DateLastEdited` /
  `EditedBy` updated on the record, in the same transaction.

Response `200`: `{ "success": true, "id": 123, "updated": ["c4", "c5"] }`.

## Errors

Body: `{ "success": false, "error": "…", "fields": { "email": "invalid format" } }`
(`fields` only when the error is about fields).

| Code | Case |
|---|---|
| `400` | Missing body, unreadable JSON, or array instead of an object |
| `401` | Invalid key (handled by ChurchCRM) |
| `302` | Missing key: ChurchCRM redirects to its login page. The client does not follow redirects and treats this case as an authentication failure |
| `403` | Missing permission, on the route or on a custom field |
| `404` | Person or family not found; `PUT /pledges`, `POST /pledges/delete`: no such pledge, or the key of a payment |
| `409` | The `/pledges` routes: the fiscal year does not start in January; `POST /pledges`, `PUT /pledges`: the donor already has a pledge for this fund and year; `PUT /pledges`, `POST /pledges/delete`: the key mixes payments, donors or fiscal years; `PUT /pledges`: pledge without donor; `POST /payments`: the `externalId` already exists with another content, with other capitals, or for a payment deleted in ChurchCRM since; `POST /payments` with a `deposit`: the deposit is closed, or the payment is on another deposit; `POST /deposits/payments`: the deposit is closed and something is to change, or a payment of `add` is on another deposit; `PUT /person/{id}/envelope`: number already held, or person envelope numbers turned off |
| `422` | Validation, unknown field, no field sent |
| `500` | Internal error (`"Internal error"`, details in the ChurchCRM log) |
| `501` | Envelope routes on a ChurchCRM before 7.9.2 |
| `503` | Plugin not configured (external ID field missing or duplicated); excluded group not found or duplicated, on a route that depends on it (`GET /excluded-persons` included); `POST /payments`, `POST /deposits/payments` and the `/pledges` writes: lock not obtained within 10 seconds |

An unknown JSON field gives `422`: a typo must not go through
silently.

## Sensitive data

- Responses and error messages never return a received value,
  only field names. Only exception: `GET …/custom`, which
  returns the values the account is allowed to read, `GET /persons/custom/{code}`, which
  returns one field for every person, `GET /companies`, which returns the name, address, email,
  envelope number, registration number and legal form of each company (Finance permission), `GET /church`,
  which returns the church's tax ID (Finance permission), `GET /payments`, which returns amounts, comments and
  check numbers (Finance permission), `GET /pledges`, which returns pledged and paid amounts and pledge keys
  (Finance permission), `POST /pledges`, `PUT /pledges` and `POST /pledges/delete`, which return the key of
  the pledge written (Finance permission), `GET /excluded-persons`, which returns the names of the
  excluded group (Finance permission), and `GET /envelopes`, which returns envelope numbers, a
  donor identifier (Finance permission). `POST /payments` never echoes what it received, except that
  the key of a check starts with its number.
- The plugin's logs only contain the route, the method and the
  exception type with its file and line. Never a value nor the message
  of an exception (an SQL error may quote a value).
- Sensitive values (IBAN…) go in the body, never in the URL:
  ChurchCRM logs the paths.

## Outside the plugin: existing ChurchCRM API

| Need | Route |
|---|---|
| Activate or deactivate a record | `POST /api/person/{id}/activate/{true\|false}`, same for `family` |
| Email / SMS contact opt-out | Since 0.7.1: the plugin's `PATCH /person/{id}/properties`. The ChurchCRM API `POST`/`DELETE /api/people/properties/person/{id}/{propertyId}` requires the "Menu Options" permission |
| Read a record | `GET /api/person/{id}`, `GET /api/family/{id}` |
| Delete | `DELETE /api/person/{id}`, `DELETE /api/family/{id}` |
| Read and add a note, photo | existing `note` and `photo` routes. `GET /api/person/{id}/notes` returns `enteredBy` for each note: the ChurchCRM user who wrote it |
| Edit a note | Since 0.9.0: the plugin's `PATCH /person/{id}/note/{noteId}`. The ChurchCRM API `PUT /api/note/{id}` only accepts the author of the note or an administrator |

Do not deactivate the person record linked to the service account: ChurchCRM
then blocks its API key.

## Upgrading the plugin

The ChurchCRM installer never overwrites an installed plugin: uninstall
the old version (Admin → Plugins), then install the new one from its URL
with its SHA-256. Uninstalling erases the plugin settings.

`POST /payments` keeps its payment links in a table of the plugin, `custom_routes_payment_link`,
created on the first `GET /payments` or `POST /payments` after the upgrade. The MySQL account of
ChurchCRM needs the `CREATE` privilege for that (it has it by default). Uninstalling the plugin
does not drop the table: the links outlive an uninstall and a reinstall. The same goes for the
deposit links, in `custom_routes_deposit_link`, created by the first `POST /payments` with a
`deposit`, `GET /deposits` or `POST /deposits/payments`.

Since 0.8.0, the plugin is called Custom Routes: id `custom-routes`, routes
under `/plugins/custom-routes`. The old id `people-sync` is a different
plugin for ChurchCRM: install `custom-routes`, enter its settings again,
change the base URL in the calling application, then uninstall
`people-sync`.

## Tests

Syntax: `php -l` with PHP 8.4 (version required by ChurchCRM 7.9.0), for
example with `docker run --rm -v "$PWD":/app -w /app php:8.4-cli php -l …`.

Finance routes (`/payments` read and create, `/funds`, `/excluded-persons`, `/persons/custom/{code}`): `scripts/test-finance-routes.sh`
calls them with `curl`, one scenario per criterion (including simultaneous requests and the lock), on a disposable ChurchCRM 7.9.0 or later instance
with fictional data (see the header of the script for the environment; `seed` creates the
accounts, fields and funds). The hook scenarios also need the test-only plugin of
`tests/hook-probe/` (never released) installed on that instance. It writes to the database: never run it on a real instance.

Deposits (`GET /deposits`, `POST /deposits/payments`, the `deposits` flag of `/ping`): `scripts/test-deposit-routes.sh`,
on a disposable ChurchCRM 7.9.0 or later (`seed` on a fresh database, then the scenarios), with the test-only plugin of
`tests/hook-probe/`. Same warning: it writes to the database.

Pledges (`GET`, `POST`, `PUT /pledges`, `POST /pledges/delete`): `scripts/test-pledge-routes.sh`, on a
disposable ChurchCRM 7.9.0 or later (`seed` on a fresh database, then the scenarios). Its hook scenarios
also need the test-only plugin of `tests/hook-probe/`. Same warning: it writes to the database.

Families (`GET /families`, the wedding date of `PATCH /family/{id}`): `scripts/test-family-routes.sh`,
on a disposable ChurchCRM 7.9.0 or later (`seed` on a fresh database, then the scenarios). Same
warning: it writes to the database.

Companies and church (`/companies`, `/church`): `scripts/test-company-routes.sh`, on a disposable ChurchCRM 7.9.0 or
later (`seed` on a fresh database, then the scenarios). Same warning: it writes to the database.

Envelope routes (`/envelopes`, `/person/{id}/envelope`, `personEnvelopes` of `/ping`):
`scripts/test-envelope-routes.sh`, on a disposable ChurchCRM 7.9.2 or later (`seed`, then the
scenarios), and its `old` mode on a 7.9.0 instance. Same warning: it writes to the database.

Behavior: HTTP calls on the instance, before any import of real
data, with test records deleted afterwards. One scenario per row
of the "Errors" and "Idempotent creation" tables, plus a
`POST` → `PATCH` → `GET` round trip per route.
