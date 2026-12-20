# CloudflareBackup

A Windows script to back up Cloudflare zone and account configuration to JSON,
using PowerShell. Tested with Free and Pro plan zones.

> **Upgrading from the batch-only version?** See [Changes in v2](#changes-in-v2).
> The previous version is still available under the
> [`v1-batch`](https://github.com/freitasm/CloudflareBackup/tree/v1-batch) tag.

## Requirements

- Windows PowerShell 5.1 (built into Windows 10/11 and Server 2016+) or PowerShell 7+
- A Cloudflare **API Token** with read permissions (see below)

## Install

1. Create a folder for the script, e.g. `C:\CloudflareBackup`
2. Download `Cloudflare_backup.ps1` and `Cloudflare_backup.bat` into it (keep them together)
3. Create an API Token and make it available to the script (see below)

## Authentication

The script uses a Cloudflare **API Token**, not the legacy Global API Key.
Create one at https://dash.cloudflare.com/profile/api-tokens.

The token is **not** stored in the script. Provide it in one of two ways:

- **Environment variable** `CF_API_TOKEN` (for example, set it for the account that
  runs the scheduled task), or
- **`cf_token.txt`** in the same folder as the script, with the token on the first line.
  Restrict the file's permissions so only the account running the backup can read it.
  This file is listed in `.gitignore`.

### Token permissions

Give the token **Read** access to the features you use. Anything the token can't read
is logged as `SKIP` and the backup carries on, so you can start small and add more.

**Zone** (All zones, or the zones you want backed up):
Zone, Zone Settings, DNS, Firewall Services, Zone WAF, Bot Management, Page Rules,
Transform Rules, Cache Rules, Config Rules, Single Redirect, Origin Rules,
Custom Error Rules, Snippets, SSL and Certificates, Load Balancers, Health Checks,
Email Routing Rules, Workers Routes, Page Shield, Custom Pages

**Account**:
Account Settings, Account Rulesets, Account Filter Lists, Load Balancing: Monitors and Pools,
Email Routing Addresses, Workers Scripts, Workers KV Storage, Cloudflare Pages, D1,
Workers R2 Storage, Notifications, Turnstile, Account Analytics, Access: Apps and Policies,
Zero Trust, Cloudflare Tunnel, Registrar Domains (only if you use Cloudflare Registrar)

## Running

Double-click `Cloudflare_backup.bat`, or run it from a command prompt. The launcher uses
PowerShell 7 (`pwsh`) if installed, otherwise Windows PowerShell, and passes any
parameters through:

```bat
Cloudflare_backup.bat
Cloudflare_backup.bat -KeepBackups 14
Cloudflare_backup.bat -BackupRoot "D:\Backups\Cloudflare"
```

| Parameter           | Default                  | Description                                               |
|---------------------|--------------------------|-----------------------------------------------------------|
| `-BackupRoot`       | `backups` next to script | Where backups and logs are written                        |
| `-KeepBackups`      | `30`                     | Timestamped backups kept per zone/account folder          |
| `-TokenFile`        | `cf_token.txt`           | Token file, used when `CF_API_TOKEN` is not set           |
| `-MaxRetries`       | `4`                      | Retries on HTTP 429 / 5xx / network errors                |
| `-SkipAccountLevel` | off                      | Back up zones only                                        |

### Scheduled task

Point Task Scheduler at `Cloudflare_backup.bat`. Backups are written relative to the
script's own folder, not the task's working directory. The exit code shows the result:

| Exit code | Meaning                                                                 |
|-----------|-------------------------------------------------------------------------|
| `0`       | Success (old backups were pruned)                                       |
| `1`       | Some calls failed; see the log. Old backups were **not** pruned         |
| `2`       | Fatal: missing or invalid token, or no zones found                      |

## Output

```
backups\
  _logs\backup YYYY-MM-DD HH-MM-SS.log
  example.com\YYYY-MM-DD HH-MM-SS\*.json
  account <Account Name>\YYYY-MM-DD HH-MM-SS\*.json
```

Each file holds the `result` of the API response as pretty-printed JSON, so two backups
can be compared with any diff tool.

**Per zone:** zone details, settings, DNS records (JSON and BIND export), DNS settings,
DNSSEC, **every zone ruleset** (WAF custom rules, rate limiting, managed rule overrides,
transform, redirect, cache, origin, configuration, compression, custom error,
DDoS override and snippet rules, including phases Cloudflare adds later), IP Access
rules, Zone Lockdown, User-Agent blocking, Bot Fight Mode / Super Bot Fight Mode,
leaked credential checks, URL normalisation, managed transforms, legacy Page Rules,
custom pages, Page Shield, SSL/TLS (Universal SSL, certificate packs, Authenticated
Origin Pulls, Origin CA certificates), custom hostnames, tiered caching, Load Balancers,
Health Checks, Workers routes, Snippets (with code), Email Routing and security.txt.

**Per account:** account details and members, custom pages, rulesets (including Bulk
Redirects), lists and their items, Load Balancer pools and monitors, Email Routing
destination addresses, Workers (settings and script content), Workers custom domains,
KV namespaces, Pages projects, D1 databases, R2 buckets, notifications, Turnstile
widgets, Web Analytics sites, Registrar domains, Zero Trust (Access apps, policies,
groups, identity providers, Gateway rules and lists) and Tunnels with their configuration.

### Log levels

- `OK`: saved
- `SKIP`: not available on the plan, not configured, feature not enabled, or the token
  lacks that permission (HTTP 400/401/403/404). Normal; review it once after setup.
- `FAIL`: a real error after retries. This includes HTTP 410 Gone, which usually means
  Cloudflare has retired an endpoint and the script needs updating.

## Retention

After a run with no failures, only the newest `-KeepBackups` timestamped folders are kept
in each zone/account folder, and logs are trimmed to the same count. Only folders named
`YYYY-MM-DD HH-MM-SS` are ever deleted. A run with failures prunes nothing, so a bad run
can't push out good backups.

## Comments

1. This is not a full disaster-recovery backup. It doesn't cover Workers KV/R2/D1
   *contents*, private keys for custom SSL certificates (the API never returns them),
   or domain registration itself.
2. The script only reads data (GET requests). There is no restore. DNS can be restored
   from the BIND export through the dashboard or the `dns_records/import` endpoint; other
   settings must be re-applied through the matching API write endpoints. For restorable
   configuration, consider Cloudflare's
   [cf-terraforming](https://github.com/cloudflare/cf-terraforming).
3. Backups contain email addresses, origin details and other configuration. Store them
   somewhere access-controlled.
4. Keep an eye on Cloudflare's
   [API deprecations](https://developers.cloudflare.com/fundamentals/api/reference/deprecations/).

## Changes in v2

- Rewritten in PowerShell; `Cloudflare_backup.bat` is now a launcher, so existing
  scheduled tasks keep working.
- The token is no longer edited into the script: use `CF_API_TOKEN` or `cf_token.txt`.
- Backups go to a `backups\` folder next to the script (previously the script folder itself).
- Files are `.json` instead of `.txt`, and contain the API `result` only.
- The account folder is now `account <Account Name>`, one per account.
- Old backups are pruned automatically (default: keep 30).
- Pagination is followed everywhere (large DNS zones were previously truncated).
- Removed calls to retired endpoints (Firewall Rules, previous Rate Limiting, previous WAF
  overrides) and duplicated settings calls. Added rulesets discovery, SSL/TLS, bot
  settings, Snippets, Workers, Zero Trust, Tunnels, lists, notifications and more.
- Retries on rate limiting, a log file per run, and meaningful exit codes.
