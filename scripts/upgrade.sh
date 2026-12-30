#!/usr/bin/env bash
# Bring existing databases up to date: apply pending migrations to the shared
# objects and then to every tenant, core layer first and then any extension
# layers, in the order given. Safe to run repeatedly; this is the deploy step.
#
#   scripts/upgrade.sh [--database DB]... [--layer NAME=DIR]...
#
# DB is a database name or a connection string (see scripts/_db.sh), so one
# deploy can cover tenants spread over several databases and servers. The
# databases are upgraded one after another; the first failure stops the run,
# names that database and the ones not upgraded, and exits non-zero. With no
# --database, the database comes from LEDGER_DB or the PG* variables.
#
# Only the listed databases are upgraded: the script cannot know about others.
# It warns if the database from LEDGER_DB or the PG* variables holds tenants
# and is not in the list.
#
# A tenant with migration history but no schema (for example one dropped after
# move_tenant.sh) is skipped with a warning.
#
# A tenant created before an extension layer existed receives that layer's
# migrations here. Connection settings come from PGHOST, PGPORT, PGUSER,
# PGDATABASE, PGPASSWORD.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_layers.sh"
source "$(dirname "${BASH_SOURCE[0]}")/_db.sh"

databases=(); rest=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --database)
      [[ $# -ge 2 && -n "$2" ]] || { echo "error: --database needs a name or connection string" >&2; exit 2; }
      databases+=("$2"); shift 2 ;;
    *) rest+=("$1"); shift ;;
  esac
done
parse_layers "${rest[@]+"${rest[@]}"}"

upgrade_one() {
  local tenants t present
  tenants="$(ledger_psql -X -q -At -F ' ' -v ON_ERROR_STOP=1 -c "
    SELECT h.target, n.nspname IS NOT NULL
    FROM ledger_migrations.history h
    LEFT JOIN pg_namespace n ON n.nspname = h.target
    WHERE h.layer = 'core' AND h.target <> 'shared'
    GROUP BY 1, 2 ORDER BY 1" 2>/dev/null)" \
    || { echo "error: no migration history found; provision a tenant first" >&2; return 1; }
  # "set -e" has no effect inside a function called with ||, so check each step
  migrate_target shared || return
  while read -r t present; do
    [[ -n "$t" ]] || continue
    if [[ "$present" != t ]]; then
      echo "warning: skipped $t: it has migration history but no schema here" >&2
      continue
    fi
    migrate_target "$t" </dev/null || return
  done <<<"$tenants"
}

# The database without any password in a connection string, for printing
label_of() {
  sed -E 's#(://[^:/@]+):[^@]*@#\1:***@#; s#password=[^ ]*#password=***#' <<<"$1"
}

# Identifies a database however it was reached (name, socket or host). Prints
# nothing if it cannot be reached or holds no tenant.
tenant_database_id() {
  ledger_psql -X -q -At -v ON_ERROR_STOP=1 -c "
    SELECT pg_postmaster_start_time() || ' ' || current_database()
    FROM ledger_migrations.history h
    JOIN pg_namespace n ON n.nspname = h.target
    LIMIT 1" 2>/dev/null || true
}

warn_if_default_unlisted() {
  local default db
  default="$(tenant_database_id)"
  [[ -n "$default" ]] || return 0
  for db in "${databases[@]}"; do
    [[ "$(LEDGER_DB="$db" tenant_database_id)" != "$default" ]] || return 0
  done
  echo "warning: the database from LEDGER_DB or the PG* variables holds tenants but is not listed with --database, so it is not upgraded" >&2
}

if [[ ${#databases[@]} -eq 0 ]]; then
  upgrade_one
else
  warn_if_default_unlisted
  for i in "${!databases[@]}"; do
    export LEDGER_DB="${databases[$i]}"
    label="$(label_of "$LEDGER_DB")"
    echo "== $label"
    if ! upgrade_one; then
      echo "error: upgrade stopped at $label" >&2
      for db in "${databases[@]:$((i + 1))}"; do
        echo "error: not upgraded: $(label_of "$db")" >&2
      done
      exit 1
    fi
  done
fi
