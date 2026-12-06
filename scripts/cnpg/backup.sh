#!/usr/bin/env bash
#
# Dump one database of a CNPG cluster to the S3 backup bucket.
#
# The dump goes to <bucket>/<name>/<name>.dump and its metadata to
# <bucket>/<name>/<name>.json, where <name> is <cluster>-<database>-<UTC time>.
# copy.sh restores a dump by that name.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
Usage: backup.sh

Dump one database of a CNPG cluster to the S3 bucket database-backups-prod.
The script asks for the cluster (dev or prod), namespace, CNPG cluster and
database. It reads the admin kubeconfig of that cluster from Infisical.
The application can keep running: the dump and the row counts come from one
consistent snapshot.
EOF
}

case "${1-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) printf 'unknown argument: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
esac

require_tools kubectl mc infisical jq curl shasum mkfifo

WORK=$(mktemp -d)
cleanup() {
  if [ -n "${SNAP_PID-}" ] && kill -0 "$SNAP_PID" 2>/dev/null; then kill "$SNAP_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

load_s3_credentials

step "Source"
select_cluster "Source cluster"
ask NAMESPACE "Namespace"
ask CLUSTER "CNPG cluster"
ask DATABASE "Database"
for n in NAMESPACE CLUSTER DATABASE; do check_name "$n" "${!n}"; done

find_primary
database_exists "$DATABASE" || die "database '$DATABASE' does not exist in cluster '$CLUSTER'"

NAME="$CLUSTER-$DATABASE-$(date -u +%Y%m%dT%H%M%SZ)"
PREFIX="$S3_ALIAS/$S3_BUCKET/$NAME"
s3 ls "$PREFIX/" 2>/dev/null | grep -q . && die "backup $NAME already exists"

info "environment    $KUBE_ENV"
info "cluster        $NAMESPACE/$CLUSTER  (primary $PRIMARY)"
info "database       $DATABASE"
info "backup         $S3_BUCKET/$NAME/"

step "Reading row counts"

# This session holds an exported snapshot open. The row counts and pg_dump
# both read that snapshot, so the counts describe exactly what the dump holds,
# even while the application writes.
coproc SNAP { kube exec -i "$PRIMARY" -c postgres -- psql -U postgres -d "$DATABASE" -X -q -A -t -v ON_ERROR_STOP=1; }

snap_query() {
  printf '%s\n' "$1" "SELECT '__END__';" >&"${SNAP[1]}"
  local line
  while IFS= read -r -t 600 line <&"${SNAP[0]}"; do
    [ "$line" = "__END__" ] && return 0
    printf '%s\n' "$line"
  done
  die "the snapshot session stopped answering"
}

printf '%s\n' "BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;" >&"${SNAP[1]}"
SNAPSHOT=$(snap_query "SELECT pg_export_snapshot();")
[ -n "$SNAPSHOT" ] || die "could not export a snapshot"

snap_query "$COUNTS_SQL" >"$WORK/counts.tsv"
SERVER_VERSION_NUM=$(snap_query "SHOW server_version_num;")

# A restore keeps the data, but not these settings: copy.sh makes one role own
# every object and does not restore grants. They are reported, not blocked.
snap_query "SELECT format('%s privileges on %s objects of type %s', grantee, count(*), kind) FROM (
    SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS grantee,
           CASE c.relkind WHEN 'S' THEN 'sequence' WHEN 'v' THEN 'view' WHEN 'm' THEN 'view' ELSE 'table' END AS kind
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, aclexplode(c.relacl) a
    WHERE n.nspname NOT LIKE 'pg\_%' AND n.nspname <> 'information_schema' AND a.grantee <> c.relowner
    UNION ALL
    SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END, 'schema'
    FROM pg_namespace n, aclexplode(n.nspacl) a
    WHERE n.nspname NOT LIKE 'pg\_%' AND n.nspname <> 'information_schema' AND a.grantee <> n.nspowner
      AND NOT (n.nspname = 'public' AND a.grantee = 0 AND a.privilege_type = 'USAGE')
    UNION ALL
    SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END, 'function'
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace, aclexplode(p.proacl) a
    WHERE n.nspname NOT LIKE 'pg\_%' AND n.nspname <> 'information_schema' AND a.grantee <> p.proowner
      AND p.oid <> to_regprocedure('public.$CNPG_AUTH_FUNCTION')
  ) g GROUP BY grantee, kind
  UNION ALL
  SELECT 'default privileges defined by role ' || pg_get_userbyid(defaclrole) FROM pg_default_acl
  UNION ALL
  SELECT 'database setting ' || array_to_string(s.setconfig, ', ')
  FROM pg_db_role_setting s JOIN pg_database d ON d.oid = s.setdatabase
  WHERE d.datname = current_database();" >"$WORK/warnings.txt"

info "tables         $(grep -c . "$WORK/counts.tsv" || true)"
info "postgres       $SERVER_VERSION_NUM"
while IFS= read -r line; do warn "$line is not restored by copy.sh"; done <"$WORK/warnings.txt"

step "Dumping $DATABASE to $S3_BUCKET/$NAME/$NAME.dump"

mkfifo "$WORK/dump.fifo"
shasum -a 256 <"$WORK/dump.fifo" >"$WORK/dump.sha256" &
SHA_PID=$!

# kubectl exec must not allocate a TTY here; it would corrupt the binary stream.
kube exec "$PRIMARY" -c postgres -- pg_dump -U postgres -d "$DATABASE" -Fc --snapshot="$SNAPSHOT" \
  | tee "$WORK/dump.fifo" \
  | s3 pipe "$PREFIX/$NAME.dump" >/dev/null \
  || die "the dump failed; remove $S3_BUCKET/$NAME/ before you try again"
wait "$SHA_PID"

printf 'COMMIT;\n' >&"${SNAP[1]}"
snap_in=${SNAP[1]}
exec {snap_in}>&-
wait "$SNAP_PID" || true

SHA256=$(cut -d' ' -f1 "$WORK/dump.sha256")
BYTES=$(s3 stat --json "$PREFIX/$NAME.dump" | jq -r '.size')
[ "${BYTES:-0}" -gt 0 ] || die "the uploaded dump is empty"
info "size           $BYTES bytes"
info "sha256         $SHA256"

jq -n \
  --arg name "$NAME" \
  --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg context "$KUBE_ENV" --arg namespace "$NAMESPACE" \
  --arg cluster "$CLUSTER" --arg database "$DATABASE" \
  --argjson serverVersionNum "$SERVER_VERSION_NUM" \
  --arg sha256 "$SHA256" --argjson bytes "$BYTES" \
  --rawfile counts "$WORK/counts.tsv" \
  --rawfile warnings "$WORK/warnings.txt" \
  '{
    name: $name,
    created: $created,
    source: {context: $context, namespace: $namespace, cluster: $cluster, database: $database,
             serverVersionNum: $serverVersionNum},
    dump: {file: ($name + ".dump"), format: "pg_dump custom", sha256: $sha256, bytes: $bytes},
    tables: ($counts | split("\n") | map(select(length > 0) | split("\t") | {(.[0]): (.[1] | tonumber)}) | add // {}),
    warnings: ($warnings | split("\n") | map(select(length > 0)))
  }' | s3 pipe "$PREFIX/$NAME.json" >/dev/null

step "Complete"
info "backup         $NAME"
info "restore with   copy.sh, backup folder name $NAME"
