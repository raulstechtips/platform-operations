# shellcheck shell=bash
#
# Shared functions for backup.sh and copy.sh. Source this file; do not run it.
#
# The scripts run as the operator: the Infisical CLI uses the operator's own
# login, and kubectl uses the admin kubeconfig that Infisical holds for the
# selected cluster. Postgres commands run inside the CNPG primary as the
# postgres user, so no database password is needed.

if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  printf 'These scripts need Bash 4 or later; this is Bash %s. On macOS, install bash with Homebrew.\n' "$BASH_VERSION" >&2
  exit 1
fi

# The production Infisical holds the MinIO keys of the backup bucket.
INFISICAL_API_URL="https://infisical.prod.raulstechtips.dev/api"
INFISICAL_PROJECT_ID="a86484a5-93d4-4443-a85f-105e822d5973"
INFISICAL_ENV="prod"
INFISICAL_PATH="/minio/users/database-backups/rw"

# Each Infisical environment holds the admin kubeconfig of its own cluster:
# dev -> the dev cluster, prod -> the prod cluster.
KUBECONFIG_PATH="/admin/kubernetes"
KUBECONFIG_KEY="KUBECONFIG_ADMIN"
KUBECONFIG_CONTEXT="default"

S3_ENDPOINT="https://s3-api.prod.raulstechtips.dev"
S3_BUCKET="database-backups-prod"
S3_ALIAS="dbbackups"

# CNPG adds this function to every database it manages. PgBouncer poolers use it
# for authentication, and it works only while postgres owns it.
# shellcheck disable=SC2034  # used by backup.sh and copy.sh
CNPG_AUTH_FUNCTION="user_search(text)"

if [ -t 2 ]; then BOLD=$'\033[1m'; RED=$'\033[31m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
else BOLD=""; RED=""; YELLOW=""; RESET=""; fi

step() { printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET" >&2; }
info() { printf '    %s\n' "$*" >&2; }
warn() { printf '%sWARNING: %s%s\n' "$YELLOW" "$*" "$RESET" >&2; }
die()  { printf '\n%sFAILED: %s%s\n' "$RED" "$*" "$RESET" >&2; exit 1; }

require_tools() {
  local tool missing=()
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  [ "${#missing[@]}" -eq 0 ] || die "missing tools: ${missing[*]}"
}

# Locals start with _ask_ so they never hide the caller's variable that printf -v sets.
ask() {
  local _ask_var=$1 _ask_label=$2 _ask_default=${3-} _ask_reply
  if [ -n "$_ask_default" ]; then printf '%s [%s]: ' "$_ask_label" "$_ask_default" >&2
  else printf '%s: ' "$_ask_label" >&2; fi
  IFS= read -r _ask_reply || die "no input for: $_ask_label"
  _ask_reply=${_ask_reply:-$_ask_default}
  [ -n "$_ask_reply" ] || die "$_ask_label is required"
  printf -v "$_ask_var" '%s' "$_ask_reply"
}

ask_secret() {
  local _ask_var=$1 _ask_label=$2 _ask_reply
  printf '%s (hidden): ' "$_ask_label" >&2
  IFS= read -rs _ask_reply || die "no input for: $_ask_label"
  printf '\n' >&2
  [ -n "$_ask_reply" ] || die "$_ask_label is required"
  printf -v "$_ask_var" '%s' "$_ask_reply"
}

# Names go into SQL strings and kubectl arguments, so only plain names pass.
check_name() {
  [[ "$2" =~ ^[A-Za-z0-9_.-]+$ ]] || die "$1 '$2' may contain only letters, digits, '.', '_' and '-'"
}

confirm() {
  local reply
  printf '\n%s [y/N] ' "$1" >&2
  IFS= read -r reply || reply=""
  case "$reply" in [yY]*) ;; *) die "aborted by the operator" ;; esac
}

# No default: the cluster is never chosen by accident. The kubeconfig is read
# at this prompt, so Infisical can stop at a later prompt. It stays in a shell
# variable and reaches kubectl through a pipe; it is never written to a file.
# Infisical not reachable -> pick a local kube context. Any other Infisical
# error stops, the same as for the S3 keys.
select_cluster() {
  if ! curl -fsS -o /dev/null --max-time 10 "$INFISICAL_API_URL/status" 2>/dev/null; then
    warn "Infisical is not reachable at $INFISICAL_API_URL. Select a local kube context."
    select_local_context "$1"
    return 0
  fi
  KUBE_SOURCE=infisical
  ask KUBE_ENV "$1 (dev or prod)"
  case "$KUBE_ENV" in dev|prod) ;; *) die "unknown cluster '$KUBE_ENV'; use dev or prod" ;; esac
  KUBE_CONFIG=$(infisical secrets get "$KUBECONFIG_KEY" --plain --silent \
                  --domain "$INFISICAL_API_URL" --projectId "$INFISICAL_PROJECT_ID" \
                  --env "$KUBE_ENV" --path "$KUBECONFIG_PATH") \
    || die "reading $KUBECONFIG_KEY from Infisical $KUBE_ENV $KUBECONFIG_PATH failed. Run 'infisical login' and check your access."
  [ -n "$KUBE_CONFIG" ] || die "$KUBECONFIG_KEY in Infisical $KUBE_ENV $KUBECONFIG_PATH is empty"
  kubectl_env get namespace kube-system -o name >/dev/null \
    || die "cannot reach the $KUBE_ENV cluster with the kubeconfig from Infisical"
  info "kubeconfig     Infisical $KUBE_ENV $KUBECONFIG_PATH"
}

# The operator's own kubeconfig. No default: the current context is never used
# by accident. An OIDC context does not work while Keycloak is down.
select_local_context() {
  local reply i
  local -a contexts
  KUBE_SOURCE=local
  mapfile -t contexts < <(kubectl config get-contexts -o name)
  [ "${#contexts[@]}" -gt 0 ] || die "kubectl has no local contexts"
  printf '%s:\n' "$1" >&2
  for i in "${!contexts[@]}"; do printf '  %d) %s\n' "$((i + 1))" "${contexts[$i]}" >&2; done
  ask reply "Context number or name"
  if [[ "$reply" =~ ^[0-9]+$ ]] && [ "$reply" -ge 1 ] && [ "$reply" -le "${#contexts[@]}" ]; then
    reply=${contexts[$((reply - 1))]}
  fi
  for i in "${contexts[@]}"; do
    if [ "$i" = "$reply" ]; then
      KUBE_ENV=$reply
      kubectl_env get namespace kube-system -o name >/dev/null \
        || die "cannot reach the cluster of local context $KUBE_ENV"
      info "kubeconfig     local context $KUBE_ENV"
      return 0
    fi
  done
  die "unknown context: $reply"
}

# Read the bucket keys before any other prompt. During an Infisical migration
# the operator stops Infisical at a later prompt; the keys are already loaded.
# Infisical not reachable -> hidden prompt. Any other Infisical error stops.
load_s3_credentials() {
  local out
  step "S3 credentials"
  if curl -fsS -o /dev/null --max-time 10 "$INFISICAL_API_URL/status" 2>/dev/null; then
    out=$(infisical secrets get AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY --plain --silent \
            --domain "$INFISICAL_API_URL" --projectId "$INFISICAL_PROJECT_ID" \
            --env "$INFISICAL_ENV" --path "$INFISICAL_PATH") \
      || die "Infisical is reachable, but reading $INFISICAL_PATH failed. Run 'infisical login' and check your access."
    S3_ACCESS_KEY=${out%%$'\n'*}
    S3_SECRET_KEY=${out#*$'\n'}
    S3_SECRET_KEY=${S3_SECRET_KEY%%$'\n'*}
    info "source         Infisical $INFISICAL_ENV $INFISICAL_PATH"
  else
    warn "Infisical is not reachable at $INFISICAL_API_URL. Enter the keys of $S3_BUCKET."
    ask_secret S3_ACCESS_KEY "AWS_ACCESS_KEY_ID"
    ask_secret S3_SECRET_KEY "AWS_SECRET_ACCESS_KEY"
    info "source         operator input"
  fi
  [ -n "$S3_ACCESS_KEY" ] && [ -n "$S3_SECRET_KEY" ] || die "the S3 keys are empty"
  s3 ls "$S3_ALIAS/$S3_BUCKET" >/dev/null || die "cannot list bucket $S3_BUCKET with these keys"
  info "bucket         $S3_BUCKET  (access ok)"
}

# mc with the bucket keys in its environment only: no argv, no config file.
# mc does not URL-decode these keys, so they go in as they are.
s3() {
  MC_HOST_dbbackups="https://$S3_ACCESS_KEY:$S3_SECRET_KEY@${S3_ENDPOINT#https://}" \
    mc --quiet --no-color "$@"
}

kubectl_env() {
  if [ "$KUBE_SOURCE" = local ]; then kubectl --context "$KUBE_ENV" "$@"
  else kubectl --kubeconfig <(printf '%s\n' "$KUBE_CONFIG") --context "$KUBECONFIG_CONTEXT" "$@"; fi
}
kube() { kubectl_env -n "$NAMESPACE" "$@"; }

find_primary() {
  PRIMARY=$(kube get cluster "$CLUSTER" -o jsonpath='{.status.currentPrimary}') \
    || die "cannot read cluster '$CLUSTER' in $KUBE_ENV/$NAMESPACE"
  [ -n "$PRIMARY" ] || die "cluster '$CLUSTER' in $KUBE_ENV/$NAMESPACE has no current primary"
}

psql_q() {
  kube exec "$PRIMARY" -c postgres -- psql -U postgres -d "$1" -X -q -A -t -v ON_ERROR_STOP=1 -c "$2"
}

psql_script() {
  kube exec -i "$PRIMARY" -c postgres -- env PGOPTIONS='-c client_min_messages=warning' \
    psql -U postgres -d "$1" -X -q -A -t -v ON_ERROR_STOP=1 -f -
}

database_exists() {
  [ "$(psql_q postgres "SELECT count(*) FROM pg_database WHERE datname = '$1';")" = "1" ]
}

# One line per table: <schema>.<table><TAB><row count>, sorted.
# shellcheck disable=SC2034  # used by backup.sh and copy.sh
COUNTS_SQL="SELECT format('%I.%I', n.nspname, c.relname) || E'\t' ||
  (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM ONLY %I.%I', n.nspname, c.relname), false, true, '')))[1]::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT LIKE 'pg\_%' AND n.nspname <> 'information_schema'
ORDER BY 1;"
