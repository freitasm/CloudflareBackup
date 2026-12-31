# CloudflareBackup

A Windows script that backs up Cloudflare zone and account configuration to JSON. `README.md` covers setup, parameters, output and exit codes.

- `Cloudflare_backup.ps1`: the whole script.
- `Cloudflare_backup.bat`: a launcher that passes parameters and the exit code through. Existing scheduled tasks point at it, so don't rename or remove it.

## This repository is public

- Never commit API tokens, `cf_token.txt`, anything from `backups/`, or log files.
- Use made-up values in code, documentation, commits and pull requests: `example.com`, not real domains, account names, zone or account IDs, email addresses or IP addresses.
- Backups contain private configuration. Don't paste real output, even to show a bug.

## Rules

- **Read only.** Only send GET requests. Restoring is out of scope.
- **Token:** it comes from `CF_API_TOKEN` or the token file. Never accept it as a parameter, put it on a command line or write it to the log.
- **PowerShell 5.1 and 7+:** the script must run on both. Avoid syntax that needs 7, such as `??`, `?.`, the `? :` operator and `ForEach-Object -Parallel`.
- **No dependencies:** don't add modules or other tools.
- **Files:** keep the `.ps1` and `.bat` in plain ASCII, because PowerShell 5.1 misreads UTF-8 without a BOM. Both use CRLF, set in `.gitattributes`.
- **Deleting old backups:** only after a run with no failures, and only folders named `YYYY-MM-DD HH-MM-SS`. Don't loosen either check.
- **Exit codes:** 0 is success, 1 is some calls failed, 2 is fatal. Scheduled tasks depend on them.

## Adding or changing an endpoint

1. Check the endpoint in Cloudflare's current API documentation, including the token permission it needs and whether it is deprecated.
2. For a single GET, add a line to `$ZoneEndpoints` or `$AccountEndpoints`. For a list where each item needs its own call, follow the rulesets or Tunnels code in `Backup-Zone` or `Backup-Account`.
3. Fetch through `Save-CF`, which handles paging, retries, logging and the counters.
4. The name becomes the file name. Don't rename existing ones: people compare backups between runs.
5. Update the permissions in both `README.md` and the help block at the top of the script, and the "Output" list in `README.md`.

Don't add a call for each ruleset type. Rulesets are discovered from the API, so new types are included automatically.

`SKIP` means the plan, settings or token don't allow the call. `FAIL` means a real error. Keep HTTP 410 as `FAIL`: it shows that Cloudflare has retired an endpoint.

## Testing

There are no automated tests. At least check that the script parses, in both PowerShell versions if possible:

```powershell
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile("$PWD\Cloudflare_backup.ps1", [ref]$null, [ref]$errors)
$errors
```

A full test needs a real read-only token, so the maintainer runs it. Say in the pull request what was not tested.

## Releasing

Work on a branch and open a pull request. Don't push to `main`. Releases are tagged, such as `v2.0.0`. Keep the `v1-batch` tag, because `README.md` links to it.
