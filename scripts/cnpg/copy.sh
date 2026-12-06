#!/usr/bin/env bash
#
# Restore a backup made by backup.sh into a database of a CNPG cluster.
#
# The target database must already exist; CNPG owns its creation. The script
# replaces everything in it with the backup. One role, read from a Kubernetes
# Secret, owns every restored object, so the database name and the owner can
# differ from the source.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'EOF'
Usage: copy.sh

Restore a backup from the S3 bucket database-backups-prod into an existing
database of a CNPG cluster. The script asks for the backup folder name, then
the target cluster (dev or prod), namespace, CNPG cluster, database and owner
Secret. It reads the admin kubeconfig of that cluster from Infisical.

Everything in the target database is replaced. Stop the application that uses
the target database before you continue.
EOF
}

case "${1-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) printf 'unknown argument: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
esac

require_tools kubectl mc infisical jq curl shasum base64

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The target keeps its own CNPG auth function. The reset parks it in this
# schema; after the restore it replaces the copy from the dump, which the owner
# role owns and poolers therefore cannot use. A failed run leaves it parked,
# and the next run finds it there.
KEEP_SCHEMA="copy_sh_keep"

load_s3_credentials

step "Backup"
ask BACKUP "Backup folder name"
check_name BACKUP "$BACKUP"
PREFIX="$S3_ALIAS/$S3_BUCKET/$BACKUP"
s3 cat "$PREFIX/$BACKUP.json" >"$WORK/meta.json" 2>/dev/null \
  || die "no backup named $BACKUP in $S3_BUCKET"
jq -e '.dump.sha256 and .tables and .source.serverVersionNum' "$WORK/meta.json" >/dev/null \
  || die "$BACKUP.json is not a backup.sh metadata file"

DUMP_FILE=$(jq -r '.dump.file' "$WORK/meta.json")
EXPECTED_SHA=$(jq -r '.dump.sha256' "$WORK/meta.json")
SOURCE_VERSION=$(jq -r '.source.serverVersionNum' "$WORK/meta.json")
info "source         $(jq -r '.source | "\(.context) \(.namespace)/\(.cluster) database \(.database)"' "$WORK/meta.json")"
info "created        $(jq -r '.created' "$WORK/meta.json")"
info "tables         $(jq -r '.tables | length' "$WORK/meta.json")"
jq -r '.warnings[]' "$WORK/meta.json" | while IFS= read -r line; do warn "$line is not restored"; done

step "Target"
select_cluster "Target cluster"
ask NAMESPACE "Namespace"
ask CLUSTER "CNPG cluster"
ask DATABASE "Database" "app"
ask OWNER_SECRET "Secret that holds the owner user name" "$CLUSTER-app"
ask USERNAME_KEY "User name key in that Secret" "username"
for n in NAMESPACE CLUSTER DATABASE OWNER_SECRET USERNAME_KEY; do check_name "$n" "${!n}"; done

find_primary
OWNER=$(kube get secret "$OWNER_SECRET" -o go-template="{{index .data \"$USERNAME_KEY\"}}" 2>/dev/null | base64 -d) \
  || die "cannot read key '$USERNAME_KEY' of Secret '$OWNER_SECRET'"
[ -n "$OWNER" ] || die "key '$USERNAME_KEY' of Secret '$OWNER_SECRET' is empty"
check_name OWNER "$OWNER"

database_exists "$DATABASE" || die "database '$DATABASE' does not exist; CNPG must create it first"
[ "$(psql_q postgres "SELECT count(*) FROM pg_roles WHERE rolname = '$OWNER';")" = "1" ] \
  || die "role '$OWNER' does not exist in cluster '$CLUSTER'"

TARGET_VERSION=$(psql_q postgres "SHOW server_version_num;")
[ "$((TARGET_VERSION / 10000))" -ge "$((SOURCE_VERSION / 10000))" ] \
  || die "target Postgres $TARGET_VERSION is older than the source major version ($SOURCE_VERSION)"

# Restoring into a database that still has clients attached leaves a mixture of
# old and new state that is difficult to diagnose later.
# Only client sessions count: autovacuum also appears here after a large
# restore, and it gives way to the reset.
conns=$(psql_q postgres "SELECT count(*) FROM pg_stat_activity WHERE datname = '$DATABASE' AND backend_type = 'client backend' AND pid <> pg_backend_pid();")
[ "$conns" = "0" ] || die "$conns open connection(s) to '$DATABASE'; scale the application down first"

info "environment    $KUBE_ENV"
info "cluster        $NAMESPACE/$CLUSTER  (primary $PRIMARY)"
info "database       $DATABASE  (owner $OWNER)"
info "connections    0"

step "Downloading $DUMP_FILE"
s3 cp "$PREFIX/$DUMP_FILE" "$WORK/$DUMP_FILE" >/dev/null || die "download failed"
ACTUAL_SHA=$(shasum -a 256 "$WORK/$DUMP_FILE" | cut -d' ' -f1)
[ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] \
  || die "checksum mismatch: expected $EXPECTED_SHA, got $ACTUAL_SHA. Nothing was changed."
info "sha256         ok"

confirm "This replaces everything in $KUBE_ENV $NAMESPACE/$CLUSTER database $DATABASE with backup $BACKUP. Continue?"

step "Resetting $DATABASE"

# Every non-system schema is dropped rather than a fixed list: an application
# can use more than public (Infisical also has pgboss), and anything left behind
# collides with the restore. public is created again as Postgres creates it.
# Tables are dropped one per transaction first: one DROP SCHEMA ... CASCADE
# over thousands of objects runs out of lock slots (max_locks_per_transaction).
psql_script "$DATABASE" <<SQL
DO \$\$
BEGIN
  IF to_regnamespace('$KEEP_SCHEMA') IS NULL THEN
    CREATE SCHEMA $KEEP_SCHEMA;
    IF to_regprocedure('public.$CNPG_AUTH_FUNCTION') IS NOT NULL THEN
      ALTER FUNCTION public.$CNPG_AUTH_FUNCTION SET SCHEMA $KEEP_SCHEMA;
    END IF;
  END IF;
END
\$\$;
SELECT format('DROP TABLE IF EXISTS %I.%I CASCADE', n.nspname, c.relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT LIKE 'pg\_%'
  AND n.nspname NOT IN ('information_schema', '$KEEP_SCHEMA')
\gexec
BEGIN;
DO \$\$
DECLARE s text;
BEGIN
  FOR s IN SELECT nspname FROM pg_namespace
           WHERE nspname NOT LIKE 'pg\_%' AND nspname NOT IN ('information_schema', '$KEEP_SCHEMA')
  LOOP EXECUTE format('DROP SCHEMA %I CASCADE', s); END LOOP;
  CREATE SCHEMA public AUTHORIZATION pg_database_owner;
  GRANT USAGE ON SCHEMA public TO PUBLIC;
END
\$\$;
COMMIT;
SQL

schemas=$(psql_q "$DATABASE" "SELECT string_agg(nspname, ',') FROM pg_namespace WHERE nspname NOT LIKE 'pg\_%' AND nspname NOT IN ('information_schema', '$KEEP_SCHEMA');")
rels=$(psql_q "$DATABASE" "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname NOT LIKE 'pg\_%' AND n.nspname NOT IN ('information_schema', '$KEEP_SCHEMA');")
info "schemas        $schemas"
info "relations      $rels"
[ "$schemas" = "public" ] || die "expected only 'public' after reset, found '$schemas'"
[ "$rels" = "0" ]         || die "expected 0 relations after reset, found $rels"

step "Restoring into $DATABASE"

# --role issues SET ROLE so restored objects belong to the owner even though
# the connection is made as postgres.
kube exec -i "$PRIMARY" -c postgres -- \
  pg_restore -U postgres -d "$DATABASE" --no-owner --no-privileges --role="$OWNER" \
    --exit-on-error \
  <"$WORK/$DUMP_FILE" \
  || die "pg_restore failed; run copy.sh again, it resets the database first"
info "restore        ok"

psql_script "$DATABASE" <<SQL
BEGIN;
DROP FUNCTION IF EXISTS public.$CNPG_AUTH_FUNCTION;
DO \$\$
BEGIN
  IF to_regprocedure('$KEEP_SCHEMA.$CNPG_AUTH_FUNCTION') IS NOT NULL THEN
    ALTER FUNCTION $KEEP_SCHEMA.$CNPG_AUTH_FUNCTION SET SCHEMA public;
  END IF;
END
\$\$;
DROP SCHEMA $KEEP_SCHEMA;
COMMIT;
SQL
info "auth function  $(psql_q "$DATABASE" "SELECT coalesce((SELECT 'kept, owner ' || pg_get_userbyid(proowner) FROM pg_proc WHERE oid = to_regprocedure('public.$CNPG_AUTH_FUNCTION')), 'none in target')")"

step "Verifying"
psql_q "$DATABASE" "$COUNTS_SQL" >"$WORK/target.tsv"
jq -r '.tables | to_entries | sort_by(.key)[] | "\(.key)\t\(.value)"' "$WORK/meta.json" >"$WORK/source.tsv"
LC_ALL=C sort -o "$WORK/target.tsv" "$WORK/target.tsv"
LC_ALL=C sort -o "$WORK/source.tsv" "$WORK/source.tsv"

if ! diff -u --label backup --label "$DATABASE" "$WORK/source.tsv" "$WORK/target.tsv" >"$WORK/diff.txt"; then
  sed 's/^/    /' "$WORK/diff.txt" >&2
  die "table row counts differ from the backup"
fi
info "tables         $(grep -c . "$WORK/target.tsv") match the backup"

step "Complete"
info "$KUBE_ENV $NAMESPACE/$CLUSTER database $DATABASE now holds backup $BACKUP"
info "start the application again"
