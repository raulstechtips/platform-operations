# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- [DEVSECOPS-31](https://raulstechtips.atlassian.net/browse/DEVSECOPS-31)
  - Add `renovate/default.json`, the Renovate rules that all repositories share.
  - Add the `Jobs/renovate` job (`pipelines/renovate.Jenkinsfile`). It runs every hour and opens dependency update PRs in the repositories that have the Renovate GitHub App and a `renovate.json`.

- Add the `Jobs/release` job (`pipelines/release.Jenkinsfile`). It releases one repository: a drop-down list of the repositories that can release, `Major`, `Minor` or `Patch` radio buttons that bump the highest release tag, and optional markdown notes for the release section of `CHANGELOG.md`. It starts the repository `main` job with the calculated version and waits for it. Releases can no longer start from the repository jobs ([DEVSECOPS-238](https://raulstechtips.atlassian.net/browse/DEVSECOPS-238)).
- Add the operator scripts `scripts/cnpg/backup.sh` and `scripts/cnpg/copy.sh`. `backup.sh` dumps one database of a CNPG cluster to the S3 bucket `database-backups-dev`, as `<cluster>-<database>-<UTC time>/` with a `.dump` file and a `.json` file (SHA-256, Postgres version, row count of each table, warnings). `copy.sh` restores a backup into an existing database, also with another database name and owner, keeps the target's CNPG `user_search` function, and compares every table count with the backup. The scripts read the S3 keys from Infisical before the first prompt, or ask for them in a hidden prompt when Infisical does not respond, and run Postgres commands in the CNPG primary through `kubectl exec` ([DEVSECOPS-212](https://raulstechtips.atlassian.net/browse/DEVSECOPS-212))

### Changed

- [DEVSECOPS-31](https://raulstechtips.atlassian.net/browse/DEVSECOPS-31)
  - Keep `alpine/k8s` below `1.38` in the shared Renovate rules, because the clusters run Kubernetes `1.37`. Raise the limit after each cluster upgrade.
  - Remove the fixed Helm version from the shared Renovate rules. It did not follow the Helm version in `tools.yaml` of `jenkins-shared-library`.

- [DEVSECOPS-220](https://raulstechtips.atlassian.net/browse/DEVSECOPS-220)
  - Run Infisical release sync daily at 06:00 UTC in `auto` mode. Each run creates at most one release branch. Manual `next` runs remain available.

- Point the CNPG scripts `backup.sh` and `copy.sh` at production: S3 endpoint `s3-api.prod.raulstechtips.dev`, bucket `database-backups-prod`, and the production Infisical `infisical.prod.raulstechtips.dev`, environment `prod` ([DEVSECOPS-229](https://raulstechtips.atlassian.net/browse/DEVSECOPS-229)).
- The CNPG scripts `backup.sh` and `copy.sh` no longer use local kube contexts. The cluster prompt takes `dev` or `prod`, and the script reads the admin kubeconfig `KUBECONFIG_ADMIN` from Infisical, environment `dev` or `prod`, path `/admin/kubernetes`. The kubeconfig goes to `kubectl` through a pipe and is not written to a file, so the scripts work also when Keycloak (OIDC login) is down. The `source.context` field of a new backup holds `dev` or `prod` ([DEVSECOPS-233](https://raulstechtips.atlassian.net/browse/DEVSECOPS-233)).
- When Infisical does not respond, the CNPG scripts `backup.sh` and `copy.sh` fall back to a local kube context: they show a warning and the list of local contexts, with no default. If Infisical responds but the kubeconfig read fails, the scripts still stop ([DEVSECOPS-233](https://raulstechtips.atlassian.net/browse/DEVSECOPS-233)).

### Fixed

[Unreleased]: https://github.com/raulstechtips/platform-operations/commits/main
