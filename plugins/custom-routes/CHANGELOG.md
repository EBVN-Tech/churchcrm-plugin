# Changelog

## [0.16.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.15.0...custom-routes-v0.16.0) (2027-01-01)


### Features

* **custom-routes:** create, update and delete pledges [KL-408] ([#50](https://github.com/EBVN-Tech/churchcrm-plugin/issues/50)) ([c221b17](https://github.com/EBVN-Tech/churchcrm-plugin/commit/c221b17b13b36b26de7c683d74d121027e536927))
* **custom-routes:** file existing payments in a deposit [KL-443] ([#53](https://github.com/EBVN-Tech/churchcrm-plugin/issues/53)) ([1f98703](https://github.com/EBVN-Tech/churchcrm-plugin/commit/1f987034507f109c36cb20bcf9e3f4c9b99befc2))
* **custom-routes:** file payments in a deposit [KL-441] ([#52](https://github.com/EBVN-Tech/churchcrm-plugin/issues/52)) ([ac17df8](https://github.com/EBVN-Tech/churchcrm-plugin/commit/ac17df875335b69a940dc1630d330b5c98c3a7d6))
* **custom-routes:** read a year of pledges and payments [KL-406] ([#48](https://github.com/EBVN-Tech/churchcrm-plugin/issues/48)) ([dc4d6cd](https://github.com/EBVN-Tech/churchcrm-plugin/commit/dc4d6cdb13eaac5030a909b4c0aeac7563ffa524))
* **custom-routes:** return the wedding date of families [KL-437] ([#51](https://github.com/EBVN-Tech/churchcrm-plugin/issues/51)) ([0675211](https://github.com/EBVN-Tech/churchcrm-plugin/commit/0675211a046b67fdf536062c7729370801af266e))

## [0.15.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.14.0...custom-routes-v0.15.0) (2026-12-30)


### ⚠ BREAKING CHANGES

* **custom-routes:** GET /companies returns persons instead of families, so id is a person id. memberCount and the four family company settings are removed.

### Features

* **custom-routes:** read companies from person records [KL-316] ([#45](https://github.com/EBVN-Tech/churchcrm-plugin/issues/45)) ([1c59688](https://github.com/EBVN-Tech/churchcrm-plugin/commit/1c5968850dedaa88409fa7c61f1cd98ebfb79fec)), refs [#44](https://github.com/EBVN-Tech/churchcrm-plugin/issues/44)

## [0.14.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.13.0...custom-routes-v0.14.0) (2026-12-30)


### Features

* **custom-routes:** list companies by GET /companies [KL-301] ([#42](https://github.com/EBVN-Tech/churchcrm-plugin/issues/42)) ([cab44e3](https://github.com/EBVN-Tech/churchcrm-plugin/commit/cab44e3032d19a33f145b3162d757156ad012483))

## [0.13.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.12.0...custom-routes-v0.13.0) (2026-12-29)


### Features

* **custom-routes:** credit a payment to a person [KL-293] ([#39](https://github.com/EBVN-Tech/churchcrm-plugin/issues/39)) ([ce5f6c8](https://github.com/EBVN-Tech/churchcrm-plugin/commit/ce5f6c841501738c42c8404bb2960e4b488976f6))


### Bug Fixes

* **custom-routes:** retry a payment cancelled by a conflict [KL-298] ([#41](https://github.com/EBVN-Tech/churchcrm-plugin/issues/41)) ([2a85f09](https://github.com/EBVN-Tech/churchcrm-plugin/commit/2a85f09e0d4627a1107f701ab4cfe0ec4a9489e7))

## [0.12.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.11.0...custom-routes-v0.12.0) (2026-12-29)


### Features

* **custom-routes:** read and write a person's envelope number [KL-286] ([#38](https://github.com/EBVN-Tech/churchcrm-plugin/issues/38)) ([34f8042](https://github.com/EBVN-Tech/churchcrm-plugin/commit/34f8042d3ea8ef1dcb20b64d701e325f006a0a3c))
* **custom-routes:** record the check number of a payment [KL-215] ([#34](https://github.com/EBVN-Tech/churchcrm-plugin/issues/34)) ([a4056c5](https://github.com/EBVN-Tech/churchcrm-plugin/commit/a4056c5cf73f5e3dc5d1f8d967dd2153766d5314))

## [0.11.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.10.0...custom-routes-v0.11.0) (2026-12-22)


### ⚠ BREAKING CHANGES

* **custom-routes:** create payments on ChurchCRM 7.9.0 with its generated key [KL-193] ([#30](https://github.com/EBVN-Tech/churchcrm-plugin/issues/30))

### Features

* **custom-routes:** create payments on ChurchCRM 7.9.0 with its generated key [KL-193] ([#30](https://github.com/EBVN-Tech/churchcrm-plugin/issues/30)) ([9d50bde](https://github.com/EBVN-Tech/churchcrm-plugin/commit/9d50bdef34fa3bcf2be4521302318fb855e3048e))

## [0.10.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.9.0...custom-routes-v0.10.0) (2026-12-20)


### Features

* **custom-routes:** create a payment once [KL-67] ([#24](https://github.com/EBVN-Tech/churchcrm-plugin/issues/24)) ([186b18b](https://github.com/EBVN-Tech/churchcrm-plugin/commit/186b18bb988b438f9641bb8df98e3014525273eb))
* **custom-routes:** create a payment over several funds with lines [KL-152] ([#25](https://github.com/EBVN-Tech/churchcrm-plugin/issues/25)) ([a410633](https://github.com/EBVN-Tech/churchcrm-plugin/commit/a410633939d0be924a2e04f7a0ec486b6d93da9e))
* **custom-routes:** read payments, funds and donor field [KL-40] ([#22](https://github.com/EBVN-Tech/churchcrm-plugin/issues/22)) ([841cb3c](https://github.com/EBVN-Tech/churchcrm-plugin/commit/841cb3cdab1628ffc561fc2bec9a1083715b438a))


### Bug Fixes

* **custom-routes:** stop reading and writing the family email ([#26](https://github.com/EBVN-Tech/churchcrm-plugin/issues/26)) ([27e9110](https://github.com/EBVN-Tech/churchcrm-plugin/commit/27e9110ab89ba9d0a5652214dc47b2af35a458bf))

## [0.9.0](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.8.2...custom-routes-v0.9.0) (2026-10-30)


### Features

* **custom-routes:** modifier le texte d'une note, quel qu'en soit l'auteur ([#16](https://github.com/EBVN-Tech/churchcrm-plugin/issues/16)) ([c7877c0](https://github.com/EBVN-Tech/churchcrm-plugin/commit/c7877c0fed332a21fff3b59bea81d7b100a93d0b))

## [0.8.2](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.8.1...custom-routes-v0.8.2) (2026-10-28)


### Bug Fixes

* **custom-routes:** report the version from plugin.json ([#10](https://github.com/EBVN-Tech/churchcrm-plugin/issues/10)) ([4a9e91a](https://github.com/EBVN-Tech/churchcrm-plugin/commit/4a9e91ade365e2f5283aae3ec173d339e42a791a))

## [0.8.1](https://github.com/EBVN-Tech/churchcrm-plugin/compare/custom-routes-v0.8.0...custom-routes-v0.8.1) (2026-10-27)


### Bug Fixes

* **custom-routes:** set the plugin author ([#7](https://github.com/EBVN-Tech/churchcrm-plugin/issues/7)) ([56f082b](https://github.com/EBVN-Tech/churchcrm-plugin/commit/56f082b67da522a2e47f29f1b6ef544d1c1c1e7f))
