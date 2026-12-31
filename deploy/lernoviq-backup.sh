#!/usr/bin/env bash
# Nightly backup of the self-hosted Supabase in /opt/supabase (ADR-047). Runs as root on the VPS from
# /etc/cron.d/lernoviq-backup. Installing, restoring and monitoring: docs/RUNBOOKS.md.
# Each run saves the database, the uploaded files and the Supabase settings as one encrypted snapshot.
set -euo pipefail
umask 077

dir=/var/backups/lernoviq
export RESTIC_REPOSITORY=$dir/restic RESTIC_PASSWORD_FILE=/root/.lernoviq-backup-key

exec 9> /run/lernoviq-backup.lock
flock -n 9 || { echo "A backup is already running." >&2; exit 1; }

# Database before files: a file uploaded in between is then a harmless extra, never a missing one.
# Roles are separate because pg_dump leaves them out and a new Supabase does not create all of them.
trap 'rm -f "$dir/roles.sql" "$dir/postgres.dump"' EXIT
docker exec supabase-db pg_dumpall -U supabase_admin --globals-only > "$dir/roles.sql"
docker exec supabase-db pg_dump -U supabase_admin -d postgres -Fc > "$dir/postgres.dump"
docker exec -i supabase-db pg_restore --list < "$dir/postgres.dump" > /dev/null

# restic and not a plain copy: uploads keep their content type in extended attributes, and unchanged
# course files are stored once however many nights are kept.
restic unlock --quiet # clears the lock of a killed run; flock above rules out a live one
# The raw Postgres folder is unusable when copied live, and the dump already holds its content.
restic backup --exclude /opt/supabase/volumes/db/data \
  "$dir/roles.sql" "$dir/postgres.dump" /opt/supabase /var/lib/docker/volumes/supabase_db-config/_data

# 30 days is what docs/RETENTION.md and the public privacy page state.
restic forget --quiet --group-by '' --keep-within 30d --prune
restic check --quiet --read-data-subset=5%

# Read by .github/workflows/backup-check.yml, which logs in as the deploy user.
(umask 022; mkdir -p /var/lib/lernoviq-backup; date -u +%FT%TZ > /var/lib/lernoviq-backup/last-success)
