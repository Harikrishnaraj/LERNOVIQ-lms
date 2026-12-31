# Deploying to the VPS (ADR-036)

Production runs on one Ubuntu VPS as three Docker containers (`deploy/docker-compose.yml`):

- **app**: the Next.js standalone server (image built from `Dockerfile`).
- **caddy**: HTTPS and reverse proxy. Certificates are issued and renewed automatically.
- **cron**: calls the scheduled-reports job once an hour.

GitHub Actions does the deploying. After the Check job and every E2E shard pass, the `deploy` job:

1. builds the image and pushes it to GitHub's container registry (`ghcr.io`, private);
2. copies the compose file and Caddyfile to `~/lernoviq-lms` on the VPS and writes `~/lernoviq-lms/.env`;
3. runs `docker compose pull && docker compose up -d`;
4. checks that the site answers.

The deploy runs on every push to `main`. To deploy any other branch, open Actions → CI → **Run workflow** and pick the branch.

## Hostnames without a domain

If you don't set your own hostnames, the app gets free names from [sslip.io](https://sslip.io). These resolve to the IP address inside the name, and Caddy gets real Let's Encrypt certificates for them. For a VPS at `203.0.113.10`:

- app: `https://203-0-113-10.sslip.io`
- SCORM content: `https://content-203-0-113-10.sslip.io`

The second hostname is the separate content origin that multi-frame SCORM packages need (ADR-029).

When you have a domain, point two DNS **A records** at the VPS (for example `lms.example.com` and `content.example.com`). Then set the repository **variables** `PROD_APP_HOST` and `PROD_CONTENT_HOST` and re-run the deploy.

## Production hosting: everything on the VPS (ADR-045)

One Hostinger KVM VPS (Ubuntu 24.04) runs the whole stack. Nothing is hosted elsewhere.

| Host | Serves | How |
|---|---|---|
| `lernoviq.com` | Marketing website (the app's `(marketing)` pages, ADR-046); other paths redirect to `lms.` | Caddy → app container |
| `www.lernoviq.com` | Redirects to `lernoviq.com` | Caddy |
| `lms.lernoviq.com` | LMS app, including its marketing pages, `/courses`, `/cart`, `/login` | Caddy → app container |
| `content.lernoviq.com` | SCORM content origin (ADR-029) | Caddy → app container |

**DNS** (at the domain's DNS provider, A records to the VPS public IPv4):

| Name | Type | Value |
|---|---|---|
| `@` (lernoviq.com) | A | VPS IP |
| `www` | A | VPS IP |
| `lms` | A | VPS IP |
| `content` | A | VPS IP |

Wait until all four names resolve to the VPS before the first deploy; Caddy needs them to issue certificates.

**Repository variables** (Settings → Secrets and variables → Actions → Variables):

| Variable | Value |
|---|---|
| `PROD_SITE_HOST` | `lernoviq.com` |
| `PROD_APP_HOST` | `lms.lernoviq.com` |
| `PROD_CONTENT_HOST` | `content.lernoviq.com` |
| `PROD_SUPABASE_HOST` | `supabase.lernoviq.com` (self-hosted Supabase API, ADR-047) |
| `PROD_RESEND_FROM_EMAIL` | A sender on a domain verified in Resend (only if Resend is used) |
| `PROD_CONTACT_NOTIFY_EMAIL` | Where enquiries are emailed (`support@lernoviq.com`) |
| `PROD_HOSTINGER_MAIL_FROM` | `support@lernoviq.com` (sender for Hostinger Mail, ADR-044) |
| `PROD_MARKETING_SITE_ORIGINS` | Optional. Defaults to `https://lernoviq.com,https://www.lernoviq.com` |

**Marketing site updates (ADR-046):** the site is the app's `src/app/(marketing)/` pages, deployed with the app on every push to `main`. The export folder `Lernoviq landing page design/export/website-v2` is the design reference only and is not deployed.

**Supabase Auth** (step 4 below): Site URL `https://lms.lernoviq.com`; Redirect URLs `https://lms.lernoviq.com/**`.

## Self-hosted Supabase (ADR-047)

The Supabase stack lives in `/opt/supabase`, separate from this one. Go live in this order:

1. **DNS:** A record `supabase` → VPS IP. Wait until it resolves.
2. **Repository variable** `PROD_SUPABASE_HOST` = `supabase.lernoviq.com`.
3. **Network:** `docker network create lernoviq-edge`, then attach the gateway in `/opt/supabase/docker-compose.private.yml` and run `sh run.sh recreate api-gw`:

   ```yaml
   services:
     api-gw:
       networks:
         edge:
           aliases: [supabase-gw]
   networks:
     edge:
       name: lernoviq-edge
       external: true
   ```

4. **Deploy** (push to `main`), then check that `https://supabase.lernoviq.com/auth/v1/health` answers and `https://supabase.lernoviq.com/` returns 404.
5. **Supabase settings** in `/opt/supabase/.env`: `SUPABASE_PUBLIC_URL=https://supabase.lernoviq.com`, `API_EXTERNAL_URL=https://supabase.lernoviq.com/auth/v1`, `SITE_URL=https://lms.lernoviq.com`, `ADDITIONAL_REDIRECT_URLS=https://lms.lernoviq.com/**`, SMTP and Google. Recreate the stack.
6. **Before real use:** remove the seed accounts, set up backups (`docs/RUNBOOKS.md`), decide on a daily backup copy off the server (on hold, ADR-048), and create the real admin.
7. **Switch:** set the three `PROD_SUPABASE_*` secrets to the new instance and re-run the deploy. The URL is built into the image, so a restart alone is not enough.

Never publish a Supabase port on `0.0.0.0`: Docker bypasses `ufw`.

## One-time setup

### 1. Create a deploy key (on your computer)

```bash
ssh-keygen -t ed25519 -C github-actions-deploy -f lernoviq-lms-deploy -N ""
```

This creates `lernoviq-lms-deploy` (private) and `lernoviq-lms-deploy.pub` (public).

### 2. Prepare the VPS (as root)

Copy `deploy/setup-vps.sh` to the server and run it with the **public** key:

```bash
sudo bash setup-vps.sh "$(cat lernoviq-lms-deploy.pub)"
```

The script:

- installs Docker;
- opens ports 22, 80 and 443 in `ufw`;
- creates a `deploy` user in the `docker` group that logs in with that key.

If your provider also has a cloud firewall, open 80 and 443 there too.

### 3. Add the repository secrets

In GitHub, open the repo → Settings → Secrets and variables → Actions → **New repository secret**.

| Secret | Value |
|---|---|
| `VPS_HOST` | The VPS public IPv4 address |
| `VPS_USER` | `deploy` |
| `VPS_SSH_KEY` | The whole **private** key file `lernoviq-lms-deploy` |
| `PROD_SUPABASE_URL` | Supabase → Project Settings → API → Project URL |
| `PROD_SUPABASE_ANON_KEY` | The same page, the `anon` `public` key |
| `PROD_SUPABASE_SERVICE_ROLE_KEY` | The same page, the `service_role` key (full DB access: secret only) |
| `PROD_RESEND_API_KEY` | Optional. Resend key for announcement emails. |
| `HOSTINGER_MAIL_API` | Optional. Hostinger Mail API token; when set, all email is sent through Hostinger from the lernoviq.com mailbox instead of Resend (ADR-044). |
| `PROD_CRON_SECRET` | Optional. Any long random string; enables scheduled reports. |
| `VPS_KNOWN_HOSTS` | Optional. Output of `ssh-keyscan -H <ip>`; pins the server's host key. |

Optional repository **variables** (the Variables tab):

- `PROD_APP_HOST` and `PROD_CONTENT_HOST`: your own hostnames.
- `PROD_RESEND_FROM_EMAIL`: the sender address for emails.
- `VPS_SSH_PORT`: the SSH port, if it isn't 22.

### 4. Allow the new address in Supabase Auth

In Supabase, open Authentication → URL Configuration:

- set **Site URL** to `https://<app host>`;
- add `https://<app host>/**` to **Redirect URLs**.

Without this, email links and Google sign-in redirect to the wrong place.

### 5. Deploy

Push to `main`, or open Actions → CI → Run workflow. The job prints the URL it deployed to.

## Operating

On the VPS, as `deploy`, run these from `~/lernoviq-lms`:

| Task | Command |
|---|---|
| Show the app's logs | `docker compose logs -f app` |
| Restart the app | `docker compose restart app` |
| Show container status | `docker compose ps` |
| Roll back | Set `APP_IMAGE` in `.env` to an older `ghcr.io/...:<commit sha>`, then `docker compose up -d` |

`.env` is rewritten on every deploy. Change secrets in GitHub, not on the server.

## Preview deployments per pull request (T-248, not yet enabled)

CI (check + E2E on a local Supabase stack per job) is done. Per-PR previews are **not** set up, on purpose:
a preview pointed at the production database would write test data into it (this happened with local runs,
see `docs/MEMORY.md`). Before building them, decide:

1. **A separate staging Supabase project** for previews (recommended), with its own keys as GitHub secrets.
2. **A wildcard DNS record** such as `*.preview.lernoviq.com` pointing at the VPS, so Caddy can serve
   `pr-<number>.preview.lernoviq.com`.
3. **VPS capacity**: each preview is one more app container (~300 MB RAM).

With those in place the workflow is: on `pull_request`, build the image as the production job does, run it
as compose project `pr-<number>` with the staging keys, add a Caddy site block for its host, and remove both
when the PR closes.
