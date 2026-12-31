# Operational Runbooks

## Backup and recovery (T-249, F-948, SECURITY.md §24, ADR-048)

### What is backed up

Production runs on the self-hosted Supabase in `/opt/supabase` on the VPS (ADR-047). Every night at 21:00 UTC
(02:30 in India) cron runs `deploy/lernoviq-backup.sh` as root. It saves one encrypted
[restic](https://restic.net) snapshot of:

- the whole database and its roles;
- every uploaded file, with the content type stored beside it;
- the Supabase settings: `.env`, the compose files and the Vault key.

| Question | Answer |
| --- | --- |
| Where? | `/var/backups/lernoviq/restic` on the VPS, readable by root only |
| How long? | 30 days. Hostinger's copies of the server keep them up to two weeks longer (`docs/RETENTION.md` §5) |
| Encryption key? | `/root/.lernoviq-backup-key` on the VPS. Without it no snapshot can be opened |
| Off the server? | **Gap:** only Hostinger's own weekly copy of the whole server (it keeps the two newest), so losing the server can cost up to a week of data |
| Restore tested? | 2026-12-31: tables, schema, roles and files identical to the live system |

The LMS itself needs no backup: every deploy sends its image and settings from GitHub.

### Commands (as root on the VPS)

```bash
lernoviq-backup                      # back up now, for example before a bulk change
journalctl -t lernoviq-backup -n 20  # what the last nightly runs did
lernoviq-restore-test                # back up, restore into a throwaway container, compare with the live system
```

Run `lernoviq-restore-test` after every Supabase upgrade, at a quiet time: it only reads the live system, but
rows that people change while it runs are reported as different.

To use restic directly, first tell it where the snapshots are:

```bash
export RESTIC_REPOSITORY=/var/backups/lernoviq/restic RESTIC_PASSWORD_FILE=/root/.lernoviq-backup-key
restic snapshots
```

### When Backup check is red

`.github/workflows/backup-check.yml` reads the time of the last complete backup every day and fails once it is
26 hours old. Find the cause with `journalctl` (above), run `lernoviq-backup`, then re-run the check. GitHub
pauses scheduled workflows in a public repository after 60 days without activity; switch it back on in the
Actions tab.

### Getting back one deleted item

Unpack a snapshot from before the deletion beside the live system and take what you need. Replace `latest` with
an ID from `restic snapshots`:

```bash
restic restore latest --target /root/restore
# The rows of one table, as text:
docker exec -i supabase-db pg_restore --data-only --schema=public --table=courses -f - \
  < /root/restore/var/backups/lernoviq/postgres.dump
# Uploaded files: copy them with cp -a, which keeps the content type
ls /root/restore/opt/supabase/volumes/storage/stub/stub
rm -r /root/restore # when finished: it holds personal data
```

### Restoring everything

**This replaces all live data.** If the database still answers, run `lernoviq-backup` first so that nothing is lost
for good. Then pick the snapshot from *before* the problem in `restic snapshots` and use its ID below in place of
`latest`, which may now hold the damage.

On a **new server**, install Docker and restic, put the `restic` folder and the key back at the paths above, then:

```bash
restic restore latest --target /
docker network create lernoviq-edge
cd /opt/supabase && docker compose up -d --wait db
```

On the **existing server**, unpack only the database and the uploads, and stop everything except the database:

```bash
restic restore latest --target / --include /var/backups/lernoviq --include /opt/supabase/volumes/storage
cd /opt/supabase && docker compose stop $(docker compose config --services | grep -vx db)
```

Then, in both cases:

```bash
dump=/var/backups/lernoviq
docker exec supabase-db psql -U supabase_admin -d template1 -c 'drop database postgres with (force)'
docker exec -i supabase-db psql -U supabase_admin -d template1 < $dump/roles.sql # "already exists" is expected
docker exec -i supabase-db pg_restore -U supabase_admin -d template1 --create --exit-on-error < $dump/postgres.dump
rm $dump/roles.sql $dump/postgres.dump
sh run.sh start
```

Finish by repeating the account deletions made since the snapshot (`docs/RETENTION.md` §5). On a new server, also
point DNS at it and deploy the LMS (`docs/DEPLOY.md`).

### Rebuilding the schema only

`supabase db push` replays every file in `supabase/migrations/` on an empty instance. A new self-hosted instance
needs the older default privileges first (ADR-047).

### Installing the backup on a new server

As root on the server, with the two variables above exported. Create a key only if there are no snapshots to
restore; the old ones cannot be opened with a new key.

```bash
apt-get install restic
install -d -m 700 /var/backups/lernoviq
(umask 077; openssl rand -base64 32 > /root/.lernoviq-backup-key)
restic init
echo '0 21 * * * root systemd-cat -t lernoviq-backup /usr/local/sbin/lernoviq-backup' > /etc/cron.d/lernoviq-backup
```

From this repository. Deploys do not copy these two files, so repeat this after changing one:

```bash
scp deploy/lernoviq-backup.sh root@<vps>:/usr/local/sbin/lernoviq-backup
scp deploy/lernoviq-restore-test.sh root@<vps>:/usr/local/sbin/lernoviq-restore-test
ssh root@<vps> chmod 755 /usr/local/sbin/lernoviq-backup /usr/local/sbin/lernoviq-restore-test
```

## Personal-data breach response (T-301, F-450, GDPR Art. 33–34, DPDP Act s.8(6))

A breach is any security incident that leads to personal data being lost, destroyed, changed, disclosed
or accessed without authority, including by mistake (a report sent to the wrong customer, a leaked key).
The legal positions behind these steps are in `docs/GDPR_LEGAL_POSITIONS.md` §5 and still need legal sign-off.

### Owners

| Role | Person | Contact |
| --- | --- | --- |
| Breach owner | **Requires Legal Decision** (not yet named) | |
| Deputy | **Requires Legal Decision** (not yet named) | |
| EU / UK representative | **Requires Legal Decision** | |

### Clock

| Deadline | From | To whom |
| --- | --- | --- |
| Same day | Anyone suspects a breach | Breach owner |
| 48 hours | We become aware, as a processor for an employer or content-server customer | That customer (the controller) |
| 72 hours | We become aware, as controller | Lead EU supervisory authority (through the EU representative) and the ICO for UK data, unless the breach is unlikely to risk people's rights |
| Without delay | We become aware | Data Protection Board of India and affected people (DPDP Rules) |
| Without undue delay | High risk to people | Affected people directly |

### Steps

1. **Report.** Tell the breach owner the same day, with what you saw and when. Do not delete evidence.
2. **Open a record.** Add a row to the breach record below: what data, whose, how many people, when it
   started, when we became aware, how it was found.
3. **Contain.** As needed: rotate the exposed keys (`docs/DEPLOY.md` secrets), suspend affected accounts in
   Admin → Users, revoke content-server licences, take a fresh backup before restoring
   (see "Restoring everything" above).
4. **Assess the risk.** Note the data categories (`docs/PRIVACY_REGISTER.md`), whether it was encrypted,
   and the likely effect on people. Decide whether each notice in the clock table is required, and why.
5. **Notify.** Send the notices that apply, inside their deadlines. If facts are still missing at 72 hours,
   notify with what is known and follow up.
6. **Review.** Within two weeks, record the cause and what changed so it does not recur.

### Breach record

Every breach goes here, including ones not reported to an authority, with the reason.

| Date aware | Summary | Data and people affected | Notified (who, when) | Reason if not notified | Closed |
| --- | --- | --- | --- | --- | --- |
