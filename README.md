# platform-operations

Manual Jenkins jobs for cluster operations. Each job calls the shared library.
These jobs do not build an application repository.

The `scripts` directory holds operator scripts. An operator runs them from a
workstation. Jenkins does not discover or run them. See
[Operator scripts](#operator-scripts).

## Job discovery

The root `Jenkinsfile` calls `discoverJobsPipeline()` from the shared library.
The existing `raulstechtips` organization folder discovers this repository.
Its `main` job creates and updates the operational jobs in a separate,
root-level `Jobs` folder:

```text
Jenkins home
+-- raulstechtips
|   +-- platform-operations
|       +-- main
+-- Jobs
    +-- Update Infisical Auth
    +-- Create Minio Bucket
    +-- Create Minio User
    +-- Rotate Minio Keys
    +-- Delete Minio User
    +-- Infisical Release Sync
    +-- Release
    +-- Renovate
```

Discovery reads filenames matching `pipelines/*.Jenkinsfile`. It does not
read or execute their Groovy contents. Use lowercase words separated by
hyphens, for example `update-infisical-auth.Jenkinsfile`. Files in nested
directories are not discovered.

The filename supplies the stable job ID, `Jobs/update-infisical-auth`.
The display name replaces hyphens with spaces and capitalizes each word:
`Update Infisical Auth`. No metadata file or display-name parameter is needed.

To add a job, add its Jenkinsfile and merge it to `main`. The normal GitHub
push build refreshes the job list. Only `main` can update the list; feature
branches, pull requests, and tags do not change generated jobs.
Each generated job loads its own Jenkinsfile from this repository's `main`
branch, using the repository's existing SCM credential.

Discovery does not start operational jobs or give them automatic build
triggers. It preserves the parameters, options, and triggers initialized by
each operational pipeline, so a pipeline that declares `triggers { cron(...) }`
keeps its schedule after a refresh. Run jobs manually from `Jobs`. Removing a file disables its job
and retains its history. Restoring the same filename re-enables the same
job. Renaming a file disables the old job and creates a new one.
Do not move or rename the discovery job: Job DSL tracks generated jobs
through that job.

## Update Infisical authentication

Entry point: `pipelines/update-infisical-auth.Jenkinsfile`.

The job updates only these existing Kubernetes resources:

| Input | Resource | Field |
| --- | --- | --- |
| `INFISICAL_CLIENT_ID` | Secret `infisical/universal-auth-credentials` | `data.clientId` |
| `INFISICAL_CLIENT_SECRET` | Secret `infisical/universal-auth-credentials` | `data.clientSecret` |
| `INFISICAL_URL` | InfisicalConnection `default/<INFISICAL_CONNECTION_NAME>` | `spec.address` |

All three inputs are optional. Supply at least one.
An empty or whitespace-only input leaves its field unchanged.
If all three inputs are empty, the job fails before it calls Kubernetes.
The client secret is a password parameter.
For the URL, supply the complete API address, for example
`https://infisical.dev.raulstechtips.dev/api`.

The library fixes the credentials namespace to `infisical`, the Secret name
to `universal-auth-credentials`, and the connection namespace to `default`.
`INFISICAL_CONNECTION_NAME` defaults to `infisical-prod`. Set it to another
existing connection, such as `infisical-dev`, when needed.
This parameter selects the target for a URL update; it does not rename a
connection or count as a replacement value when the other three inputs are empty.
The job does not create resources, change Git, search for other Infisical URLs,
or change an `InfisicalAuth` reference. The existing authentication resource
continues to use the same credentials Secret and connection.

### Prepare Jenkins

1. Merge the `jenkins-shared-library` changes, then this repository.
   The Jenkinsfile loads the library's `main` branch until its first release
   containing this job. When that release is available, replace `main`
   with its release tag.
2. Apply the Jenkins values in `cluster-config/apps/dev/jenkins.yaml` through
   the normal deployment process. The existing `deployNamespaces` list includes
   `redis`, `infisical`, and `default`. The chart binds the existing `admin`
   ClusterRole in each namespace. No custom Jenkins chart settings are needed.
   Before a URL update, check that this role includes `get` and `patch` for
   InfisicalConnections; the namespace binding does not add resource rules.
3. Open **Jenkins > raulstechtips > Scan Organization Now**. After the scan,
   open **platform-operations > main** and select **Build Now**.
   If `main` is not listed, run **Scan Multibranch Pipeline Now** first.
   The initial build is explicit because organization indexing does not
   automatically run newly discovered branches in this Jenkins setup.
4. If discovery stops with **script not yet approved for use**, open
   **Manage Jenkins > In-process Script Approval** as an administrator.
   Inspect and approve the Job DSL script that starts with `folder('Jobs')`
   and creates SCM pipelines from `jobDefinitions`. Run
   **raulstechtips > platform-operations > main > Build Now** again.
   The script is fixed; filenames and SCM settings are passed as data.
   Adding or removing pipeline files does not require another approval.
   A later library change to the DSL script requires its own approval.
5. Return to Jenkins home. Open **Jobs > Update Infisical Auth**.
   The generated job uses **Pipeline script from SCM**, branch `*/main`,
   and script path `pipelines/update-infisical-auth.Jenkinsfile`.
   It has no automatic build trigger. No controller restart is required.
6. On a newly created operational job, select **Build Now** once to register its
   Declarative Pipeline parameters. This first build fails because no input
   was supplied. It makes no Kubernetes change. Refresh the job page.

The deployer agent must have Bash, jq, and kubectl. The configured
`alpine/k8s:1.30.14` container supplies these tools.
The job uses its Kubernetes service account, not an Infisical login.

### Run the job

1. Open **Jenkins > Jobs > Update Infisical Auth > Build with Parameters**.
2. Check `INFISICAL_CONNECTION_NAME` if you will change the URL.
   Fill in only the replacement fields you want to change.
3. Select **Build**.
4. Open the build's **Console Output**. A successful build prints the names
   of the resources it patched, not their credential values.

Examples:

- Replace only the client secret: fill in `INFISICAL_CLIENT_SECRET`.
  Leave the other two inputs empty.
- Replace the client identity: fill in both client ID and client secret.
- Change the server address: fill in `INFISICAL_URL`.
- Update the development connection: set `INFISICAL_CONNECTION_NAME` to
  `infisical-dev` and fill in `INFISICAL_URL`.
- Replace all three: fill in all three inputs.

The job validates its inputs and submits server-side dry runs for every
requested patch before it writes anything. Kubernetes merge patches preserve
all omitted fields and unrelated data.

The two resource updates are not one transaction. If an actual update fails
after another update succeeded, the build fails. Check the reported resource
names, then rerun the required fields.

A successful build confirms that Kubernetes accepted the updates. It does not
prove that the replacement identity can authenticate with Infisical or read
every project. Check operator readiness and secret synchronization afterwards.

### Keep Git aligned

The operator is responsible for keeping Git configuration aligned with a URL
change. A later Argo sync can restore the URL declared in Git.
This job deliberately does not update Git.

Changing this connection does not update separate `hostAPI` values on other
resources. Those changes remain a separate operator action.

## Create Minio Bucket

Entry point: `pipelines/create-minio-bucket.Jenkinsfile`.

The job creates bucket `{NAME}-{ENVIRONMENT}` when it does not exist. It also
creates read-only and read-write policies and users for that bucket. It stores
one access key pair for each user in Infisical:

| Input or result | Value |
| --- | --- |
| `NAME` | Bucket base name |
| `ENVIRONMENT` | `dev`, `staging`, or `prod` |
| Bucket | `{NAME}-{ENVIRONMENT}` |
| Policy and user | `{NAME}-{ENVIRONMENT}-{level}` for `ro` and `rw` |
| Infisical project and environment | Project `k3s`, environment `{ENVIRONMENT}` |
| Infisical folder | `/minio/users/{NAME}/{level}` |
| Infisical keys | `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` |

The job does not change an existing bucket or its data. It does not remove a
bucket.

### Prepare Jenkins

The Jenkins credentials `jenkins-minio` and `jenkins-infisical` must exist.
On the first build, Jenkins registers the job parameters. That build has no
input and changes nothing. Refresh the job page after the build.

### Run the job

1. Open **Jenkins > Jobs > Create Minio Bucket > Build with Parameters**.
2. Enter `NAME` and select `ENVIRONMENT`.
3. Select **Build**.
4. Check the build's **Console Output** for the result.

## Create Minio User

Entry point: `pipelines/create-minio-user.Jenkinsfile`.

The job creates a policy and user for each selected access level. It stores
each user's access key pair in Infisical:

| Input or result | Value |
| --- | --- |
| `USER_NAME` | User base name |
| `ACCESS` | `RO`, `RW`, or `BOTH` |
| `BUCKETS` | Comma, space, or newline-separated bucket names |
| `ENVIRONMENT` | `dev`, `staging`, or `prod` |
| Policy and user | `{USER_NAME}-{ENVIRONMENT}-{level}` |
| Infisical project and environment | Project `k3s`, environment `{ENVIRONMENT}` |
| Infisical folder | `/minio/users/{USER_NAME}/{level}` |
| Infisical keys | `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` |

`BOTH` creates `ro` and `rw` users. The job does not create the buckets in
`BUCKETS` or remove any bucket.

### Prepare Jenkins

The Jenkins credentials `jenkins-minio` and `jenkins-infisical` must exist.
On the first build, Jenkins registers the job parameters. That build has no
input and changes nothing. Refresh the job page after the build.

### Run the job

1. Open **Jenkins > Jobs > Create Minio User > Build with Parameters**.
2. Enter the user name and bucket names. Select the access level and
   environment.
3. Select **Build**.
4. Check the build's **Console Output** for the result.

## Rotate Minio Keys

Entry point: `pipelines/rotate-minio-keys.Jenkinsfile`.

The job creates a new access key for each selected existing user, stores it
in Infisical, then removes the user's other access keys:

| Input or result | Value |
| --- | --- |
| `NAME` | User base name |
| `ENVIRONMENT` | `dev`, `staging`, or `prod` |
| `ACCESS` | `RO`, `RW`, or `BOTH` |
| User | `{NAME}-{ENVIRONMENT}-{level}` |
| Infisical project and environment | Project `k3s`, environment `{ENVIRONMENT}` |
| Infisical folder | `/minio/users/{NAME}/{level}` |
| Infisical keys | `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` |

Consumers fail to access MinIO after rotation until they reload the new secret.
The job does not change buckets, policies, or users.

### Prepare Jenkins

The Jenkins credentials `jenkins-minio` and `jenkins-infisical` must exist.
On the first build, Jenkins registers the job parameters. That build has no
input and changes nothing. Refresh the job page after the build.

### Run the job

1. Open **Jenkins > Jobs > Rotate Minio Keys > Build with Parameters**.
2. Enter the user name. Select the environment and access level.
3. Select **Build**.
4. Make each consumer reload its secret. Check the build's **Console Output**
   for the result.

## Delete Minio User

Entry point: `pipelines/delete-minio-user.Jenkinsfile`.

The job removes the selected users, their policies, and their Infisical
folders:

| Input or result | Value |
| --- | --- |
| `NAME` | User base name |
| `ENVIRONMENT` | `dev`, `staging`, or `prod` |
| `ACCESS` | `RO`, `RW`, or `BOTH` |
| `CONFIRM_NAME` | Must equal `NAME` |
| Policy and user | `{NAME}-{ENVIRONMENT}-{level}` |
| Infisical project and environment | Project `k3s`, environment `{ENVIRONMENT}` |
| Infisical folder | `/minio/users/{NAME}/{level}` |

The job never removes a bucket. It logs: `Bucket is not removed by this job.`

### Prepare Jenkins

The Jenkins credentials `jenkins-minio` and `jenkins-infisical` must exist.
On the first build, Jenkins registers the job parameters. That build has no
input and changes nothing. Refresh the job page after the build.

### Run the job

1. Open **Jenkins > Jobs > Delete Minio User > Build with Parameters**.
2. Enter the user name in both `NAME` and `CONFIRM_NAME`. Select the
   environment and access level.
3. Select **Build**.
4. Check the build's **Console Output** for the result.

## Infisical Release Sync

Entry point: `pipelines/infisical-release-sync.Jenkinsfile`.

The job runs daily at 06:00 UTC. Each run creates at most one branch in
`raulstechtips/secrets-manager`. It selects the next upstream Infisical platform
tag after the newest `release/vX.Y.Z` branch. If no newer tag exists, the job
stops without downloading history. Otherwise, it:

1. Cuts `release/<tag>` from the upstream tag.
2. Cherry-picks the commits of the previous release branch after that branch's
   tag. Commits that upstream already has are dropped. The commits keep their
   author; the committer is `infisical-release-jenkins[bot]`.
3. Pushes the branch. The push starts the build of that branch. The job does
   not wait for the build.

| Input | Value |
| --- | --- |
| `MODE` | `auto`: scheduled default. `next`: run manually to catch up one release at a time. |

The Jenkinsfile sets the `MODE` default and the timer:

```groovy
infisicalReleaseSyncPipeline(
    mode: 'auto',
    schedule: 'TZ=UTC\n0 6 * * *'
)
```

After a change to the Jenkinsfile, run the job once with `MODE=next` so Jenkins
registers the new default and timer. This run can create the next release.
Manual runs do not change the schedule.

The job stops, and pushes nothing for that tag, when the previous release
branch has a merge commit after its tag, or when a cherry-pick does not apply.
The log lists the conflicting files. Create that release branch by hand; the
next run continues from it. The job never changes a branch that exists.

### Prepare Jenkins

The Jenkins credential `github-app` must exist, and the GitHub App must have
Contents and Workflows write access to `raulstechtips/secrets-manager`. The
first branch, `release/v0.162.21`, must exist before the first run.
On the first build, Jenkins registers the job parameters. That build fails
with `MODE must be 'next' or 'auto'` and changes nothing. Refresh the job page
after the build.

### Run the job

1. Open **Jenkins > Jobs > Infisical Release Sync > Build with Parameters**.
2. Select `MODE=next`.
3. Select **Build**.
4. Check the build's **Console Output** and description for the new branch.

## Release

Entry point: `pipelines/release.Jenkinsfile`.

The job releases one repository. It is the only way to start a release: a
repository `main` job refuses `RELEASE_VERSION` when `Jobs/release` did not
start the build. The job:

1. Reads the highest `X.Y.Z` tag of the repository (`0.0.0` when there is no
   release) and increases the selected part by 1. `Major` and `Minor` set the
   lower parts to 0.
2. Starts `raulstechtips/<repository>/main` with `RELEASE_VERSION` and
   `RELEASE_NOTES`, and waits for it. That build releases `CHANGELOG.md`, builds
   and publishes the release artifacts, pushes the `release: X.Y.Z` commit and
   the tag, and runs the Argo release step. The job takes the result of that
   build: a failed SecObserve gate makes both builds unstable, not failed.

| Input | Value |
| --- | --- |
| `REPOSITORY` | Drop-down list of the repositories whose `main` job has the `RELEASE_VERSION` parameter. The list is read each time the page opens. |
| `BUMP` | `Major`, `Minor` or `Patch` (default). |
| `RELEASE_NOTES` | Optional markdown. It goes under the `## [X.Y.Z] - date` heading in `CHANGELOG.md`, above the released `### Added`, `### Changed` and `### Fixed` sections. Use `###` or lower headings; `#` and `##` headings fail the release. |

The `[Unreleased]` section of the repository must have entries. A repository
without `CHANGELOG.md` gets one.

### Prepare Jenkins

The controller needs the `uno-choice` (Active Choices) plugin, which the
`jenkins` image installs. The Jenkins credential `github-app` must exist.

1. Run the job one time. This first build registers the parameters and
   releases nothing.
2. Open **Manage Jenkins > In-process Script Approval** and approve the
   `REPOSITORY` script. Until then, the drop-down list shows only an approval
   message. A change to the script in the shared library needs a new approval.
3. A repository appears in the list after one build of its `main` job with a
   shared library that has `RELEASE_NOTES`. Without that build, the job cannot
   pass the notes.

### Run the job

1. Open **Jenkins > Jobs > Release > Build with Parameters**.
2. Select `REPOSITORY` and `BUMP`. Optionally write `RELEASE_NOTES`.
3. Select **Build**.
4. The build name shows the repository and the version. Open the started
   repository build for the release details.

When the repository build fails before its `Release` stage, no tag or
changelog commit is pushed. Run the job again with the same `BUMP`: it
calculates the same version and overwrites the artifacts that the failed build
published.

## Renovate

Entry point: `pipelines/renovate.Jenkinsfile`.

The job runs [Renovate](https://docs.renovatebot.com/) every hour. Renovate compares the
versions in a repository with the newest releases, and opens or updates PRs. It never merges.
It works only on a repository that has the Renovate GitHub App installed **and** a
`renovate.json` on `main`:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>raulstechtips/platform-operations//renovate/default"]
}
```

`renovate/default.json` has the rules for all repositories. A change on `main` applies to
all of them in the next run:

- One PR has all updates that are not major. Each major update has its own PR.
- Branches are `renovate/<text>`. When `main` changes, the next run makes the branch again
  from `main`. It does not do this after a person pushes a commit to the branch.
- A third-party release waits 3 days. If a registry gives no release date, there is no wait.
  Our own releases do not wait.
- For our own charts, only `X.Y.Z` releases count. The pipelines write our own image tags, so
  Renovate ignores them.
- `alpine/k8s` stays below `1.38`, because the clusters run Kubernetes `1.37`. After you upgrade
  the clusters to a new minor version, raise `allowedVersions` in this rule.
- A `Jenkinsfile` with a library release tag gets library updates. One with `@main` does not.
- Each PR adds a `Dependency updates` block to `CHANGELOG.md`.

Put a rule for one repository in its own `renovate.json`. For example, this rule skips one
bad version:

```json
"packageRules": [
  {
    "matchPackageNames": ["oauth2-proxy"],
    "allowedVersions": "!/^8\\.5\\.1$/"
  }
]
```

If you close the PR for the updates that are not major, the next run opens it again. If you
close a PR for a major update, Renovate does not propose that major version again.

### Prepare Jenkins

1. Create a GitHub App for Renovate without a webhook. Give it read and write access to
   Contents, Pull requests, Issues, Commit statuses, Checks and Workflows, and read access to
   Administration, Dependabot alerts and Members (organization). Do not use the app of
   `raulstechtips-jenkins[bot]`: Jenkins does not build its commits.
2. Install the app only on the repositories that Renovate can change.
3. Convert the private key, because Jenkins reads only PKCS#8:
   `openssl pkcs8 -topk8 -inform PEM -outform PEM -nocrypt -in app.pem -out app-pkcs8.pem`.
4. Store `GITHUB_APP_ID` and `GITHUB_APP_PRIVATE_KEY` in Infisical, environment `prod`, path
   `/jenkins/renovate`. `cluster-config` makes the Jenkins credential `renovate-github-app`
   from them.
5. Run the job once. The first build is a dry run and registers the parameter and the timer.

### Run the job

1. Open **Jenkins > Jobs > Renovate > Build with Parameters**.
2. Select `DRY_RUN` to only log the planned branches and PRs.
3. Select **Build**. A manual run does not change the timer.

## Operator scripts

The scripts use the operator's own Infisical login. Infisical access decides
who can run them.

### CNPG database backup and copy

| Script | Purpose |
| --- | --- |
| `scripts/cnpg/backup.sh` | Dump one database of a CNPG cluster to the S3 bucket `database-backups-prod`. |
| `scripts/cnpg/copy.sh` | Restore a backup into an existing database of a CNPG cluster. The database name and the owner can be different from the source. |

The scripts need:

- Bash 4 or later, `kubectl`, `mc` (MinIO client), `infisical`, `jq`, `curl`,
  `shasum` and `base64` on the workstation.
- An Infisical login (`infisical login`) with read access to project `k3s`:
  - environment `prod`, path `/minio/users/database-backups/rw` (S3 keys);
  - environment `dev` or `prod`, path `/admin/kubernetes`, key
    `KUBECONFIG_ADMIN` (admin kubeconfig of the cluster that you select).

All Postgres commands run inside the CNPG primary as the `postgres` user.
The scripts do not use a database password.

#### S3 keys

Before the first prompt, the scripts read `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY` from Infisical. This order lets you stop Infisical
itself at a later prompt, for example when you move the Infisical database.

- If Infisical does not respond, the scripts ask for the two keys. The
  terminal does not show what you type.
- If Infisical responds but the read fails (for example, an expired login),
  the scripts stop. Run `infisical login`, then run the script again.

The keys go only into the environment of the `mc` command. They are not
written to a file or put on a command line.

#### Kubeconfig

Normally the scripts do not use `~/.kube/config` or a local kube context. At
the cluster prompt you type `dev` or `prod`. The script then reads
`KUBECONFIG_ADMIN` from Infisical, environment `dev` or `prod`, path
`/admin/kubernetes`, and uses its context `default`. This works also when
Keycloak is down and the OIDC contexts do not work.

- The kubeconfig is read at the cluster prompt, before the later prompts. You
  can stop Infisical after that prompt.
- If the read fails, or the cluster does not answer with that kubeconfig, the
  script stops. Run `infisical login`, then run the script again.
- If Infisical does not respond, for example when you restore the Infisical
  database, the script shows a `WARNING` and a list of your local kube
  contexts. Type the number or name of a context. There is no default. The
  `source.context` field of a backup then holds the context name. An OIDC
  context does not work while Keycloak is down; use a context with an admin
  certificate.

The kubeconfig stays in a shell variable. Each `kubectl` command gets it
through a pipe (`--kubeconfig <(...)`). It is not written to a file.

#### Backup layout

Each backup is one folder in `database-backups-prod`. The name is
`<cluster>-<database>-<UTC time>`, for example
`pg-prod-keycloak-20261203T003052Z`:

```text
database-backups-prod/
+-- pg-prod-keycloak-20261203T003052Z/
    +-- pg-prod-keycloak-20261203T003052Z.dump   pg_dump custom format
    +-- pg-prod-keycloak-20261203T003052Z.json   metadata
```

The JSON file holds the source cluster (`dev` or `prod`, in the field
`source.context`), namespace, CNPG cluster, database and
Postgres version, the SHA-256 and size of the dump, the row count of each
table, and the warnings. Cluster and database names can contain hyphens, so
the scripts read these values from the JSON file, not from the folder name.

#### Back up a database

1. Run `scripts/cnpg/backup.sh`.
2. Answer the prompts:

   | Prompt | Value |
   | --- | --- |
   | Source cluster (dev or prod) | `dev` or `prod`. There is no default. When Infisical does not respond: a local context number or name. |
   | Namespace | Namespace of the CNPG cluster, for example `prod` |
   | CNPG cluster | Cluster name, for example `pg-prod` |
   | Database | Database to dump, for example `keycloak` |

3. The script prints the backup name. Keep it for `copy.sh`.

The application can keep running. The row counts and the dump read the same
Postgres snapshot, so they agree.

The script prints a `WARNING` and continues when the source has grants to
other roles, default privileges, or database settings. `copy.sh` does not
restore these. The warnings are also stored in the JSON file.

#### Copy a backup into a database

Before you start:

- The target database must exist. The script does not create or drop
  databases; CNPG owns them. A new cluster has the `initdb` database, `app`
  by default.
- Stop every application that uses the target database, for example
  `kubectl scale deploy/<name> -n <namespace> --replicas=0`. The script stops
  when the target database has open connections.

1. Run `scripts/cnpg/copy.sh`.
2. Answer the prompts:

   | Prompt | Value |
   | --- | --- |
   | Backup folder name | Name printed by `backup.sh` |
   | Target cluster (dev or prod) | `dev` or `prod`. There is no default. When Infisical does not respond: a local context number or name. |
   | Namespace | Namespace of the target CNPG cluster |
   | CNPG cluster | Target cluster name |
   | Database | Target database. Default `app`. |
   | Secret that holds the owner user name | Default `<cluster>-app`, the Secret that CNPG creates |
   | User name key in that Secret | Default `username` |

3. Read the summary, then type `y` to continue.

The script then does these steps:

1. It downloads the dump and checks its SHA-256. On a mismatch it stops and
   changes nothing.
2. It drops every non-system schema in the target database and creates
   `public` again, as Postgres creates it.
3. It restores the dump. The owner role from the Secret owns every restored
   object.
4. It compares the row count of every table with the JSON file. On a
   difference it stops with an error.

CNPG adds the function `public.user_search(text)` to a database for PgBouncer
poolers. The target keeps its own copy, owned by `postgres`. The copy from the
dump is not kept.

If the restore fails, run `copy.sh` again. It resets the target database
first. After a successful copy, start the application again.

The restore runs as the owner role, so an extension that only a superuser can
create fails the restore.

## Local verification

For the operator scripts, run from this repository:

```text
shellcheck -x scripts/cnpg/*.sh
```

From `jenkins-shared-library`, run:

```text
./gradlew test
```

The unit tests check discovery gating, filename mapping, job-generation
settings, authentication input validation, fixed targets, connection selection,
and selective command generation. They do not access a cluster.

From `jenkins`, run:

```text
helm lint charts -f ../cluster-config/apps/dev/jenkins.yaml
helm unittest charts
```
