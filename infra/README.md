# Infra (deploy v2)

Ansible + docker compose for staging and prod. Old `deploy/` is the previous setup, frozen until cutover.

Layers on the host:
- `/srv/platform`: caddy, prometheus, alertmanager, grafana, exporters, restic timers. `platform.service`.
- `/srv/hackorum`: the app stack. `hackorum.service`. (plan 3)

## Local setup

    pipx install ansible-core ansible-lint
    pipx inject ansible-core passlib   # or the distro package python3-passlib; password_hash needs it
    cd infra/ansible
    ansible-galaxy collection install -r requirements.yml
    echo '<vault password>' > .vault_pass

## Fresh host

Checklist from a bare box to a monitored one, in order.

1. Hetzner Robot: open a ticket for the outbound port 25 unlock. Check the IP on a blacklist
   checker (e.g. mxtoolbox) before pointing DNS at it. PTR/rDNS comes later (plan 3).
2. Robot firewall is STATELESS. Start from Hetzner's "Webserver" template: it keeps the TCP
   ack/established and ephemeral-port rules that outbound apt, ACME, image pulls and Telegram
   need. Add TCP 25 and UDP 443 (http/3). Do not just list 22/80/443/25, replies to outbound
   connections would be dropped.
3. Boot the rescue system, `lsblk -d -o NAME,SIZE,ROTA,MODEL,SERIAL` to identify the disks,
   then `installimage`. Essentials (device names may be nvme0n1/nvme1n1 if the SSDs are NVMe):

       DRIVE1 /dev/sda          # SSD 1
       DRIVE2 /dev/sdb          # SSD 2
       # delete the DRIVE line of the 12TB HDD, or installimage builds the RAID over it
       SWRAID 1
       SWRAIDLEVEL 1
       HOSTNAME staging.hackorum.dev
       PART swap swap 4G
       PART /boot ext3 1024M
       PART lvm vg0 all
       LV vg0 root / ext4 all

   Pick Debian 13 (trixie) from the image menu, installimage fills IMAGE. On a UEFI boot
   installimage also wants `PART /boot/efi esp 256M`.
4. Format the HDD once, still in rescue or after first boot. This destroys its contents,
   check ROTA=1 and 12T in lsblk first. Old md superblocks sit at the end of auction disks,
   so wipe first:

       wipefs -a /dev/sdX
       mkfs.ext4 -L bulk -m 0 /dev/sdX

   Ansible mounts it by label at `bulk_root` (/srv/bulk) via `bulk_device` in the inventory.
5. Reboot into the new system. `ssh-keygen -R <ip>`: the rescue host key differs and
   host_key_checking is on.
6. Put the real IP in `inventory/<env>.yml`.
7. Fill EVERY key in the vault with real values before the first run:
   `ansible-vault edit inventory/group_vars/<env>/vault.yml`. Especially:
   - a real ACME email (not example.com)
   - GHCR token: leave empty while ghcr.io/hackorum-dev/hackorum is public (no login
     then). A private package needs a classic token with read:packages.
   - bcrypt hashes: `docker run --rm -it caddy:<tag> caddy hash-password`
   - Telegram bot token and chat id
   - healthchecks.io check URL (period 10m, grace 10m, Telegram integration)

   Vault values must not contain `{{`, `{%` or `{#` (Jinja would try to render them).
8. DNS A records for the env's app, grafana, metrics, mailpit (staging) and mail hosts,
   before platform.yml (Caddy needs them for certificates).
9. Run `bootstrap.yml`, then `platform.yml` (see Playbooks).
10. Checks:
    - Prometheus targets are UP: `https://<grafana_host>/prometheus/targets`
    - a test alert reaches Telegram:
      `sudo docker compose -f /srv/platform/compose/compose.yml exec alertmanager amtool alert add testalert --alertmanager.url=http://localhost:9093`
    - the healthchecks.io watchdog check is green
11. Until the app layer exists, SiteProbeFailing (own site) and SmtpBannerDown fire. Silence them
    (expire it once the app is up, see "First app-layer run"):

        sudo docker compose -f /srv/platform/compose/compose.yml exec alertmanager amtool silence add alertname=~"SiteProbeFailing|SmtpBannerDown" --duration=14d --comment="no app layer yet" --alertmanager.url=http://localhost:9093

Escape hatch: if the HDD is dead or missing, remove `bulk_device` from the inventory to
converge without it (`bulk_root` is then a plain directory on the root fs). With
`bulk_device` set and the disk missing, the mount is the last base task and a
`BulkDiskMissing` alert fires after 5m.

## Playbooks

    ansible-playbook -i inventory/staging.yml playbooks/bootstrap.yml -u root   # once per fresh host
    ansible-playbook -i inventory/staging.yml playbooks/platform.yml

Secrets: `inventory/group_vars/<env>/vault.yml` (loaded automatically), `ansible-vault edit inventory/group_vars/staging/vault.yml`.
Group vars live in `inventory/group_vars/` (next to the inventory files, so ansible loads them).

## App layer vault keys

Add to `inventory/group_vars/<env>/vault.yml` (all `vault_` prefixed). Required in both envs unless noted.

- `rails_master_key`, `secret_key_base`, `umami_app_secret`, `umami_hash_salt`, `google_client_id`,
  `google_client_secret`: copy from old prod `deploy/.env` (RAILS_MASTER_KEY, SECRET_KEY_BASE, UMAMI_*, GOOGLE_*).
- `postgres_password`, `app_db_password`, `monitor_db_password`, `umami_db_password`, `receiver_password`, `app_smtp_password`, `restic_password`: generate.
  `receiver_password` is reachable from the internet (IMAPS, webmail): 20+ random characters, asserted.
- `roundcube_des_key`: exactly 24 characters (`openssl rand -hex 12`), asserted.
- `list_mark_key`: 64 hex characters (`openssl rand -hex 32`), asserted. A different one on staging and prod.
  `list_mark_key_previous` is optional, only while the key changes (see "Mail > List mail check").
- `storagebox_user`, `storagebox_host`: Hetzner Robot. `storagebox_ssh_private_key`: new ed25519 key, public half uploaded to the box.
- `healthchecks_backup_url`, `healthchecks_restore_url`, `healthchecks_monthly_url`: one check each in healthchecks.io.
  `healthchecks_mail_backup_url` is optional (hourly mail backup, empty = no ping).
- Required on prod only: `hackorum_github_token` (old `HACKORUM_GITHUB_TOKEN`) and `ci_deploy_ssh_private_key` (both for the
  orchestrator, asserted), `umami_website_id` (not asserted, but empty = no analytics script on prod).
- Optional: `lineage_api_token` (old `LINEAGE_API_TOKEN`, empty = lineage API off),
  `staging_mail_allowlist`, `staging_reply_override` (staging).

## Firewall

nftables table `inet hackorum`, input policy drop. Docker publishes `ports:` by
DNAT in the forward path, which this chain never sees: a published port is
public no matter what. Only caddy (80/443) and the mailserver publish: 25, and
465/587/993 while `firewall_mail_submission_open` is true (it drives both the
nftables set and the compose `ports:`).
Everything else is `expose:` on the `edge` network. The Hetzner Robot firewall
is the second layer, set by hand (see Fresh host, stateless): it has to allow
465, 587 and 993 too.

## Monitoring

Grafana: `https://<grafana_host>`, user admin.
The vault password applies only on the first start (empty data dir), later change it with
`sudo docker compose -f /srv/platform/compose/compose.yml exec grafana grafana cli admin reset-admin-password '<pw>'`.
Datasources and the 4 community dashboards are provisioned from the repo (`roles/platform/`).

Prometheus and Alertmanager UIs: `https://<grafana_host>/prometheus/` and `/alertmanager/`.
Staging: behind the staging basic auth. Prod: metrics basic auth.

`https://<metrics_host>` (metrics basic auth) is what the other host scrapes:
`/node/metrics`, `/cadvisor/metrics`, `/blackbox/metrics`, `/smartctl/metrics`, `/caddy/metrics`,
`/prometheus/federate`. Anything else is 404.
Set `other_host_enabled: true` in the env group_vars once the counterpart host has run platform.yml,
until then its scrape jobs are not rendered.

node_exporter runs on the host network, port 9100 on every interface.
Only nftables (input policy drop) and the Robot firewall keep it private, containers reach it through host-gateway.

Caddy access logs: `/srv/bulk/logs/caddy/access.log`, rolled at 250MiB, 100 kept.

## App layer contract

- Caddy snippets go in `/srv/platform/caddy/sites/*.caddy`. They are imported inside the app host
  block: directives only. A whole new site needs a platform template change.
- Prometheus targets: `/srv/platform/prometheus/targets/*.yml` (file_sd, set `job` and `host` labels).
- Rule files in `/srv/platform/prometheus/rules/` need a Prometheus HUP to load.
- Textfile metrics go in `/srv/platform/textfile`, written atomically (tmp file + mv).
  Metric names are listed in `roles/platform/files/rules/backup.yml`.

### User, secrets and networks of the app

- The app containers run as uid 1600 (`hackorum-app` on the host, `hackorum_app_uid`), not as root.
  It owns `/srv/bulk/hackorum/ci`, `/srv/hackorum/data/lineage_bundles` and `/srv/hackorum/secrets/ci_deploy_key`.
  A deploy gives it files that belong to somebody else there. `docker compose exec -u 0 <service> sh` is a root shell.
  If somebody else has the uid or gid, every playbook that deploys stops before it writes anything.
- The app user has no home, so `bin/rails console` warns that `/nonexistent` is not a directory. This is fine.
- Back to a version from before that: `scope=site`, then `chown -hR 0:0 /srv/bulk/hackorum/ci` and
  `docker compose restart orchestrator`. An older image alone needs nothing.
- Env files in `/srv/hackorum/compose`: `app.env` (all app containers), `web_jobs.env`, `web.env`, `imap.env`,
  `orchestrator.env`. `.env` is only for the variables in `compose.yml`, no container gets it.
  A new secret goes into the smallest file that works.
- The orchestrator is in a network with only the database. Only `jobs` can write the mail config, so
  `bin/rails mail:render` has to run there.

### Database roles

- `hackorum` is the superuser of the cluster. Only the role setup, the start of a restore and an administrator use it.
  It must not run anything that the app can define: functions, triggers, views. Use `psql -U hackorum_app` for queries.
- `hackorum_app` is the app. It owns its four databases and what is in them, the daily dumps run as it too.
- `hackorum_monitor` is the metrics exporter, it reads statistics (`pg_monitor`). `umami` owns its database.
- `secrets/db_roles.sql` creates them on every deploy and sets the passwords of the vault, also the one of `hackorum`.
  It gives the app what the superuser created in `public`.
- Over the network only `hackorum_app`, `hackorum_monitor` and `umami` can connect, everybody else gets
  `no pg_hba.conf entry`. Use `docker compose exec db psql -U hackorum -d postgres` for the superuser. A new role that
  needs the network gets a line in `roles/hackorum/files/pg_hba.conf` and its name in the check of `infra-boot.yml`,
  then `scope=site`: it replaces the db container.
- The rules are in `/srv/hackorum/postgres/pg_hba-<hash>.conf`. Leave the old files there, a container that was
  created with one needs it to start again.
- An extension that is not trusted (`pg_available_extension_versions`) cannot be created by a migration of the app.
  Create it in `db_roles.sql.j2`, `create_extension` in the migration then finds it.
- Change a password: new value in the vault, then any scope. The running containers cannot open new connections
  from the role setup until they are replaced, so not together with a long migration.

## GitHub deploy workflow

One-time setup in the repo settings:
1. Environments `staging` and `prod`. On `prod` add yourself as required reviewer.
   Restrict deployment branches of both Environments to `main`.
2. Secrets on each environment: `SSH_PRIVATE_KEY` (a deploy key whose public half is in
   the vault's `deploy_ssh_public_keys`), `SSH_KNOWN_HOSTS` (`ssh-keyscan <ip>` output),
   `ANSIBLE_VAULT_PASSWORD` (contents of `.vault_pass`).

Generate the key: `ssh-keygen -t ed25519 -f ./gh-deploy -N '' -C github-deploy`.
Store the private half in the `SSH_PRIVATE_KEY` secret, then delete the local copy.
Add the public half to the vault list and re-run `platform.yml --tags base`: it installs
the vault keys into `authorized_keys` (exclusive, the vault list is the full set).

Runs: Actions -> Deploy -> Run workflow, pick environment and scope.
`wipe` and `restore` cannot be dispatched on prod.
Prod runs of `site` and `deploy` need an explicit `image_tag`, an empty one is refused.
`scope=deploy` only re-renders the env files (image tag, secrets), pulls, migrates and restarts. Changes to compose.yml,
templates, mail/postgres config, Caddy snippets or units need `scope=site`.
It refuses to run, before it changes anything, while `compose.yml` on the host is not the one of this version:
run `scope=site` then. This is also the case after a revert.

Every successful push "Docker Build" on main also deploys `scope=deploy` to staging, but only
when the repository variable `STAGING_AUTO_DEPLOY` is `true`. Set it once staging runs the app layer.

The weekly wipe drill (`staging-wipe.yml`, Sundays 03:00 UTC) dispatches `scope=wipe` on staging, but only
when the repository variable `STAGING_WIPE_DRILL` is `true`. Enable it after the first manual wipe drill worked.

## Mail

docker-mailserver 17 (Dovecot 2.4, Rspamd, Valkey, fail2ban) in the app compose stack. Config is rendered by the
`hackorum` role into `/srv/hackorum/compose/mail.env`, `/srv/hackorum/dms/config/`
(`dovecot.cf`, `postfix-main.cf`, `postfix-master.cf`, `sender-login-app.pcre`, `fail2ban-jail.cf`, `postgresql-domains.map`,
`rspamd/override.d/options.inc`, `rspamd/override.d/{multimap,dkim_signing,ratelimit,settings}.conf`)
and `/srv/hackorum/dms/rspamd-lua/{from_owner,list_mark}.lua`.
System accounts: `receiver@<domain>` (imap_worker_local ingests it) and `app@<domain>` (Rails SMTP, port 587).
`postmaster@` and `dmarc@` forward to the ACME email.

Accounts and aliases have two writers. Ansible writes only the system part, as fragments:
`postfix-accounts.system.cf` and `postfix-virtual.system.cf`. Rails merges them with the mailboxes from
`/admin/mailboxes` into `postfix-accounts.cf`, `postfix-virtual.cf`, `dovecot-quotas.cf` and `sender-login.map`
(`rails mail:render`: on every mailbox change, hourly, at the end of each deploy and after a restore).
On a host where the final files do not exist yet the role copies the fragments, so the mailserver starts without Rails.
Do not edit the final files by hand, the next render overwrites them.

The role recreates the mailserver when `postfix-main.cf`, `postfix-master.cf`, `fail2ban-jail.cf`, `dovecot.cf`,
`multimap.conf`, `options.inc`, `sender-login-app.pcre`, the list mark key or the Lua files change.
`options.inc` makes Rspamd return a temporary error on a scan timeout even if the image default changes.
The first run after this change fails at the secrets assert until the vault has `vault_roundcube_des_key`.

The mail cert is Caddy's: the `mail_host` site in the platform Caddyfile pins the issuer to Let's Encrypt,
so the files are in `acme-v02.api.letsencrypt.org-directory/<mail_host>/` (ZeroSSL would use another dir).
The role waits for the key file before starting the stack. DNS for `mail_host` must exist first.

### DNS per env domain

| name | type | value |
| --- | --- | --- |
| `<domain>` | MX | `10 mail.<domain>.` |
| `<domain>` | TXT | `v=spf1 mx -all` |
| `<selector>._domainkey.<domain>` | TXT | content of the `.public.dns.txt` file below |
| `_dmarc.<domain>` | TXT | `v=DMARC1; p=none; rua=mailto:dmarc@<domain>` |
| PTR of the box IPv4 | PTR | `mail.<domain>` (Hetzner Robot, rDNS) |
| `webmail.<domain>` | A/AAAA | the box (needed before the playbook run, Caddy gets the cert) |
| `_imaps._tcp.<domain>` | SRV | `0 1 993 mail.<domain>.` |
| `_submissions._tcp.<domain>` | SRV | `0 1 465 mail.<domain>.` |
| `_submission._tcp.<domain>` | SRV | `0 1 587 mail.<domain>.` |

Staging: domain `staging.hackorum.dev`, selector `staging`. Prod: domain `hackorum.dev`, selector `prod`.
DMARC stays `p=none` on purpose until phase A's list sending is understood.

### DKIM key

The role runs `setup config dkim domain <domain> selector <selector>` in the running mailserver once
(skipped while the private key exists). Files in `/srv/hackorum/dms/config/rspamd/dkim/`:

    <domain>-<selector>.private          0600, rspamd only
    <domain>-<selector>.public.dns.txt   the TXT value, one line (v=DKIM1; k=rsa; p=...)
    <domain>-<selector>.public.txt       same as a zone file snippet

Read it: `ssh deploy@<host> sudo cat /srv/hackorum/dms/config/rspamd/dkim/<domain>-<selector>.public.dns.txt`.
`rspamd/override.d/dkim_signing.conf` is rendered from the role (not DMS's default: its `use_esld = true`
looks for a key named after the parent domain, so `staging.hackorum.dev` would never be signed). Signing
needs an authenticated submission from the From domain; `check_pubkey` is off, so mail is signed even
before the DNS record exists. To rotate: delete the three files, rerun the role, update DNS.

The key survives the staging wipe drill: `wipe.yml` copies the `dkim/` dir (`cp -a`, owners kept) to
`/srv/platform/restic/dkim-keep` (root only) before deleting `/srv/hackorum` and puts it back before the role runs, so the
role skips generation and the DNS record stays valid. Rotation steps are unchanged (the next wipe copies the new key).

### Checks

Inbound (from outside, after DNS and the Robot firewall allow 25). Postfix wants a resolvable sender
domain and a fully qualified HELO:

    swaks --to receiver@<domain> --from you@<real domain> --helo <fqdn> --server mail.<domain>
    ssh deploy@<host> 'sudo ls /srv/hackorum/data/mail/<domain>/receiver/new /srv/hackorum/data/mail/<domain>/receiver/.Junk/new'

Expect `250 2.0.0 Ok: queued` and one new file. From a home IP it may land in `.Junk` (sender SPF/DMARC fail,
dynamic IP), fine for this check; `X-Spamd-Result` in the file lists the rspamd symbols. Rejects and
deliveries are in `/srv/hackorum/data/mail-logs/mail.log` (`NOQUEUE: reject`, `status=sent`).

Outbound, DKIM and SPF (staging: `TEST_TO` must be on `staging_mail_allowlist`):

    ssh deploy@<host> 'cd /srv/hackorum/compose && sudo docker compose exec -T -e TEST_TO=you@example.com web bin/rails runner "ApplicationMailer.new.mail(to: ENV.fetch(%q(TEST_TO)), subject: %q(dkim test), body: %q(hi)).deliver"'

The received message must have `dkim=pass header.d=<domain>` and `spf=pass` in `Authentication-Results`.
Send one more to a non-allowlisted address on staging: it shows up in mailpit with
`X-Hackorum-Staging-Routed: sink` and is not delivered.

### Subscribing to the lists

Use the pglister web form for `receiver@<domain>` and subscribe to pgsql-hackers, pgsql-bugs and
pgsql-committers. Each confirmation mail lands in the maildir:

    ssh deploy@<host> "sudo sh -c 'cat /srv/hackorum/data/mail/<domain>/receiver/new/*'"

Follow the confirmation link, repeat per list. Then `/admin/imap_sync_states` shows `INBOX` with a growing
`last_uid` and `sudo docker compose -f /srv/hackorum/compose/compose.yml logs imap_worker_local` shows ingests.
`ImapWorkerIdle` fires (weekdays, after 6h without ingest) until the lists are subscribed.

### List mail check

rspamd marks mail that a list delivered (`list_mark.lua`: envelope sender of pglister, SPF, `receiver@` as the only recipient)
with the header `X-Hackorum-List-Mark`, signed with `list_mark_key`. imap_worker_local checks the mark.
Only these two containers have the key.
`list_mail_domains` are the envelope domains that can get a mark, the lists themselves come from the database.

`list_mail_check` in the group vars is the mode:

- `log`: imports as before, moves nothing, only counts what `enforce` would do. `/admin/imap_sync_states` has the numbers,
  the worker log the details. `ListMailCheckLogOnly` fires on prod after 14 days.
- `enforce`: mail that claims a list without a valid mark goes to the folder `Refused`. The worker does not start without a key.

A change of the mode works with `scope=deploy`. The key and everything else needs `scope=site`.

Before the switch to `enforce` look at the numbers:

- "Would be refused" and "Junk: list delivery without a mark" should only have mail that no list sent.
  Real list mail there means that SPF or the key does not fit, find out why first.
- "With a mark, not imported": the switch does not look at INBOX again, only at Junk. Import those mails by hand,
  for example from the mbox of the list archive (`script/mbox_import.rb`).

`ListMailRefused` fires when something is refused. Look at it and import it if it is real
(both commands only work in the container of the worker, MAIL_UID is the first column):

    C="sudo docker compose -f /srv/hackorum/compose/compose.yml"
    $C exec imap_worker_local bin/rails mail:refused
    $C exec imap_worker_local bin/rails mail:accept MAIL_UID=<uid> LIST=pgsql-hackers

An accepted mail goes to the folder `Accepted`. The mbox import is not checked, it trusts its files.

Change the key: put the old one into `vault_list_mark_key_previous`, a new one into `vault_list_mark_key`, run `scope=site`.
Remove the previous one in a later run, when the worker has read all mail from before (`last_uid` moved on).

`mail:refused` shows the address from the Received header of our Postfix. Mail from a login has none there
(`login-received.pcre`), then the envelope sender is the login or `app@`.

### Check replies before switching workers

Look at the production log counters above, including deliveries already in the archive
without a mark. Investigate missing marks and key errors first. Run the candidate image
against the current database with the production worker settings, before the migration.
Set TAG to the image tag from Docker Build.

    sudo env IMAGE_TAG="$TAG" docker compose -f /srv/hackorum/compose/compose.yml run --rm --no-deps --pull always -l autoheal=false imap_worker_local bin/rails mail:check_echoes

The command reads INBOX with EXAMINE and BODY.PEEK. It checks confirmed sends from
the last 30 days. Counts are per message, so several copies can give several reasons
for the same id. One copy must pass all checks, including the list mark, author,
recipients, subject, text and files. In log mode To or Cc must include the marked list.

Keep the old workers on a failed or incomplete scan or if matched is zero. Check
the numeric ids privately. A send to the staging override cannot verify production.

After the switch check `/admin/imap_sync_states` for pending replies, including those
sent before the upgrade. UnconfirmedReply points to the pending message number.
It fires when another copy could not be matched or the reply is over 24 hours old.
Sends to the development and staging override do not get an overdue alert.

Inspect the linked messages and any failed imports. For an import failure use
`mail:retry` or `mail:ack` below. Acknowledge on the page closes only that pending
report. It records the admin and time and leaves the mail pending. A matching
delivery can still confirm it later. Neither mbox imports nor `mail:accept` can
confirm a pending reply.

### Repair old site mail before the first version 2 dump

Run the repair on the host with the same candidate TAG as the INBOX check.
Use a one-off imap_worker_local container. It has access to the primary
database and needs no master key. It has no host directories by default.
Set WORK to the absolute path of a private writable directory for the
manifest and plans, and ARCHIVES to a separate directory of trusted mbox
files. Keep both outside the web root and published dumps. Only an operator
who can inspect the originals should run this. Keep the output private.
The container runs as uid 1600, so first `sudo chown -R 1600:1600 "$WORK" "$ARCHIVES"`.

    repair_mail() {
      sudo env IMAGE_TAG="${TAG:?}" docker compose -f /srv/hackorum/compose/compose.yml \
        run --rm --no-deps -l autoheal=false -v "${WORK:?}:/work" -v "${ARCHIVES:?}:/archives:ro" \
        imap_worker_local bundle exec ruby script/repair_mail.rb "$@"
    }

1. Before migration, check INBOX as above. Make /work/mail.json with one
   entry per file. Use the mailing list identifier from the database, even
   for a cross-post. An empty archives array lists missing ids. Example JSON

       {"archives":[{"list":"pgsql-hackers","framing":"postgresql","path":"/archives/hackers.mbox"}]}

   Use postgresql for list dumps with one extra empty separator line after
   every record, including the last. Use unpadded only if every line after
   the envelope belongs to the message. Check the framing first. The reader
   expects From envelope lines, and cannot distinguish an extra separator
   from a deliberate final blank line. Split or obtain a clean archive if
   framing is uncertain.

       repair_mail preview /work/mail.json /work/early

   This reads the database and files. Only a complete preview writes a new
   plan file. Get missing archives and inspect every unresolved numeric id.
   For a footer, changed subject or competing copies, add a top-level select
   object like {"123":[2,17]} to choose record 17 of file 2 for message 123.
   File and record numbers start at 1. This keeps the id, list, sender,
   parent, date and file checks. For an unrecoverable message get dutow's
   approval for its specific id and reason (missing or irreconcilable).
   Only then add a top-level close object like {"123":["missing","m1234.0"]}
   with the real approval message reference. The operator verifies the
   approval in Rend. The command records the reference and leaves the old
   public fields in place. Never approve a range.

2. Schedule a stopped deployment on staging and then production. Keep
   independent backups running and postpone the combined dump. Stop web,
   send jobs, IMAP workers, the orchestrator and other writers including
   mbox imports. Wait for in-flight sends. Run db:prepare with the new
   image and keep writers stopped. The migrations reserve old draft ids,
   capture old sent mail and install the private reports and cache versions.
   Review the pending rows on the sync page after startup.

       repair_mail preview /work/mail.json /work/final
       repair_mail apply /work/mail.json /work/final
       repair_mail rebuild

   Check the proposed changes before apply. Stop at preview on any unresolved
   record. Use a fresh plan name for every preview. Apply checks the files,
   choices and targets again. Each finished message commits separately. If
   interrupted, remove choices for completed ids and repeat preview and apply.
   Retry a failed rebuild on its own. To revisit an approved exception, run
   `repair_mail reopen 123`, remove the close
   entry and repeat all three steps. Reopening blocks publication immediately.

3. Start only the new workers. Run the normal dump job after rebuild and
   check that the new public data and schema both exist and older version 1
   pairs are gone. Verify the corrected mail in the anonymous API. Earlier
   downloads and observations of Pending cannot be recalled.

On a failed migration, keep services stopped through rollback. After a
committed capture the previous compatible image can run on the expanded
schema. Leave the private tables intact. Its version 1 dump can publish old
fields. On return repeat the preview and reconcile any replies confirmed by
that worker, then check the version 2 replacement again. Restores still run
db:prepare before services start. They need no archive or plan. A private
restore keeps the outcomes and completion, and an older backup gets the
capture migration. Only dump publication waits for unfinished work.

### Failed imports

Give AllowLargeMail its own deploy. Push and deploy the preceding list mail check, CI changes,
public dump list, team consent, address verification and orchestrator limits
before merging this release. A push takes all of main.

Plan downtime on staging first. The migration needs pgcrypto and at least 15 GB free on the
database volume for the table rewrite, indexes and WAL. Reads and writes of messages wait until
commit. A development copy with 1.17 million messages took about 12 minutes, including the index
build. Allow that time for local development migration too. Stopping the orchestrator can take up to
6 minutes before the migration starts. Include shutdown in the 30 minute production window.
Measure on staging and extend the window if needed. Avoid the 02:00 backup and 05:00
public dump (pg_dump holds a conflicting lock), and the 04:00 staging restore Monday to Saturday.

Before pushing to main, disable `STAGING_AUTO_DEPLOY` and let any running staging deploy finish.
Use a manual `scope=site` run on staging, then on production with the tested image tag. This installs
the Compose init process for the watchdog and the Dovecot retention settings. Apply the platform alert
rules too. Restore the previous staging auto-deploy setting after the staging upgrade.

On each host **before dispatching the workflow**, stop the app services. The deploy runs `db:prepare`
and then `up -d` without stopping them. If left running, the old worker can block on the table lock and
resume with the old failure handling, advancing the cursor without recording failed mail.

    C="sudo docker compose -f /srv/hackorum/compose/compose.yml"
    services="web jobs imap_worker_local"
    # Production only
    services="$services orchestrator"
    $C stop $services
    $C ps -a $services

Keep the mail server running. New mail waits in INBOX until the worker catches up. Confirm on
staging that Caddy serves the error page immediately while web is stopped and that all services
return after deploy. Expect SiteProbeFailing after three minutes.

The first successful selection keeps the existing INBOX and Junk positions and binds them to the
receiver and UIDVALIDITY of each folder. The old row only knows the inbox label. If either mailbox
changed or continuity is uncertain, reset its position while stopped, before the deploy. The following
command resets both on the previous list-check release. Omit the unaffected column for a single reset.

    $C run --rm --no-deps -l autoheal=false imap_worker_local bin/rails runner 'ImapSyncState.where(mailbox_label: ENV.fetch("IMAP_MAILBOX_LABEL")).update_all(last_uid: 0, junk_last_uid: 0)'

This replays mail through the current checks. A mode change alone rechecks Junk. Use mbox to recover old
misses without replaying the inbox. The deploy restarts the services at `up -d`. If the migration fails,
its transaction rolls back but the services stay down. Verify rollback and that the old containers
are still in place, then use `$C start $services` to restart them. Avoid `up` for recovery since
the deploy has already written the new image tag. Afterward check `$C ps $services`, /admin/imap_sync_states and production retention for INBOX and Junk.

ImapNewFailure and ImapFailures point to /admin/imap_sync_states. Use the record ID shown by mail:failed.

    $C exec imap_worker_local bin/rails mail:failed
    $C exec imap_worker_local bin/rails mail:retry ID=123
    $C exec imap_worker_local bin/rails mail:ack ID=123

After three interrupted attempts or a permanent error the worker leaves the original in place and continues.
Check the destination too if a move may have completed. Retry once after a fix. It uses the current checks,
so it can also refuse or skip the mail. For a missed list in log mode retry under enforce while the key is
still accepted. Acknowledge only after inspection. This stops retries and alerts without moving the mail.

While rspamd is down or hangs, port 25 answers 4xx and the other server tries again later. The healthcheck of the
mailserver (`check_mail.sh`) asks rspamd the way Postfix does, so autoheal restarts it.

Checks after a change (the Lua rule also has a test, `luajit roles/hackorum/files/tests/list_mark_test.lua <rendered lua>`):

    $C exec mailserver postconf -P smtpd/pass/milter_default_action     # tempfail
    $C exec mailserver postconf -P sender-cleanup/unix/header_checks    # starts with login-received.pcre
    $C exec mailserver rspamadm configdump options | grep soft_reject   # soft_reject_on_timeout = true
    $C exec mailserver grep -c 'LIST_MARK(' /var/log/mail/rspamd.log    # grows with list mail

### Mailboxes

Real mailboxes are granted in `/admin/mailboxes`, the owner sets the password in `/settings/mailbox`.
Clients: IMAPS `mail.<domain>:993`, SMTP `mail.<domain>:465` (TLS) or `:587` (STARTTLS), username is the login address.
Webmail: Roundcube at `webmail.<domain>` (sqlite in `data/roundcube`, login is the mail address and mail password).
On staging only mailboxes of admins are rendered.

- Sender checks: a login sends only as its own addresses. Envelope: `SPOOF_PROTECTION=1` (Postfix), with
  `postfix-main.cf` adding `sender-login-app.pcre` so `app@` may use any sender of the domain.
  `From:` header: the rspamd prefilter `FROM_OWNER_CHECK` (`from_owner.lua`) against `sender-login.map`, `app@` exempt.
  It fails closed: without the map no mailbox login can send (`rails mail:render` in `jobs` writes it), `app@` still can.
  rspamd notices a changed map within a few minutes, so a new alias cannot send right away.
  Both this rule and the rate limit run in rspamd: while rspamd is down Postfix accepts mail on 465 and 587 without them
  (`milter_default_action = accept`, DMS default), only the envelope check is left. Port 25 answers 4xx then.
  The rule has a test, `luajit roles/hackorum/files/tests/from_owner_test.lua <rendered lua>` (CI runs it).
- DMS runs authenticated mail through the `dkim` group only. `override.d/settings.conf` re-enables
  `FROM_OWNER_CHECK` and the ratelimit symbols for it. If they do not fire (see checks), the fallback is
  `RSPAMD_CHECK_AUTHENTICATED=1` in `mail.env.j2` instead of that file (full scanning of outbound mail).
- Rate limit: `mail_user_rate_limit` recipients per hour per login (100), `app@` exempt. Over the limit is a 4xx.
  It counts per SASL login, and DMS lets an alias log in with the mailbox password: every alias is its own bucket.
- fail2ban: jails `dovecot` and `postfix`, 10 failed logins in 10 minutes ban the address for an hour.
  The postfix jail runs in `mode = auth`: with the DMS default (`extra`) rejected recipients count too, and a list
  server delivering to a removed address would get itself banned. Private ranges are ignored
  (`fail2ban-jail.cf`): webmail and app containers log in from there, and if docker ever shows the gateway address
  instead of the client the result is no bans, not everybody banned.
  `setup fail2ban` lists bans, `setup fail2ban unban <ip>` removes one. `mail_fail2ban_enabled: false` turns it off.
- Quotas: `dovecot-quotas.cf` from the admin page.
- DMS finds the account of an alias, and the quota of an account, with an unanchored `grep` and takes the first
  line that matches. With logins where one is the tail of another (`ian`, `brian`) the wrong line can win: `ian`'s
  alias would get `brian`'s password and `brian` could send as it, or a mailbox would get another one's quota.
  Rails renders shorter logins first (dotted before plain at the same length), so the first match is the right one,
  and refuses a login that is the tail of a system account or ends with one (`iver`, `myapp`).
  A hand-added account in a system fragment has to respect the same rule.
- Deleting a mailbox keeps its maildir. Remove it before the delete in the admin page, or the next owner of that
  login gets the old mail: `docker compose ... exec mailserver rm -rf /var/mail/<domain>/<login>`.
- The maildirs live in `hackorum_mail_data` (default `data/mail`, NVMe). Moving them is that variable plus an rsync.

### Mailbox checks

After the first run with the ports open (staging first). DNS (`webmail`, SRV), `vault_roundcube_des_key` and the
Robot firewall (465, 587, 993) come before the playbook run.

    C="sudo docker compose -f /srv/hackorum/compose/compose.yml"
    $C exec mailserver postconf smtpd_sender_login_maps      # ends with sender-login-app.pcre
    $C exec mailserver rspamadm configdump ratelimit | grep -A3 user
    $C exec mailserver rspamadm configdump settings | grep symbols_enabled
    $C exec mailserver fail2ban-client status
    $C exec mailserver cat /tmp/docker-mailserver/sender-login.map
    $C logs mailserver | grep -i 'from_owner\|lua.*error'      # nothing

1. Grant a mailbox to an admin, set a password: the login shows up in `postfix-accounts.cf`.
2. Log in from outside: IMAPS 993, SMTP 465 and 587
   (`swaks --server mail.<domain> --port 465 --tls-on-connect --auth-user <login> ...`).
3. Mail from outside arrives at the login address and at an alias.
4. Mail to an outside address has DKIM and SPF passing (`Authentication-Results`).
5. `swaks --from <other>@<domain>`: `553 5.7.1`. `swaks --from <login> --header 'From: security@<domain>'`:
   `From address not owned by login`. `--from <alias>` with the same header address: accepted.
6. Site mail (`app@` as `noreply@`) still goes out: password reset to an allowlisted address.
7. 7 failed logins from an outside IP: `fail2ban-client status dovecot` lists that IP and no `172.` address,
   `grep 'rip=' /srv/hackorum/data/mail-logs/mail.log` shows public addresses.
   A private address there means docker hides the client: set `mail_fail2ban_enabled: false` and fix that first.
8. Webmail: log in, send, receive. `ls -l /srv/hackorum/data/roundcube/` has `sqlite.db`.
9. Add an alias, `/admin/imap_sync_states` keeps advancing (ingestion survives the reload).
10. After the nightly restore: admin mailboxes are rendered, a non-admin one granted on prod is not.
11. Quota 1 MB, send 2 MB: rejected, ingestion unaffected.
12. `receiver@` in a mail client and the webmail, read a few mails, ingestion keeps going.
13. `mail_user_rate_limit: 3` on staging: the 4th recipient within the hour gets a 4xx, `app@` does not.
14. Move `sender-login.map` away: a mailbox login cannot send, a password reset mail still goes out.
    `rails mail:render` in `jobs` puts it back.
15. A few mails from outside to an address that does not exist: `fail2ban-client status postfix` stays empty
    (rejected recipients must not ban, list servers hit removed addresses).

On prod after cutover, once the first hourly snapshot exists: `restic snapshots --tag nightly --latest 1` and
`restic snapshots --tag mail-hourly --latest 1` both answer, the two `forget --dry-run` calls (see Backups) list only
their own tag, and one `restore.yml` drill on staging from `hackorum.dev` goes through (it used to pick the hourly
snapshot as `latest`, which has no dumps).

### Notes

- Staging INBOX autoexpunges after 30 days (`dovecot.cf`). Prod keeps everything.
- `receiver@` can be opened in a mail client (IMAPS 993) or the webmail with `receiver_password`.
  Never with client-side filters: the worker only ingests what stays in INBOX (or is in Junk with a valid mark for a list we import).
  Folders also via doveadm in the mailserver container
  (`docker compose -f /srv/hackorum/compose/compose.yml exec mailserver ...`):
  `doveadm mailbox status -u receiver@<domain> messages '*'`,
  `doveadm fetch -u receiver@<domain> 'uid hdr.from hdr.subject' mailbox Junk all`,
  `doveadm move -u receiver@<domain> INBOX mailbox Junk uid <uid>`.
- Message size limit 50 MB (`POSTFIX_MESSAGE_SIZE_LIMIT`, DMS also uses it for the Dovecot quota_mail_size).
- `dovecot.cf` sets `ssl = yes` and `auth_allow_cleartext = yes` for imap_worker_local (plain IMAP on 143
  inside the compose network, not published). Dovecot 2.4 with DMS 17's `ssl = required` would refuse it.
- First boot logs `chgrp/chmod: cannot access .../spool-postfix/{maildrop,public}`: DMS permission fixup
  running before it creates the empty state dirs. Harmless, gone after the first restart.
- postfix_exporter mounts `data/mail-state/spool-postfix` (showq socket is `public/showq`) and `data/mail-logs`.

## Backups

Role `backup`: restic over sftp to a Hetzner Storage Box. Repo `sftp:storagebox:hackorum-restic` (relative: inside the Storage Box home dir, its root is not writable), config in
`/srv/platform/restic/restic.env` (0600), restic cache on the HDD (`/srv/bulk/restic-cache`).

### Storage Box setup (once)

1. Order the box in Robot, enable SSH support. Either use the main user or add a sub-account with its own
   directory (preferred, vault `storagebox_user` is then `uNNNNNN-subN`).
2. `ssh-keygen -t ed25519 -N '' -f storagebox_key`, upload the public half:
   `cat storagebox_key.pub | ssh-copy-id -p 23 -s -i /dev/stdin <user>@<user>.your-storagebox.de`
   (or paste it into the sub-account's authorized keys in Robot).
3. Vault (`inventory/group_vars/<env>/vault.yml`): `vault_storagebox_user`, `vault_storagebox_host`
   (`<user>.your-storagebox.de`), `vault_storagebox_ssh_private_key` (the private half), `vault_restic_password`.
   Staging and prod use the same repo and the same password.

The role writes `/root/.ssh/storagebox`, a `Host storagebox` block into `/root/.ssh/config`, and runs
`restic init` if `restic cat config` fails. Keep the restic password somewhere outside the repo too:
without it the backups are unreadable.

### healthchecks.io checks

Create the checks and put the ping URLs (no trailing slash) into the vault:
- `vault_healthchecks_backup_url`: period 1 day, grace 3 hours (nightly at 02:00 + up to 5 min delay).
- `vault_healthchecks_restore_url`: period 2 days, grace 3 hours (staging restore: Mon-Sat 04:00, Sundays are the wipe drill or nothing).
- `vault_healthchecks_monthly_url`: period 1 day, grace 3 hours (daily at 05:00).
- `vault_healthchecks_mail_backup_url` (optional, prod): period 1 hour, grace 1 hour.

Scripts ping `<url>/start`, `<url>` on success and `<url>/fail` on failure.

### What runs when

Timers exist on both envs but are enabled only if `backup_enabled` (staging false, prod false until the cutover night, true after).
`orchestrator_hold: true` keeps the `orchestrator` service defined but out of `up -d`, `hackorum.service` and `restore.sh`.
`docker compose run --rm -l autoheal=false orchestrator <cmd>` still works.
- `hackorum-backup.timer`: daily 02:00 (+ up to 5 min). `backup.sh`: `pg_dump -Fc -Z0` of `hackorum` and `umami`
  into `<dumps root>/daily`, `restic backup` (dumps, mail, dms, compose dirs, caddy/grafana/prometheus data,
  roundcube data, without mail-logs), `restic forget --tag nightly --keep-daily 14 --keep-weekly 8 --keep-monthly 12 --prune`
  on Sundays, writes `/srv/platform/textfile/backup.prom` (`hackorum_backup_*`).
- `hackorum-mail-backup.timer`: hourly at :30. `mail_backup.sh`: `restic backup --tag mail-hourly` of the maildirs,
  `restic forget --tag mail-hourly --keep-last 24` (no prune, the Sunday run does that), writes `mail_backup.prom`.
  `MailBackupStale` fires after 3 hours without a success (restic exit 3, files that vanished in the live maildir,
  counts as success). The two `forget` calls are limited to their own tag:
  check once with `--dry-run` that neither lists a snapshot of the other.
- `hackorum-restic-check.timer`: Saturday 03:00, `restic_check.sh` (`restic check --read-data-subset=10%`); a failure
  pings `vault_healthchecks_backup_url/fail`, so it shows up on the backup check.
- `hackorum-monthly-dumps.timer`: daily 05:00, public/private SQL dumps into `<dumps root>/public` and
  `<dumps root>/private` (public is served on `dumps_host`). One set per month, each run replaces the current one.
  The nightly restic backup skips the set of the current month, it is added once the month is over.
  What is public is listed in `db/public_dump/list.txt` (see `deploy/README.md`), the script reads it from the image
  that is deployed. A migration that changes a table waits for the running dump, or makes it fail,
  and queries of the site on this table wait behind it: do not deploy one around 05:00.

Manual run and inspection:

    sudo systemctl start hackorum-backup.service
    sudo journalctl -u hackorum-backup.service -e
    cat /srv/platform/textfile/backup.prom
    sudo bash -c 'set -a; . /srv/platform/restic/restic.env; restic snapshots'

On a staging with `restic_read_only: false` (timers off) a manual `sudo /srv/platform/restic/backup.sh` adds a staging-host snapshot and writes
`backup.prom`, which nothing refreshes there: `BackupStale` fires 26h later. Remove it after the test
(`sudo rm /srv/platform/textfile/backup.prom`) or run `site.yml --tags backup`: the role deletes `backup.prom` where
`backup_enabled` is false and `restore.prom` where `restore_enabled` is false.

### Read-only access (staging)

Staging sets `restic_read_only: true`: it only restores.
Once its vault has the read-only sub-account below (cutover phase 4), a bug or a compromised staging host cannot damage prod's backups.
Every restore on it runs with `--no-lock`, because restic writes a lock file even for reads and that fails on a read-only repo.
`restic_read_only` and `backup_enabled` exclude each other, and the role never runs `restic init` on such a host.
1. Robot > Storage Box > sub-accounts: new sub-account, base directory = the directory that holds `hackorum-restic` (the home of the account prod uses), read-only on, SSH on, its own new ed25519 key.
2. Staging vault: `vault_storagebox_user` and `vault_storagebox_ssh_private_key` of that sub-account.
3. If prod uses the main user, the sub-account sees the repo under another path: set `restic_repository` in the staging vars.

What read-only means:
- restores only, `backup.sh` cannot run on staging
- without locks, a restore that overlaps the Sunday 02:00 prune can fail, rerun it
- the manual `backup.sh` paragraph in "What runs when" does not apply to a read-only staging

### Old prod pusher (temporary, until cutover)

So staging can restore prod data before cutover, `infra/scripts/oldprod-push-dump.sh` runs on the old server and
pushes a nightly dump into the same repo with `--host oldprod` (staging's `backup_source_host: oldprod` matches;
switch it to `hackorum.dev` after cutover and remove the cron).
1. Check free disk space on the old box first. A `-Z0` dump of the 24GB DB may be larger than the DB. The script
   keeps one dump at a time under `/srv/bulk/hackorum/dumps/daily` and deletes it after the push.
2. Install restic >= 0.16 (`restic version`; `--retry-lock` needs 0.16, repo format v2 needs 0.14; old distro packages
   are older, then take the static binary from the GitHub release), copy the storagebox key to `/root/.ssh/storagebox`,
   add the `Host storagebox` block to `/root/.ssh/config`, create `/root/oldprod-restic.env` (0600) with
   `RESTIC_REPOSITORY` and `RESTIC_PASSWORD`.
3. Install the script as `/root/oldprod-push-dump.sh` (set `OLD_DEPLOY_DIR` if the checkout is not
   `/root/hackorum/deploy`), run once by hand, confirm with `restic snapshots --host oldprod`.
4. Cron: `0 2 * * * /root/oldprod-push-dump.sh >> /var/log/oldprod-push-dump.log 2>&1`.
Sundays it also prunes its own snapshots (`--keep-daily 7`); nothing else prunes before cutover.

The old public monthly dumps are not in restic, "Prod cutover" phase 2 step 15 copies them.

## Restore (new box from zero)

1. `ansible-playbook -i inventory/<env>.yml playbooks/bootstrap.yml -u root`
2. DNS first: point the A records of `app_host`, `mail_host`, `grafana_host`, `metrics_host` (prod also `umami_host`,
   `dumps_host` and the `app_host_redirects` hosts, staging `mailpit_host`) at the new box BEFORE
   `platform.yml`/`site.yml`. Caddy needs them for the certificates, and `site.yml` waits at most 5 min for the `mail_host` cert, then fails.
   Let's Encrypt rate limits (5 certs per week for the same name) are why restic keeps `data/caddy` (prod snapshots
   only, staging takes no backups). When rebuilding prod more than once a week, put the old certs back before
   `platform.yml`:

       ansible-playbook -i inventory/prod.yml playbooks/platform.yml --tags base   # installs restic
       ansible-playbook -i inventory/prod.yml playbooks/site.yml --tags backup     # restic.env, storage box key
       sudo bash -c 'set -a; . /srv/platform/restic/restic.env; restic restore latest --host hackorum.dev --tag nightly --target / --include /srv/platform/data/caddy'

3. `platform.yml`, then `site.yml -e image_tag=<sha>` (the backup role needs the storage box key and restic password in the vault;
   it finds the existing repo, no init).
   On prod run `site.yml` with `-e backup_enabled=false` until the restore is done: the hourly mail backup would
   otherwise snapshot the empty new maildir within the hour, and that would be the newest mail snapshot.
4. `ansible-playbook -i inventory/prod.yml playbooks/restore.yml -e from_host=hackorum.dev -e confirm_restore=hackorum.dev`
   (optionally `-e snapshot=<id>`; with a snapshot id `from_host` is not needed). On prod this also restores
   the maildirs and `dms` (mail identity, DKIM keys); on staging it does not (`RESTORE_MAIL=0`, staging keeps its own).
   `latest` is the newest `nightly` snapshot. The maildirs come from the newest snapshot that has them, normally
   an hourly one; `-e mail_snapshot=<id>` picks another (`restic snapshots --tag mail-hourly`). With `-e snapshot=<id>`
   and no `mail_snapshot` they come from that snapshot.
   `-e restore_mail=0|1` overrides that. Run it right after `site.yml`: the prod backup timer is on from then, and a
   02:00 run in between makes the empty new DB the latest `hackorum.dev` snapshot (then use `-e snapshot=<id>` of the
   last good one).
   The playbook drops the live databases, so prod refuses to run without `confirm_restore`.
   Staging needs none.
5. The run ends with `restore ok from <host> (<snapshot>) in <N>s`. Then the mail checks (Mail > Checks).

`restore.sh` stops the app services the compose file has (web, jobs, imap_worker_local, umami, orchestrator on prod),
restores the latest dumps from `<dumps root>/daily`, drops and recreates all databases with their roles, loads the
dumps as `hackorum_app` and `umami`, runs `db:prepare`, on staging `staging:sanitize` and a receiver INBOX purge,
starts everything, waits for `/up`,
runs `mail:render` in `jobs` (the restored DB has other mailboxes than the files on disk),
writes `/srv/platform/textfile/restore.prom` and pings `vault_healthchecks_restore_url`.
While it runs, an Alertmanager silence (3h, expired at the end, best effort) mutes `SiteProbeFailing`, `TargetDown`,
`SmtpBannerDown`, `MailTlsPortDown`, `WebmailDown` and `ImapWorkerIdle`. `RestoreDrill*` alerts are never silenced.
Without the maildir (`RESTORE_MAIL=0`) all IMAP positions and failure records are cleared, so the worker walks the maildir from UID 1 (Message-ID dedup).
With `RESTORE_MAIL=1` a snapshot without maildir or `dms` fails before anything is stopped.

## Staging drills

- Nightly restore: `hackorum-restore.timer`, Mon-Sat 04:00 local, on staging only (`restore_enabled`). It runs
  `restore.sh --from-host <backup_source_host>` (`oldprod` until cutover, then `hackorum.dev`). Reboots are at 06:30
  (`unattended_reboot_time`) so they do not cut a restore.
- Sunday wipe drill: `staging-wipe.yml` (03:00 UTC) dispatches Deploy with `scope=wipe`, which runs `wipe.yml`:
  guard (staging only, `confirm_wipe` = inventory hostname), marker file, stop `hackorum.service`,
  `docker compose down -v --rmi all`, fail if a `hackorum` project container is still there, keep the DKIM key (Mail >
  DKIM key), delete `/srv/hackorum` (dumps on the HDD, platform stack and Grafana stay), DKIM key back,
  re-apply the `hackorum` and `backup` roles, `restore.sh`. The marker makes the timer skip if it fires within 6 hours.
  Runs only when the repo variable `STAGING_WIPE_DRILL` is `true`.
- Metrics: `hackorum_restore_last_status`, `_last_run_timestamp_seconds`, `_duration_seconds` (textfile
  `restore.prom`). Alerts `RestoreDrillFailed` (status != 0) and `RestoreDrillStale` (no run for 50h).
  Healthchecks: `vault_healthchecks_restore_url`.
- `RestoreDrillFailed`: `sudo journalctl -u hackorum-restore -e` (the last line says `restore failed at: <command>`).
  The app layer may be half restored; just fix the cause and re-run `restore.yml`. For a wipe drill the log is in the
  Deploy workflow run.

### First app-layer run (staging)

In this order:
1. Old prod's umami must not be newer than the pinned `images_app.umami` (umami migrations are forward-only, a newer
   dump breaks the older umami). In the old `deploy/` dir: `docker compose exec umami grep -m1 '"version"' /app/package.json`.
2. Old-prod pusher installed and one `oldprod` snapshot in the repo (Backups > Old prod pusher). Staging has
   `restore_enabled: true`, so the first `site.yml` enables the 04:00 restore timer; until the snapshot exists every
   run fails (`RestoreDrillFailed`, restore healthcheck).
3. Google Cloud console, OAuth client of `google_client_id`: add the redirect URI
   `https://staging.hackorum.dev/auth/google_oauth2/callback`, else Google login on staging fails (redirect_uri_mismatch).
4. DNS (A records, Mail > DNS per env domain), then `site.yml`.
5. Once `/up` answers, expire the 14-day "no app layer yet" silence (Fresh host step 11):

       sudo docker compose -f /srv/platform/compose/compose.yml exec -T alertmanager amtool --alertmanager.url=http://localhost:9093 silence query
       sudo docker compose -f /srv/platform/compose/compose.yml exec -T alertmanager amtool --alertmanager.url=http://localhost:9093 silence expire <id>

6. Subscribe `receiver@` to the lists (Mail > Subscribing). `ImapWorkerIdle` fires until then.
7. First restore by hand:

       ansible-playbook -i inventory/staging.yml playbooks/restore.yml -e from_host=oldprod

   Expect `restore ok ... in Ns` (note N as the baseline), real data on staging, `/admin/imap_sync_states` empty and
   then one `INBOX` row once the worker reconnects, and:

       sudo docker compose -f /srv/hackorum/compose/compose.yml exec db psql -U hackorum_app -d hackorum_production_queue -c 'select count(*) from solid_queue_jobs'

8. The restore timer is on since step 4 (`systemctl list-timers | grep hackorum`). Then the wipe drill:

       ansible-playbook -i inventory/staging.yml playbooks/wipe.yml -e confirm_wipe=staging.hackorum.dev

   Expect `restore ok`, a gap in `up{job="hackorum_web"}`, Grafana up throughout, the same DKIM `.public.dns.txt` as
   before. Then set `STAGING_WIPE_DRILL=true`.

## Bug and feature dashboard rollout

Run in this order with `bin/rails` (on the box: `$DCH exec web bin/rails ...`). Covers the bug dashboard, feature tree and feature dashboard, which reach prod together.

1. Pre-flight, before migrating: the `managed_by` migration stops if people used managed tags
   (classify and triage tags) in active global notes. Find them first and fix or delete the notes:

       SELECT DISTINCT n.topic_id FROM notes n
       JOIN note_tags nt ON nt.note_id = n.id
       JOIN users u ON u.id = n.author_id
       WHERE n.global AND n.deleted_at IS NULL
         AND u.username NOT IN ('hackorum-bot', 'hackorum-triage')
         AND nt.tag IN ('feature','performance','bug','refactor','docs','tests-build','discussion','major','moderate',
           'minor','not-a-bug','enhancement','reproduced','not-reproduced','repro-unclear','repro-not-possible',
           'confirmed-bug','already-fixed','likely-not-a-bug','needs-info','multi-report','impact-high',
           'impact-medium','impact-low','hardening','regression','has-test');

   The migration lists the offending topic ids if it still fails.
   Stop the classify and triage processors (drain their claims) before the deploy and keep them stopped until
   step 9: before `classify:states` every topic looks unclassified to the classify queue and the triage queue
   finds no bug threads; before `feature_groups:apply` new LLM groups have no area parent.
2. `db:migrate` (bug dashboard, feature tree and feature dashboard migrations together)
3. `classify:setup`. The classification dialog fails until this has run.
4. `triage:setup`
5. `classify:states`. Prints how many states it made and every run it skipped as invalid. Report the skipped ones.
6. `triage:publish`, then `bugs:backfill`, then `triage:rescore` (bug states and triage bot notes, then the
   committed impact rating files).
   Keep entries for topics with active triage holds out of the committed rating files.
7. `feature_groups:apply`. Applies all files in `db/data/feature_groups` in order: tree, groups, triaged bugs, area
   pass (each once, repeatable).
8. `classify:sync_notes`. Writes or rewrites one bot note per state (about 28k on dev). Slow, safe to repeat.
9. `bugs:facts` (needs step 5: the bug thread set comes from classification states) and `features:facts[all]`.
   Processors can run again from here.
10. Open `/dashboard/bugs`, `/dashboard/features` and a feature page and check them.

Area pass export (offline): `bin/rails runner script/feature_area_export.rb OUT.jsonl [--since YYYY-MM-DD]`.

## Bot guard

Deploy the Caddy change with `scope=site`. Both the app snippet and the platform fallback drop
`Client-IP`. Rails also ignores it independently. Caddy forwards the connection address in
`X-Forwarded-For` as before.

`BotGuard` (Rack middleware, `app/middleware/bot_guard.rb`) keeps puma threads free for logged-in users when
scrapers flood the site.
Requests admitted through the web guard get a tier:
member (logged in), regular (visitor cookie `hk_v` verified by the browser check), untrusted (everything else).
The check is a small proof of work (`/hk/challenge`, `/hk/verify`), run by an inline script on guest pages and on the busy page.
Crawlers skip it. A verified cookie is valid for 7 days, there is no cookie aging.
`/hk/verify` also flags a UA that verifies from too many IPs, see `verify_ua`.
Crawlers, outdated browsers and UAs seen from too many IPs (clustering) are low priority within untrusted.
With 5 threads per worker the web guard reserves 1 for members. Non-members get at most 4,
untrusted at most 2, low priority at most 1.
A visitor gets at most 2 requests in flight per worker, enforced only while the worker has fewer than 2 free non-member slots (`visitor_cap`).
Over the cap the request gets a fast 503 (`public/503-busy.html`).
The reserve only covers work admitted through the web guard. API v1, the three worker APIs and
`/api/docs` do not take slots. API v1 has its own anonymous and token limits.

Rack::Attack counts these site limits per minute per worker. Members skip the crawler, regular
and login limits. An address means one IPv4 address (including IPv4-mapped IPv6) or one IPv6 /64.

- 120 per regular visitor.
- 30 per address for recognized crawlers and command line clients together (`BOT_GUARD_CRAWLER_RPM`).
- 10 per address across POSTs to create a session, register, verify an address or request a password
  reset. Format suffixes and repeated or trailing slashes count too.
- 30 per address for `/hk/challenge` and `/hk/verify` together (about 15 checks).

### Knobs

Group vars (`all.yml`, override per env in `group_vars/<env>/vars.yml`), rendered into `web.env` by `scope=deploy`:

- `bot_guard_mode`: `"on"` | `"log"` | `"off"`. `log` decides everything and logs `would_shed`/`would_throttle`
  instead of answering 503/429. Keep it quoted, but an unquoted `off` (a YAML boolean) works too.
- `bot_guard_cluster_mode`: same values, `"log"` by default. In `log` clustering only logs `would_flag`.
- `bot_guard_env`: the rest, key without the `BOT_GUARD_` prefix, for example
  `bot_guard_env: { cluster_ips: 12, pow_bits: 18 }`.
  Keys: `reserve` (1), `untrusted` (2), `low` (1), `cluster_window` (s, 60),
  `cluster_ips` (8 per worker), `pow_bits` (15), `verify_ttl` (s, 604800), `visitor_cap` (2),
  `verify_ua` (`on`/`log`/`off`, `on`), `verify_ua_max` (60), `verify_ua_ips` (40), `flag_for` (s, 600), `regular_rpm` (120), `crawler_rpm` (30),
  `min_versions` (`chrome:131,edge:131,firefox:133,safari:18`). Junk values fall back to the default.
  `verify_ua_max`/`verify_ua_ips`: a UA is flagged (for `flag_for`) when, within `cluster_window`, it has more than
  `verify_ua_max` valid verifies from more than `verify_ua_ips` distinct IP buckets, per worker.

### Watching it

    DCH="sudo docker compose -f /srv/hackorum/compose/compose.yml"
    $DCH logs web --since 30m 2>&1 | grep -oE 'bot_guard [a-z_]+ reason=[a-z_]+( tier=[a-z]+)?' | sort | uniq -c
    $DCH logs web --since 30m 2>&1 | grep -E 'bot_guard (would_flag|flagged|unflagged)' | sort | uniq -c | sort -rn | head
    $DCH logs web --since 30m 2>&1 | grep -E 'bot_guard (verify_flagged|would_flag_verify|verify_unflagged)' | sort | uniq -c | sort -rn | head
    $DCH logs web --since 30m 2>&1 | grep -E 'bot_guard would_throttle|rack_attack throttle=site/' | grep -oE 'rule=[^ ]+|throttle=[^ ]+' | sort | uniq -c
    $DCH logs web --since 30m 2>&1 | grep 'bot_guard error'      # must be empty: the guard fails open, but says so here

Grafana dashboard "Bot guard": requests by tier, sheds by reason and tier, UA flags, verifications by result (`ok`, `bad`, `flagged`).
The `reason=visitor_cap` sheds are one visitor hogging a worker, a few are normal.
Alert `BotGuardShedding`: capacity sheds (`*_cap` reasons, `visitor_cap` too) above 1/s for 10 minutes, so an attack is going on.

Emergency off without a deploy (the next deploy renders `web.env` again, so commit `bot_guard_mode: "off"` too):

    sudo sed -i 's/^BOT_GUARD=.*/BOT_GUARD=off/' /srv/hackorum/compose/web.env
    $DCH up -d web

### Rollout of the browser check (2026-12, delete once done)

Deploy with `scope=site`, not `deploy`: the platform role has to copy the updated `bot-guard.json`
(verifications panel). Every guest is unverified until their next page view, so expect a burst of
`/hk/challenge` and `/hk/verify` right after. If `verify_flagged` hits real users, switch the UA check to
log only (`bot_guard_env: { verify_ua: "log" }`) and look at `would_flag_verify`.

### Rollout (2026-12, delete once done)

No staging exists right now, so this goes straight to prod, with the guard `on` from the first deploy
(log mode would let the bots back in). Clustering starts in `log` (the default).
The Caddy UA block (`/srv/platform/caddy/sites/zz-block.caddy`) stays until step 6, `site.yml` does not remove it.

1. Optional local smoke test: `BOT_GUARD=on RAILS_MAX_THREADS=5 bin/dev`, browse logged out (`hk_v` cookie appears),
   then hit a slow page from many parallel cookieless clients and keep browsing logged in:

       seq 200 | xargs -P 30 -I{} curl -s -o /dev/null -w '%{http_code}\n' 'http://localhost:3000/dashboard/bugs?x={}' | sort | uniq -c

   Expect a mix of 200, 503 and 429 (curl counts as a crawler: low priority, 30/min), while the logged-in browser
   stays fast.
2. Push main, wait for "Docker Build" on the head commit, note the full sha.
3. On the box, before deploying, note what runs now (the rollback target):

       grep IMAGE_TAG /srv/hackorum/compose/.env
       $DCH exec db psql -U hackorum_app -d hackorum -c 'show max_connections'     # 100

4. Deploy with `scope=site`, not `deploy` (Actions -> Deploy, environment `prod`, `image_tag=<sha>`).
   `scope=deploy` would not render `postgresql.conf`, the Prometheus rule or the dashboard.
   What happens:
   - platform role: `app.yml` rule copied, Prometheus HUP; `bot-guard.json` copied, Grafana restart.
   - hackorum role: `web.env` gets `RAILS_MAX_THREADS=5`, `BOT_GUARD=on`, `BOT_GUARD_CLUSTER=log`;
     `postgresql.conf` gets `max_connections = 200`, so the db container is recreated
     (`--force-recreate db`). The site errors for the seconds the db restarts, do it at a quiet hour.
   - then `db:prepare` (no migrations in this change), web/jobs restart, wait for `/up`.
5. Checks right after:

       $DCH exec db psql -U hackorum_app -d hackorum -c 'show max_connections'     # 200
       $DCH exec web env | grep -E '^(BOT_GUARD|RAILS_MAX_THREADS)'
       $DCH exec web bundle exec pumactl -C unix://tmp/pumactl.sock stats | grep -o '"max_threads":[0-9]*' | sort -u   # 5
       curl -s -D - -o /dev/null https://hackorum.dev/ | grep -i '^set-cookie: hk_v='
       curl -s -D - -o /dev/null 'https://hackorum.dev/dashboard/bugs?x=1' | grep -i '^x-robots-tag'      # noindex, nofollow
       curl -s https://hackorum.dev/robots.txt | grep Crawl-delay
       curl -s -o /dev/null -w '%{http_code}\n' -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 Safari/537.36' https://hackorum.dev/   # 406
       sudo docker compose -f /srv/platform/compose/compose.yml exec prometheus promtool check rules /etc/prometheus/rules/app.yml

   Prometheus UI `/prometheus/rules` lists `BotGuardShedding`, `hackorum_bot_guard_requests_total` has data,
   the "Bot guard" dashboard shows up in Grafana.
   Postgres connections stay well below 200 (`sum(pg_stat_activity_count)`), the existing 80% alert covers it.
   Browse logged out and logged in, nothing should look different.
6. The first hours, ideally including a bot wave, with the commands in "Watching it":
   - `bot_guard error`: must be empty.
   - `shed` lines with `tier=untrusted` and a normal looking UA outside a bot wave mean real first-time visitors
     get the busy page: raise `untrusted` (`bot_guard_env: { untrusted: 3 }`), or emergency off if it is bad.
   - `shed` lines with `tier=regular` must be rare.
   - `rack_attack throttle=site/regular` with real looking traffic: raise `regular_rpm`.
   - in a bot wave: `shed` lines pile up, the alert may fire, the site stays usable logged in.
   Once a wave was handled, remove the Caddy UA block and watch the next one:

       sudo rm /srv/platform/caddy/sites/zz-block.caddy
       sudo docker compose -f /srv/platform/compose/compose.yml exec -T caddy caddy reload --config /etc/caddy/Caddyfile

7. Clustering, after a few days of `would_flag` data: a real browser UA must never show up there
   (the 2026-12 bots used ~160 IPs per minute per UA, about 40 per worker).
   If the threshold of 8 IPs per worker per minute looks right, set `bot_guard_cluster_mode: "on"` in prod vars,
   otherwise also `bot_guard_env: { cluster_ips: <n> }`. Commit, push, `scope=deploy`.

Rollback:
- Guard misbehaves: emergency off (above), then commit `bot_guard_mode: "off"`, or `"log"` to keep watching.
- Whole change: deploy the old `IMAGE_TAG` from step 3 with `scope=deploy`.
  `max_connections = 200` and 5 threads are fine with the old image, no need to revert them.

## Prod cutover (temporary, delete after phase 4)

The new box (today staging) becomes prod and takes over mail first, one night moves the DB and the web traffic, some days later the CX43 is rebuilt as staging.
Step numbers are kept stable on purpose, gaps and step 0 are intended.

Must not happen:
- Two orchestrators working on the fork at the same time.
- Staging automation (auto deploy, wipe drill, restore timer) acting on the box after it is prod.
- A restore dropping the live prod DB by accident.
- Bounces to the list servers. pglister drops subscribers that bounce.
- Users writing to old prod after the final dump.
- A backup of a placeholder DB becoming the latest `hackorum.dev` snapshot.

Shorthands, set in every shell (local in `infra/ansible`, and on the box):

    BOX=deploy@213.239.196.125
    OLD=root@65.108.150.19
    ANS="ansible-playbook -i inventory/prod.yml"
    TAG=<sha pinned in phase 0 step 1>
    DCH="sudo docker compose -f /srv/hackorum/compose/compose.yml"
    DCP="sudo docker compose -f /srv/platform/compose/compose.yml"
    CUT=~/hackorum-cutover

Local files of this runbook go to `$CUT`, outside the checkout: they hold secrets and private keys.

    mkdir -p -m 700 $CUT

"On the box" is `ssh $BOX`.
"On the old box" is `ssh $OLD`, then `cd /root/hackorum/deploy` (the old checkout).
`$ANS` and `git` run locally in `infra/ansible`.
restic on the box is written `restic <args>` below and means:

    sudo bash -c 'set -a; . /srv/platform/restic/restic.env; restic <args>'

`<POSTGRES_USER>` on the old box is `POSTGRES_USER` in `/root/hackorum/deploy/.env`, `postgres` if it is not set.

### Phase 0: prep

No user impact.
Everything here is done before phase 1 starts.

1. Repo changes on main and deployed on staging.
   Push main and wait until the Docker Build run of that sha is done, before that the image tag does not exist.
   Then Actions > Deploy > Run workflow, environment `staging`, scope `site` (compose and templates changed, `scope=deploy` is not enough).
   Then one timer restore and one manual run of Actions > Staging wipe drill.
   Timer restore passed: on the box `cat /srv/platform/textfile/restore.prom` shows `hackorum_restore_last_status{host="staging"} 0`.
   After both, on the box (proves `web` and `jobs` share the bundle dir):

       $DCH exec -T jobs sh -c 'echo x > /lineage-bundles/probe' && $DCH exec -T web rm /lineage-bundles/probe

   Infra boot and Infra lint are green on that sha.
   The sha of that image is the one prod gets, every prod run pins it.
   Read it right after the drills, it is `TAG` from here:

       ssh $BOX "sudo sed -n 's/^IMAGE_TAG=//p' /srv/hackorum/compose/.env"

   Freeze from here until phase 4: no deploy to old prod, and no change under `infra/` or `.github/workflows/` on main other than the commits this runbook asks for (vault, inventory, holds off, phase 4).
   App changes can merge but do not reach prod: every prod run pins `TAG`.
   Old prod must not run anything newer than `TAG` (its dump would have a newer schema than the code).
   On the old box, the sha it runs is `<old sha>`:

       git -C /root/hackorum rev-parse HEAD

   Locally, has to print `ok`:

       git merge-base --is-ancestor <old sha> $TAG && echo ok

   Lineage with a real claim, only if the staging vault has `lineage_api_token`.
   Otherwise it is done in phase 1 step 10.
   On the box (the site is behind basic auth, so straight to puma), with `T=<lineage_api_token of the staging vault>`:

       curl -s -H 'X-Forwarded-Proto: https' -H "Authorization: Bearer $T" -d worker=cutover-check http://127.0.0.1:3000/api/lineage/claims

   Then bundle and release as in phase 1 step 10, against `http://127.0.0.1:3000` with the same two headers.
2. Prod vault gets real values: `ansible-vault edit inventory/group_vars/prod/vault.yml` (keys are `vault_` prefixed).
   - `deploy_ssh_public_keys`: your key and the GitHub prod deploy key.
     The list is exclusive and root login is off, a wrong list locks everybody out (way back: Hetzner rescue).
   - copied from old `deploy/.env`: `rails_master_key`, `secret_key_base` (same value keeps sessions alive), `umami_app_secret`, `umami_hash_salt`, `umami_website_id`, `google_client_id`, `google_client_secret`, `hackorum_github_token`, `lineage_api_token`, and the CI deploy key file as `ci_deploy_ssh_private_key`
   - new: `postgres_password`, `umami_db_password`, `receiver_password` (20+), `app_smtp_password`, `roundcube_des_key` (24), `grafana_admin_password`, `metrics_basic_auth_hash`
   - same as staging: `restic_password`, `storagebox_*`, Telegram
   - `acme_email`: the Let's Encrypt account, and where `postmaster@` and `dmarc@` forward to
   - own healthchecks.io checks: watchdog, backup, monthly, mail backup, and restore.
     `restore.sh` pings the restore check on prod too, in the rehearsal and on the night; no schedule on that check.
   - `other_host_metrics_password` and `metrics_basic_auth_hash` have to pair up with the staging vault

   Commit and push the vault: the GitHub `prod` environment runs from the repo.
3. GitHub: `prod` environment with `SSH_PRIVATE_KEY`, `SSH_KNOWN_HOSTS` (`ssh-keyscan 213.239.196.125`), `ANSIBLE_VAULT_PASSWORD`, required reviewer, branch `main` (see "GitHub deploy workflow").
   Repo variables `STAGING_AUTO_DEPLOY` and `STAGING_WIPE_DRILL` go to `false` at any point of phase 0 (commands at the end of phase 0).
   The drills of step 1 are manual dispatches and do not need them, the variables gate only the scheduled and automatic runs.
   With the box IP still in `inventory/staging.yml`, the Sunday drill would delete `/srv/hackorum` on the promoted box and every push would redeploy it with the staging env.
   The dummy IP of phase 1 step 3 is the second lock.
4. DNS: TTL 300 on `hackorum.dev`, `www`, `mail`, `umami`, `dumps`.
   At least a day ahead.
5. Old box, outbound port 25 (open check):

       nc -vz -w 5 gmail-smtp-in.l.google.com 25

   Hetzner Cloud blocks it by default and old prod never needed it.
   If blocked, send the unblock request now, staging on the CX43 needs it.
6. Unsubscribe `receiver@staging.hackorum.dev` from the lists (pglister web form).
   Otherwise its list mail bounces at the box for a week.
7. Downtime (open check), note the two durations.
   Pusher run: 02:00 to the `pushed <time>` line in `/var/log/oldprod-push-dump.log` on the old box.
   Restore: `hackorum_restore_duration_seconds` in `/srv/platform/textfile/restore.prom` on staging.
   Their sum plus about 20 minutes is the downtime to announce.
8. Pick the night.
   Step 5 of the night must not run on a Sunday by the clock: the pusher prunes when `date +%u` says Sunday, so a Saturday night that reaches step 5 after midnight is out.
   Done before 02:00 (nightly backup).
   Announce it out of band, the app has no banner.
9. Old box: settle 2 open checks, then prepare the two Caddy files next to the live one.

       cd /root/hackorum/deploy && cp Caddyfile Caddyfile.orig
       grep -n www Caddyfile                                  # no hit: leave www out of both files below
       docker compose exec caddy ls /data/caddy/certificates  # issuer dirs, for phase 1 step 5

   `Caddyfile.maint` is `Caddyfile.orig` with the `hackorum.dev` site (and `www`) replaced by:

       hackorum.dev {
       	header Retry-After 3600
       	respond "hackorum.dev is moving to a new server, back within the hour." 503
       }

   If `www` sits in the same site address as `hackorum.dev`, keep it there: `hackorum.dev, www.hackorum.dev {`.
   If `www` has a site of its own, it gets the same block with `www.hackorum.dev` as the address.
   `Caddyfile.proxy` is `Caddyfile.orig` with the sites of `hackorum.dev`, `umami.hackorum.dev`, `dumps.hackorum.dev` replaced by one block each of this shape (name literal in both places), and `www` by `redir https://hackorum.dev{uri} permanent`:

       hackorum.dev {
       	reverse_proxy https://213.239.196.125 {
       		transport http {
       			tls_server_name hackorum.dev
       			response_header_timeout 60s
       		}
       	}
       	log {
       		output stdout
       	}
       }

   Each of the 3 blocks and the `www` redirect keeps the `log` block of the site it replaces (`log { output stdout }` above is the one of `deploy/Caddyfile.example`).
   Without it Caddy writes no access log and the phase 3 traffic check always reads 0.
   Without seeded certificates (phase 1 step 5) `Caddyfile.proxy` is only switched on after the box has its own, see phase 2 steps 11 and 12.
   Validate both in the running container:

       for f in maint proxy; do docker compose cp Caddyfile.$f caddy:/tmp/c && docker compose exec caddy caddy validate --config /tmp/c --adapter caddyfile; done

   Switching is always `cat Caddyfile.<x> > Caddyfile && docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile`.
   `cat >` keeps the inode, an editor or `mv` replaces the file and the single-file bind mount keeps showing the old one.
   One no-op switch now proves the mechanism, the site still answers 200 afterwards:

       cat Caddyfile.orig > Caddyfile && docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
       curl -s -o /dev/null -w '%{http_code}\n' https://hackorum.dev/up

   The new Caddy does not trust the old box as a proxy, so proxied clients share one IP for the anonymous API limit (60/min) until their DNS catches up.
   The same for the Rails limits: login 10 per 3 minutes, registration and password reset 5 per hour.
   Accepted, it is minutes.

Any time in phase 0, at the latest as its last step:

    gh variable set STAGING_AUTO_DEPLOY --body false
    gh variable set STAGING_WIPE_DRILL --body false

### Phase 1: the box becomes prod, mail first

Daytime.
Old prod is not touched except for its unused mailserver.
From here there is no staging until phase 4.

0. Locally, `gh variable list | grep STAGING_` shows `false` twice.
   Stop if not.
1. Old box: `docker compose stop mailserver imap_worker_local`.
   It would accept mail from senders with stale DNS into a maildir nobody reads.
   A closed port makes them retry.
2. healthchecks.io: pause the staging checks.
   The prod silence for `SiteProbeFailing{site="staging"}` comes in step 6 (the probe of the other site is always on).
   On the box:

       sudo systemctl disable --now hackorum-restore.timer
       sudo systemctl stop hackorum.service platform.service

   Port 25 is closed from here: the staging config would answer 5xx for `@hackorum.dev`.
3. On the box, both stacks down and their dirs gone (images can stay):

       $DCH down -v --remove-orphans; $DCP down -v --remove-orphans
       sudo docker ps -a                                       # empty
       sudo rm -rf /srv/hackorum /srv/platform /srv/bulk/hackorum /srv/bulk/logs
       sudo rm -f /etc/systemd/system/hackorum-restore.service && sudo systemctl daemon-reload

   The restore unit carries `--from-host oldprod` and nothing may start it on prod.
   Then the inventory commit, these two files in full, commit `Inventory: box is prod`, push.
   From then the Deploy workflow cannot reach a staging host.

       # inventory/prod.yml
       all:
         children:
           prod:
             hosts:
               hackorum.dev:
                 ansible_host: 213.239.196.125
                 ansible_user: deploy
                 bulk_device: LABEL=bulk   # 12TB HDD, formatted by hand (README); omit on hosts without one
                 puma_workers: 4
                 pg_ram_gb: 24

       # inventory/staging.yml
       all:
         children:
           staging:
             hosts:
               staging.hackorum.dev:
                 ansible_host: 203.0.113.10   # no staging host until the CX43 is rebuilt
                 ansible_user: deploy
                 puma_workers: 2
                 pg_ram_gb: 4

4. DNS (Namecheap):
   - `mail.hackorum.dev` A to `213.239.196.125` (this is the MX move)
   - new A records `grafana.`, `metrics.`, `webmail.hackorum.dev` to `213.239.196.125`
   - the three SRV records of "Mail > DNS per env domain"
   - SPF becomes `v=spf1 mx include:mailgun.org ~all`
   - Robot: PTR of the box to `mail.hackorum.dev`

   The staging records stay as they are until phase 4.
   Wait until `dig +short mail.hackorum.dev @1.1.1.1` prints `213.239.196.125`: `site.yml` waits only 5 minutes for the mail certificate.
5. Certificates from old Caddy (open check), locally.
   If the phase 0 step 9 grep showed that old Caddy serves `www`, add `*/www.hackorum.dev` to the tar list.
   Only then: a glob without a match makes tar exit non-zero.

       ssh $OLD "cd /root/hackorum/deploy && docker compose exec -T caddy sh -c 'cd /data/caddy/certificates && tar cf - */hackorum.dev */umami.hackorum.dev */dumps.hackorum.dev'" > $CUT/certs.tar
       tar tf $CUT/certs.tar               # <issuer dir>/<host>/<host>.crt, .key, .json for the 3 hosts
       ssh $BOX "sudo mkdir -p /srv/platform/data/caddy/caddy/certificates && sudo tar xf - -C /srv/platform/data/caddy/caddy/certificates" < $CUT/certs.tar
       rm $CUT/certs.tar                   # private keys

   `mail.hackorum.dev` is not copied, the box gets its own from Let's Encrypt.
   Seeding worked when both hold: after step 6 `$DCP logs caddy | grep -i obtain` on the box shows no order for the 3 hosts, and the `--resolve` curl of step 10 answers 200 (curl verifies the certificate).
   If the tar fails or one of the two does not hold, the night is unseeded: the box has no certificate for `hackorum.dev`, `umami.` and `dumps.` until their A records point at it, and the TLS handshake itself fails.
   Every later step that talks TLS to these 3 hosts has a seeded and an unseeded variant, marked as such.
6. Keep one ssh session to the box open until `ssh $BOX true` works from a new terminal after `platform.yml` (it rewrites `authorized_keys` from the prod vault).

       $ANS playbooks/platform.yml
       $ANS playbooks/site.yml -e image_tag=$TAG

   Checks right after, on the box:
   - ssh still works
   - `systemctl list-timers --all | grep hackorum`: no timer has a next run, so no backup and no restore timer is active
   - `$DCH ps --format '{{.Service}}' | grep -c orchestrator` is 0
   - `ls /etc/systemd/system/hackorum-restore.service` fails (re-check, the role must not bring it back)
   - Prometheus targets up, a test alert reaches Telegram, prod watchdog check green ("Fresh host" step 10)

   Failing certificate orders for `www.hackorum.dev` in the caddy log are expected until the night when it was not seeded: its A record still points at the old box.
   Unseeded: the same for `hackorum.dev`, `umami.` and `dumps.`.

   Silence for the probe of the missing staging:

       $DCP exec -T alertmanager amtool --alertmanager.url=http://localhost:9093 silence add alertname=SiteProbeFailing site=staging --duration=720h --author=cutover --comment="no staging until the CX43 is rebuilt"

7. DNS: `prod._domainkey.hackorum.dev` TXT, the content of:

       ssh $BOX sudo cat /srv/hackorum/dms/config/rspamd/dkim/hackorum.dev-prod.public.dns.txt

   Add `mailto:dmarc@hackorum.dev` to the DMARC `rua`, `p=none` stays.
8. Mail checks of "Mail > Checks" with domain `hackorum.dev`: inbound `swaks` to `receiver@hackorum.dev`, outbound test mail with `dkim=pass header.d=hackorum.dev` and `spf=pass`.
   Ports 465/587/993 and webmail as in "Mailbox checks" steps 2 and 8, logged in as `receiver@hackorum.dev` (no other mailbox exists yet).
9. Subscribe `receiver@hackorum.dev` to the lists the Gmail account has ("Mail > Subscribing to the lists").
   Confirmations land in the maildir.
   Note the UTC time after the last confirmation, it is `<step 9 time>` in step 13.
10. Rehearsal.
    This is the exact command of the night, run once in daylight.
    Note the duration.
    The nightly drill only ever took the `from_host` branch of `restore.sh`, the explicit id is a different one.
    On the box, the id of last night's oldprod snapshot is `<id>`:

        restic snapshots --host oldprod --tag nightly --latest 1

    Locally:

        $ANS playbooks/restore.yml -e snapshot=<id> -e restore_mail=0 -e confirm_restore=hackorum.dev
        ssh $BOX sudo rm /srv/platform/textfile/restore.prom      # else RestoreDrillStale fires on prod 50h later

    Webmail as in phase 1 step 8, it has its own name and certificate in both variants.
    The copy runs web and jobs as prod.
    That is safe: `UserMailer` is only called from controllers, the recurring jobs are local or read-only imports, the orchestrator is held.

    Seeded, locally and on the old box, both print 200:

        curl -s -o /dev/null -w '%{http_code}\n' --resolve hackorum.dev:443:213.239.196.125 https://hackorum.dev/up

    On the old box this is the exact path `Caddyfile.proxy` takes (old box to box, TLS with verification).
    A TLS error here means the night is unseeded (step 5): go on with the unseeded part below.
    Check the copy with a hosts entry `213.239.196.125 hackorum.dev umami.hackorum.dev dumps.hackorum.dev`: login, topics, `/admin/imap_sync_states` shows `INBOX` walking from 0, umami, dumps.
    Take the hosts entry out after the checks.

    Unseeded: in a second local shell `ssh -N -o ExitOnForwardFailure=yes -L 3999:127.0.0.1:3000 $BOX` (straight to puma, as in phase 0 step 1), then locally, both print 200:

        curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Forwarded-Proto: https' -H 'Host: hackorum.dev' http://127.0.0.1:3999/up
        curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Forwarded-Proto: https' -H 'Host: hackorum.dev' http://127.0.0.1:3999/

    The browser checks (login, topics, `/admin/imap_sync_states`, umami, dumps) are not possible this way.
    They move to the night, right after the box has its certificates (phase 2 step 12, unseeded).

    Lineage, against the copy (rows created here die with the night's restore), with `T=<lineage_api_token>`.
    The claim answers 201 with `run_id` (204 = queue empty, nothing to check), the bundle 202 and within a minute 200, the `DELETE` releases the claim.
    Seeded as below.
    Unseeded the same 3 requests through the tunnel: `http://127.0.0.1:3999` instead of `https://hackorum.dev`, and `-H 'X-Forwarded-Proto: https' -H 'Host: hackorum.dev'` instead of `--resolve hackorum.dev:443:213.239.196.125`.

        curl -s --resolve hackorum.dev:443:213.239.196.125 -H "Authorization: Bearer $T" -d worker=cutover-check https://hackorum.dev/api/lineage/claims
        curl -s -o /dev/null -w '%{http_code}\n' --resolve hackorum.dev:443:213.239.196.125 -H "Authorization: Bearer $T" https://hackorum.dev/api/lineage/claims/<run_id>/bundle
        curl -s -o /dev/null -w '%{http_code}\n' --resolve hackorum.dev:443:213.239.196.125 -H "Authorization: Bearer $T" -X DELETE https://hackorum.dev/api/lineage/claims/<run_id>

11. Locally, a few minutes:

        ssh $BOX "$DCH run --rm -l autoheal=false orchestrator bin/ci-repo-setup"

    Without the label override autoheal kills the one-off mid-fetch (it inherits the heartbeat healthcheck).
12. Optional: old prod sends its transactional mail through the box.
    Real registrations then prove prod outbound before the night.
    `MAIL_FROM` has to be an `@hackorum.dev` address first: `app@` may only send as the domain, anything else gets a 553, and with `deliver_now` that is a 500 on registration and password reset.
    In the old `.env` comment out the `MAIL_FROM` and `SMTP_*` lines, copy those lines from `/srv/hackorum/compose/web_jobs.env` on the box (`mail.hackorum.dev:587`, `app@hackorum.dev`), then `docker compose up -d web`.
    A password reset to yourself right after.
    Revert is the old lines and `docker compose up -d web`.
13. Parallel days: for mail received since step 9, the copy has to hold every `message_id` old prod has (it should have more, Gmail drops some).
    Watch the mail queue and the alerts.
    Old box:

        docker compose exec -T db psql -U <POSTGRES_USER> -d hackorum -Atc "select message_id from messages where created_at > '<step 9 time>' and message_id is not null order by 1" > /root/old.txt

    On the box:

        $DCH exec -T db psql -U hackorum_app -d hackorum -Atc "select message_id from messages where created_at > '<step 9 time>' and message_id is not null order by 1" > ~/new.txt

    Locally, has to print nothing:

        scp $OLD:/root/old.txt $CUT/old.txt && scp $BOX:new.txt $CUT/new.txt
        LC_ALL=C comm -23 <(LC_ALL=C sort $CUT/old.txt) <(LC_ALL=C sort $CUT/new.txt)

### Phase 2: the night

Freeze, on the old box:

1. Comment out the pusher cron (`crontab -e`).
   Pause the external lineage and classify workers before step 2: from there their result uploads get 503.
   They go back on after step 14.
2. Maintenance page for `hackorum.dev` and `www`.
   From here nobody writes.

       cat Caddyfile.maint > Caddyfile && docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile

   `curl -sI https://hackorum.dev/up` answers 503.
   `SiteProbeFailing{site="prod"}` fires from here, expected.
3. `docker compose stop orchestrator imap_worker`
   Old prod still runs nothing newer than `TAG`, as in phase 0 step 1.
   On the old box `git -C /root/hackorum rev-parse HEAD` is `<old sha>`, locally this has to print `ok`:

       git merge-base --is-ancestor <old sha> $TAG && echo ok

4. Wait until Solid Queue has no unfinished job (it runs inside `web`).
   This has to read `0|0|0`, scheduled rows left are lost, look at them before going on:

       docker compose exec -T db psql -U <POSTGRES_USER> -d hackorum_production_queue -Atc "select (select count(*) from solid_queue_ready_executions), (select count(*) from solid_queue_claimed_executions), (select count(*) from solid_queue_scheduled_executions)"

   Then `docker compose stop web umami`.
   The freeze marker, note the value, it is `<freeze marker>` in step 8:

       docker compose exec -T db psql -U <POSTGRES_USER> -d hackorum -Atc "select max(updated_at) from users"

    This only moves when a user row is written.
    If the value is older than today, it cannot tell tonight's dump from last night's, and then the snapshot check of step 7 is the only proof.

5. The final dump, by hand.
   The id it prints is `<id>` for step 7.

       /root/oldprod-push-dump.sh && (set -a; . /root/oldprod-restic.env; restic snapshots --host oldprod --latest 1)

6. `docker compose stop db`
   The old data is now frozen and intact, it is the rollback copy.

Load, on the box (through `$ANS` and `ssh $BOX` from local):

7. Restore with the id of step 5.
   The explicit id matters: the result line prints `latest` otherwise, and `restore_mail=0` keeps the maildir that collected list mail all along.
   The mailserver keeps running through this.
   First, on the box, this has to show the id of step 5 with tonight's time:

       restic snapshots --host oldprod --tag nightly --latest 1

   Type `<id>` from that output, not from shell history.
   Then locally:

       $ANS playbooks/restore.yml -e snapshot=<id> -e restore_mail=0 -e confirm_restore=hackorum.dev

   `rm restore.prom` is not needed tonight, step 13 removes it.
8. First the freeze marker, on the box, has to print `<freeze marker>` of step 4:

       $DCH exec -T db psql -U hackorum_app -d hackorum -Atc "select max(updated_at) from users"

   A different value means the wrong snapshot was loaded: no go.
   Seeded: check through `--resolve` and the hosts entry of phase 1 step 10 (back in for this): newest messages are from the freeze, login works with the old session, `INBOX` walks from 0 and catches up to now.

       curl -s -o /dev/null -w '%{http_code}\n' --resolve hackorum.dev:443:213.239.196.125 https://hackorum.dev/up

   Unseeded: the 2 tunnel curls of phase 1 step 10 (tunnel in a second local shell again) print 200.
   The browser checks (newest messages, login with the old session, `INBOX` walk, umami, dumps) move to step 12.

9. `bin/ci-repo-setup` again, same command as phase 1 step 11.
   The old orchestrator is stopped, the fork is final.

       ssh $BOX "$DCH run --rm -l autoheal=false orchestrator bin/ci-repo-setup"

10. Dry run of the orchestrator.
    It proves the DB, the GitHub token, the deploy key and the planner against the restored rows, and pushes nothing.
    The real orchestrator stays held: its first cycle ingests results and deletes their refs on the fork, the old DB would never see them.

        ssh $BOX "$DCH run --rm -l autoheal=false orchestrator bin/orchestrator --once --dry-run"

    A good run exits 0 and prints one summary line `[<time>] in_flight=... refs_stale=false fetch_failed=false mirror_error= error= ingested=...`.
    A dead deploy key or an unreachable fork only warns (`result refs stale (...), no ingest this cycle`) and also exits 0.
    The line must not contain `refs_stale=true` or `fetch_failed=true`.
    On a restored DB the dry run skips the master fetch, so `fetch_failed` stays false: `refs_stale=false` is the one that proves the deploy key.

Go or no go here, before the first of steps 11 and 12.
No go: Rollback below.
Then, seeded: step 11, then step 12.
Unseeded: step 12, then step 11.

11. Unseeded this runs after step 12, once its checks passed.
    Hosts entry out.
    Old box: maintenance page out, reverse proxy to the box for `hackorum.dev`, `www`, `umami`, `dumps`.

        cat Caddyfile.proxy > Caddyfile && docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile

    `curl -sI https://hackorum.dev/up` from outside answers 200, through the old box to the new one (old `web` is stopped).
12. DNS A records of `hackorum.dev`, `www`, `umami`, `dumps` to `213.239.196.125`.
    Once `dig +short www.hackorum.dev @1.1.1.1` and `dig +short hackorum.dev @1.1.1.1` print `213.239.196.125`, restart Caddy so it orders right away instead of waiting out its backoff.
    This covers `www`.

        ssh $BOX "$DCP restart caddy"
        ssh $BOX "$DCP logs --since 5m caddy" | grep -i 'www.hackorum.dev'   # certificate obtained
        curl -sI https://www.hackorum.dev/                                  # 301/308 to https://hackorum.dev/

    Unseeded this runs before step 11, old Caddy still shows the maintenance page.
    It costs: clients whose DNS already points at the box see TLS errors for about a minute, everybody else sees the maintenance page a few minutes longer.
    The same DNS change and the same 3 commands, the restart also orders `hackorum.dev`, `umami.` and `dumps.`.
    Unseeded, a local resolver may still give the old IP for `www`, which answers with the maintenance 503.
    The `www` check then is `curl -sI --resolve www.hackorum.dev:443:213.239.196.125 https://www.hackorum.dev/` (301/308 to `https://hackorum.dev/`).
    Then locally, until the first prints 200 and the other 2 any code but `000` (`000` = no certificate yet, curl verifies it):

        curl -s -o /dev/null -w '%{http_code}\n' --resolve hackorum.dev:443:213.239.196.125 https://hackorum.dev/up
        for h in umami dumps; do curl -s -o /dev/null -w "$h %{http_code}\n" --resolve $h.hackorum.dev:443:213.239.196.125 https://$h.hackorum.dev/; done

    Then the browser checks skipped in phase 1 step 10 and step 8, with the hosts entry of phase 1 step 10 (DNS caches may still point at the old box): newest messages are from the freeze, login works with the old session, topics, `/admin/imap_sync_states` shows `INBOX` walking from 0, umami, dumps.
    If the certificate never arrives, the rollback is still loss-free, no client could reach the box: DNS back to `65.108.150.19`, then the rollback block.
    From the first moment the box answers with a valid certificate, public clients write to it: a failing browser check after that is fix forward, not rollback.
    Then step 11.

13. Release the holds.
    In `inventory/group_vars/prod/vars.yml` the two lines become, without the cutover comments:

        orchestrator_hold: false
        backup_enabled: true

    Commit `Prod: holds off`, push, then:

        $ANS playbooks/site.yml -e image_tag=$TAG

    Released with a commit and not with `-e`: the next run without the flag would hold the orchestrator and stop the backups again.
    Checks: `$DCH ps orchestrator` healthy after its 5 min start period, `/ci` shows no "not running" banner, `systemctl list-timers | grep hackorum` lists 4 timers, none of them restore.
14. Smoke test from outside with no overrides.
    A password reset mail to yourself: DKIM and SPF pass.
15. The first `hackorum.dev` snapshot (returns when the backup is done):

        ssh $BOX sudo systemctl start hackorum-backup.service

    On the box, `restic snapshots --host hackorum.dev` lists it.
    The old public monthly dumps stay behind, `hackorum-monthly-dumps.service` writes new ones.

16. Old box end state: only Caddy and autoheal run (`docker compose ps`).
    No `docker compose up -d` there any more.
    After step 13 succeeded, remove the old orchestrator container and move the deploy key it mounts out of place, so an accidental start cannot push.
    The container holds its own copy of the key, a new container finds no key file and cannot push:

        docker compose rm -f orchestrator
        K=$(sed -n 's/^HACKORUM_SSH_KEY=//p' .env) && mv "$K" "$K.off"

    An accidental `up -d` afterwards creates an empty directory at `$K` (bind mount of a missing path).
    Remove that directory before putting the key back.
    The phase 4 snapshot keeps it as `$K.off`.

#### Rollback

Before the first of steps 11 and 12 (seeded 11, unseeded 12), on the old box:

    docker compose up -d db web umami imap_worker orchestrator
    cat Caddyfile.orig > Caddyfile && docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile

Then the pusher cron back in (`crontab -e`), and the external lineage and classify workers back on.
Hosts entry out, then `curl -sI https://hackorum.dev/up` answers 200 from the old box.
Locally, the restore metric off the box, else `RestoreDrillStale` fires 50h later:

    ssh $BOX sudo rm /srv/platform/textfile/restore.prom

Nothing else on the new box needs undoing: its orchestrator never ran and it took no backup.
Nothing is lost.
Mail stays on the new box, the Gmail worker catches up on its own.

After the first of steps 11 and 12 the new box takes writes and we fix forward.
The old box only has the state of the freeze, going back to it means giving up everything written since.

### Phase 3: verification days

3 to 7 days.
`restic` and `$DCH` run on the box.
Phase 4 starts when all of this holds:

- [ ] at least 3 nightly snapshots of host `hackorum.dev`: `restic snapshots --host hackorum.dev --tag nightly`
- [ ] hourly mail snapshots: `restic snapshots --tag mail-hourly --latest 1`
- [ ] one `restic check`
- [ ] the two `forget --dry-run` checks ("Backups > What runs when")
- [ ] ingestion without gaps: `ImapWorkerIdle` quiet, a day's count spot-checked against the Gmail label
- [ ] orchestrator pushes branches and ingests results
- [ ] transactional mail arrives with DKIM pass, no deferred queue building up
- [ ] old Caddy's access log shows no real traffic any more: on the old box `docker compose logs --since 24h caddy | grep -c '"status"'`
- [ ] no alert that we cannot explain

In these days grant the real mailboxes in `/admin/mailboxes` and run "Mailbox checks" on prod.
The system part (`receiver@`, `app@`, `postmaster@`, `dmarc@`) came from ansible in phase 1.
Granting earlier makes no sense: the new mailserver only knows mailboxes of the DB it runs on.

### Phase 4: the old box becomes staging

1. Hetzner Cloud snapshot of the CX43.
   It holds the old pgdata, the volumes, `.env`, keys.
   Copy `deploy/.env`, `mail.env`, the Caddyfile and the crontab somewhere safe on top:

       mkdir -m 700 $CUT/oldprod
       scp $OLD:/root/hackorum/deploy/.env $OLD:/root/hackorum/deploy/mail.env $OLD:/root/hackorum/deploy/Caddyfile $OLD:/root/hackorum/deploy/Caddyfile.orig $CUT/oldprod/
       ssh $OLD crontab -l > $CUT/oldprod/crontab

   The snapshot has user data: delete it after about 30 days, together with the `oldprod` restic snapshots.
2. Old box: `docker compose stop caddy`.
   Unsubscribe the Gmail account from the lists.
3. Cloud console: rebuild with Debian 13, firewall (22, 80, 443 tcp, 443 udp, 25, 465, 587, 993), rDNS `mail.staging.hackorum.dev`, blacklist check of the IP.
   A Cloud host differs from "Fresh host": no installimage, no HDD (no `bulk_device`), and the Cloud firewall is stateful, the port list is all it needs.
   Locally `ssh-keygen -R 65.108.150.19`: the rebuild has a new host key.
4. Repo: in `inventory/staging.yml` `ansible_host: 65.108.150.19` (sizing is already right).
   Staging vars: `backup_source_host: hackorum.dev`.
   `other_host_enabled: true` in the vars of both envs.
   Staging vault: the read-only restic sub-account ("Backups > Read-only access (staging)").
   Commit, push.
5. DNS: the six staging A records (`staging.`, `mail.staging.`, `webmail.staging.`, `grafana.staging.`, `metrics.staging.`, `mailpit.staging.hackorum.dev`) to `65.108.150.19`, before any playbook.
6. Locally:

       ansible-playbook -i inventory/staging.yml playbooks/bootstrap.yml -u root
       ansible-playbook -i inventory/staging.yml playbooks/platform.yml
       ansible-playbook -i inventory/staging.yml playbooks/site.yml

   New `staging._domainkey.staging.hackorum.dev` TXT ("Mail > DKIM key", selector `staging`), then:

       ansible-playbook -i inventory/staging.yml playbooks/restore.yml -e from_host=hackorum.dev

   "First app-layer run (staging)" has the checks of a first run (silence of "Fresh host" step 11 included).
7. Prod, so the cross-host scrape starts (both Prometheus see the other host):

       $ANS playbooks/platform.yml

   Then expire the staging silence of phase 1 step 6, on the box (`silence query` prints `<silence id>`):

       $DCP exec -T alertmanager amtool --alertmanager.url=http://localhost:9093 silence query
       $DCP exec -T alertmanager amtool --alertmanager.url=http://localhost:9093 silence expire <silence id>

8. Resubscribe `receiver@staging.hackorum.dev` ("Mail > Subscribing to the lists").
   Staging mail checks ("Mail > Checks"): an allowlisted delivery with DKIM pass also proves outbound 25 from the Cloud host.
9. GitHub `staging` environment: new `SSH_KNOWN_HOSTS` (`ssh-keyscan 65.108.150.19`).
   One wipe drill by hand (Actions > Staging wipe drill > Run workflow), then:

       gh variable set STAGING_AUTO_DEPLOY --body true
       gh variable set STAGING_WIPE_DRILL --body true

   healthchecks.io: unpause the staging checks.
10. Disk after the first restore (`df -h /`): 160 GB, no HDD, and a restore holds two dumps plus the DB for a moment.
    Above 75% a Cloud Volume as `bulk_device` fixes it.
11. Cleanup, in this order:
    - `compose.dev.yml` mounts `infra/ansible/roles/hackorum/files/pg-init/01_pg_stat_statements.sql` instead of the `deploy/` copy (the dev setup boots with it)
    - `git rm -r deploy .github/workflows/prod-boot.yml infra/scripts/oldprod-push-dump.sh`
    - delete this README section and "Backups > Old prod pusher"
    - Mailgun: delete the domain, SPF to `v=spf1 mx -all`, DMARC `rua` only `dmarc@hackorum.dev`, its DNS records out
    - TTLs back to 1800
