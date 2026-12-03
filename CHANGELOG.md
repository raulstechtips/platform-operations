# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Add the operator scripts `scripts/cnpg/backup.sh` and `scripts/cnpg/copy.sh`. `backup.sh` dumps one database of a CNPG cluster to the S3 bucket `database-backups-dev`, as `<cluster>-<database>-<UTC time>/` with a `.dump` file and a `.json` file (SHA-256, Postgres version, row count of each table, warnings). `copy.sh` restores a backup into an existing database, also with another database name and owner, keeps the target's CNPG `user_search` function, and compares every table count with the backup. The scripts read the S3 keys from Infisical before the first prompt, or ask for them in a hidden prompt when Infisical does not respond, and run Postgres commands in the CNPG primary through `kubectl exec` ([DEVSECOPS-212](https://raulstechtips.atlassian.net/browse/DEVSECOPS-212))

### Changed
- Updated Infisical URL to Production Instance ([DEVSECOPS-225](https://raulstechtips.atlassian.net/browse/DEVSECOPS-225)).

### Fixed

[Unreleased]: https://github.com/raulstechtips/platform-operations/commits/main
