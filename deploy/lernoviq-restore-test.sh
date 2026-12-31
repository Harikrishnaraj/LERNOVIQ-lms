#!/usr/bin/env bash
# Takes a backup, restores it into a throwaway Postgres container and compares the result with the live
# system, which is only read. Run as root on the VPS after a Supabase upgrade or a change to
# lernoviq-backup. It follows the same steps as "Restoring everything" in docs/RUNBOOKS.md.
set -euo pipefail
umask 077

/usr/local/sbin/lernoviq-backup

export RESTIC_REPOSITORY=/var/backups/lernoviq/restic RESTIC_PASSWORD_FILE=/root/.lernoviq-backup-key
name=lernoviq-restore-test
work=$(mktemp -d "/var/backups/lernoviq/$name.XXXXXX")
compose=(docker compose --progress quiet -p "$name" -f "$work/opt/supabase/docker-compose.yml" -f "$work/override.yml")
trap '"${compose[@]}" down -v >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

restic restore latest --quiet --target "$work"

# No network, so restored cron jobs and webhooks cannot reach anything. The data volume is replaced so
# that this container can never open the live Postgres folder.
cat > "$work/override.yml" <<YAML
services:
  db:
    container_name: $name
    network_mode: none
    restart: "no"
    mem_limit: 1g
    volumes: [{ type: volume, target: /var/lib/postgresql/data }]
YAML
"${compose[@]}" up -d --wait db

dump=$work/var/backups/lernoviq
docker exec "$name" psql -Xq -U supabase_admin -d template1 -c 'drop database postgres with (force)'
docker exec -i -e PGOPTIONS='-c client_min_messages=error' "$name" \
  psql -Xq -U supabase_admin -d template1 < "$dump/roles.sql" 2>&1 | grep -v 'already exists' || true
docker exec -i "$name" pg_restore -U supabase_admin -d template1 --create --exit-on-error < "$dump/postgres.dump"

# One line per table (row count and checksum of all rows) and per sequence (last value).
rows() {
  docker exec -i -e PGOPTIONS='-c default_transaction_read_only=on' "$1" \
    psql -XqAt -U supabase_admin -d postgres -v ON_ERROR_STOP=1 <<'SQL'
select format('%I.%I', schemaname, tablename), (xpath('//n/text()', x))[1], (xpath('//h/text()', x))[1]
from pg_tables, query_to_xml(format(
  'select count(*) n, md5(string_agg(md5(t::text), '''' order by md5(t::text))) h from %I.%I t',
  schemaname, tablename), true, true, '') x
where schemaname not in ('pg_catalog', 'information_schema')
union all
select format('%I.%I', schemaname, sequencename), last_value::text::xml, null from pg_sequences
order by 1;
SQL
}
# Every table, function, policy, trigger, grant and database setting; then every role. Each dump
# contains a random \restrict key, which is left out. Brackets are ignored because Postgres prints a
# restored "((a and b) and c)" as "(a and b and c)".
schema() {
  docker exec "$1" pg_dump -U supabase_admin -d postgres --schema-only --create |
    grep -vE '^\\(un)?restrict ' | tr -d '()'
}
roles() { docker exec "$1" pg_dumpall -U supabase_admin --globals-only | grep -vE '^\\(un)?restrict '; }

failed=0
for part in rows schema roles; do
  "$part" supabase-db > "$work/$part.live"
  "$part" "$name" > "$work/$part.restored"
  if diff "$work/$part.live" "$work/$part.restored" > "$work/$part.diff"; then
    echo "OK: $part identical ($(wc -l < "$work/$part.live") lines)"
  else
    # Role lines hold password hashes, so those are never printed.
    if [ "$part" != roles ]; then head -40 "$work/$part.diff"; fi
    echo "DIFFERENT: $part (< live, > restored)" && failed=1
  fi
done

files=opt/supabase/volumes/storage
rsync -aXnci --delete "/$files/" "$work/$files/" > "$work/files.diff"
if [ -s "$work/files.diff" ]; then
  cat "$work/files.diff" && echo "DIFFERENT: uploaded files" && failed=1
else
  echo "OK: uploaded files identical ($(find "$work/$files" -type f | wc -l) files)"
fi
exit "$failed"
