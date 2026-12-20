<#
.SYNOPSIS
    Backs up Cloudflare zone and account configuration (Free / Pro features) to JSON.

.DESCRIPTION
    - Discovers every zone and account the API token can see (no hand-maintained list).
    - Follows pagination (page-based and cursor-based), so large DNS zones, lists etc. are complete.
    - Saves the "result" part of each response as pretty-printed JSON, so runs diff cleanly.
    - Fetches every zone ruleset generically (all phases: custom rules, rate limiting, transforms,
      redirects, cache, origin, config, compression, custom errors, snippets, DDoS overrides...).
    - Retries on HTTP 429 / 5xx, honouring Retry-After.
    - Endpoints not available on the plan, or not permitted by the token (HTTP 400/401/403/404),
      are logged as SKIP. A 401 is only fatal on the initial zone listing (bad/expired token).
    - Keeps only the newest $KeepBackups timestamped folders per zone/account, and prunes only
      when the run had no failures, so a bad run never pushes out good backups.
    - Exit codes: 0 = OK, 1 = some calls failed, 2 = fatal (bad/missing token, no zones).

.NOTES
    Works with Windows PowerShell 5.1 and PowerShell 7+.

    API token: set the CF_API_TOKEN environment variable, or put the token on the first line of
    cf_token.txt next to this script (restrict that file's permissions). The token is never
    placed on a command line.

    Suggested read-only token permissions (add what you use):
      Zone:    Zone, Zone Settings, DNS, Firewall Services, Zone WAF, Bot Management,
               Page Rules, Transform Rules, Cache Rules, Config Rules, Dynamic URL Redirects,
               Origin Rules, Custom Error Rules, Snippets, SSL and Certificates, Load Balancers,
               Health Checks, Email Routing Rules, Workers Routes, Page Shield, Custom Pages,
               Zone Versioning (not required)
      Account: Account Settings, Account Rulesets, Account Filter Lists, Load Balancing:
               Monitors and Pools, Email Routing Addresses, Workers Scripts, Workers KV Storage,
               Cloudflare Pages, D1, Workers R2 Storage, Notifications, Turnstile,
               Account Analytics, Access: Apps and Policies, Zero Trust, Cloudflare Tunnel,
               Registrar Domains (only if you use Cloudflare Registrar)
#>

[CmdletBinding()]
param(
    # Where backups are written. Defaults to a "backups" folder next to this script.
    [string]$BackupRoot = (Join-Path $PSScriptRoot 'backups'),

    # Number of timestamped backups to keep per zone/account folder (minimum 1).
    [ValidateRange(1, 10000)]
    [int]$KeepBackups = 30,

    # File holding the API token, used when CF_API_TOKEN is not set.
    [string]$TokenFile = (Join-Path $PSScriptRoot 'cf_token.txt'),

    # Retries for HTTP 429 / 5xx / network errors.
    [int]$MaxRetries = 4,

    # Skip account-level backups (Workers, Zero Trust, lists, notifications...).
    [switch]$SkipAccountLevel
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is very slow in 5.1 with the progress bar
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$ApiBase   = 'https://api.cloudflare.com/client/v4'
$RunStamp  = Get-Date -Format 'yyyy-MM-dd HH-mm-ss'
$StampRx   = '^\d{4}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}$'
$LogDir    = Join-Path $BackupRoot '_logs'
$LogFile   = Join-Path $LogDir "backup $RunStamp.log"

$script:Saved   = 0
$script:Skipped = 0
$script:Failed  = 0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'SKIP', 'WARN', 'FAIL')][string]$Level = 'INFO')
    $line = '{0} [{1,-4}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    $colour = @{ INFO = 'Gray'; OK = 'Green'; SKIP = 'DarkYellow'; WARN = 'Yellow'; FAIL = 'Red' }[$Level]
    Write-Host $line -ForegroundColor $colour
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Get-SafeName {
    param([string]$Name)
    return ($Name -replace '[^\w.\-]', '_')
}

function Add-Query {
    param([string]$Path, [string]$Query)
    if ($Path.Contains('?')) { return "$Path&$Query" }
    return "$Path`?$Query"
}

function Get-ErrorText {
    param([string]$Body)
    if (-not $Body) { return '' }
    try {
        $j = $Body | ConvertFrom-Json
        if ($j.errors) {
            return (@($j.errors) | ForEach-Object { "[$($_.code)] $($_.message)" }) -join '; '
        }
    } catch { }
    if ($Body.Length -gt 200) { return $Body.Substring(0, 200) + '...' }
    return $Body
}

# One HTTP GET with retry. Returns @{ Ok; Status; Content; Error }.
function Invoke-CF {
    param([string]$Path, [switch]$Raw)

    $uri = "$ApiBase$Path"
    for ($attempt = 1; $attempt -le ($MaxRetries + 1); $attempt++) {
        try {
            if ($Raw) {
                $r = Invoke-WebRequest -Uri $uri -Headers $script:Headers -UseBasicParsing -TimeoutSec 120
                return @{ Ok = $true; Status = [int]$r.StatusCode; Content = $r.Content }
            }
            $r = Invoke-RestMethod -Uri $uri -Headers $script:Headers -UseBasicParsing -TimeoutSec 120
            if ($r.PSObject.Properties.Name -contains 'success' -and -not $r.success) {
                return @{ Ok = $false; Status = 200; Error = (Get-ErrorText ($r | ConvertTo-Json -Depth 10)) }
            }
            return @{ Ok = $true; Status = 200; Content = $r }
        }
        catch {
            $status = 0
            $resp = $_.Exception.Response
            if ($resp) { try { $status = [int]$resp.StatusCode } catch { } }
            $errText = Get-ErrorText $_.ErrorDetails.Message
            if (-not $errText) { $errText = $_.Exception.Message }

            $retryable = ($status -eq 429 -or $status -ge 500 -or $status -eq 0)
            if ($retryable -and $attempt -le $MaxRetries) {
                $wait = 10 * $attempt
                $ra = $null
                try { $ra = $resp.Headers['Retry-After'] } catch { }
                if (-not $ra) { try { $ra = $resp.Headers.RetryAfter.Delta.TotalSeconds } catch { } }
                if ($ra -as [int]) { $wait = [Math]::Max([int]$ra, 1) }
                Write-Log "HTTP $status on $Path - retry $attempt/$MaxRetries in ${wait}s" 'WARN'
                Start-Sleep -Seconds $wait
                continue
            }
            return @{ Ok = $false; Status = $status; Error = $errText }
        }
    }
}

# GET a JSON endpoint and follow pagination. Content = the merged "result".
function Get-CFResult {
    param([string]$Path)

    $first = Invoke-CF $Path
    if (-not $first.Ok) { return $first }

    $result = $first.Content.result
    $info   = $first.Content.result_info
    if (-not $info -or -not ($result -is [array])) {
        return @{ Ok = $true; Status = 200; Content = $result }
    }

    $all = [System.Collections.ArrayList]::new()
    [void]$all.AddRange(@($result))

    if ($info.total_pages) {
        # Page-based pagination
        $pages = [int]$info.total_pages
        for ($page = 2; $page -le $pages; $page++) {
            $r = Invoke-CF (Add-Query $Path "page=$page")
            if (-not $r.Ok) { return $r }
            [void]$all.AddRange(@($r.Content.result))
        }
    }
    else {
        # Cursor-based pagination (e.g. list items)
        $seen = @{}
        $cursor = $info.cursors.after
        while ($cursor -and -not $seen.ContainsKey($cursor)) {
            $seen[$cursor] = $true
            $r = Invoke-CF (Add-Query $Path "cursor=$([uri]::EscapeDataString($cursor))")
            if (-not $r.Ok) { return $r }
            [void]$all.AddRange(@($r.Content.result))
            $cursor = $r.Content.result_info.cursors.after
        }
    }
    return @{ Ok = $true; Status = 200; Content = $all.ToArray() }
}

# Fetch an endpoint and save it to $Folder\$Name.<ext>. Returns the result (or $null).
function Save-CF {
    param(
        [string]$Folder,
        [string]$Name,
        [string]$Path,
        [switch]$Raw,
        [string]$Extension = 'json'
    )

    $file = Join-Path $Folder ((Get-SafeName $Name) + ".$Extension")
    $r = if ($Raw) { Invoke-CF $Path -Raw } else { Get-CFResult $Path }

    if ($r.Ok) {
        if ($Raw) {
            if ($r.Content -is [byte[]]) { [IO.File]::WriteAllBytes($file, $r.Content) }
            else { [IO.File]::WriteAllText($file, [string]$r.Content, [Text.UTF8Encoding]::new($false)) }
        }
        else {
            $json = ConvertTo-Json -InputObject $r.Content -Depth 100
            if ($null -eq $json) { $json = 'null' }
            [IO.File]::WriteAllText($file, $json, [Text.UTF8Encoding]::new($false))
        }
        $script:Saved++
        Write-Log "$Name" 'OK'
        return $r.Content
    }

    switch ($r.Status) {
        # The token was already proven valid by the zone listing, so a 401 here means the
        # token lacks the permission for this endpoint (Cloudflare returns 401 / code 10000
        # for some endpoints, e.g. Workers KV, instead of 403).
        401 {
            $script:Skipped++
            Write-Log "$Name - HTTP 401 (token lacks permission for this endpoint) $($r.Error)" 'SKIP'
        }
        { $_ -in 400, 403, 404, 405 } {
            # Not on this plan, not configured, or not permitted by the token
            $script:Skipped++
            Write-Log "$Name - HTTP $($r.Status) (not available, not configured, or no permission) $($r.Error)" 'SKIP'
        }
        default {
            $script:Failed++
            Write-Log "$Name - HTTP $($r.Status) $($r.Error)" 'FAIL'
        }
    }
    return $null
}

function New-BackupFolder {
    param([string]$Name)
    $folder = Join-Path (Join-Path $BackupRoot (Get-SafeName $Name)) $RunStamp
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    return $folder
}

# ---------------------------------------------------------------------------
# What to back up
# ---------------------------------------------------------------------------

# Zone-level JSON endpoints: Name = path relative to /zones/{zone_id}
$ZoneEndpoints = [ordered]@{
    'Zone'                             = ''
    'Settings'                         = '/settings'
    'DNS-Records'                      = '/dns_records'
    'DNS-Settings'                     = '/dns_settings'
    'DNSSEC'                           = '/dnssec'
    'IP-Access-Rules'                  = '/firewall/access_rules/rules'
    'Zone-Lockdown'                    = '/firewall/lockdowns'
    'UA-Blocking'                      = '/firewall/ua_rules'
    'Bot-Management'                   = '/bot_management'
    'Leaked-Credential-Checks'         = '/leaked-credential-checks'
    'Leaked-Credential-Detections'     = '/leaked-credential-checks/detections'
    'URL-Normalisation'                = '/url_normalization'
    'Managed-Transforms'               = '/managed_headers'
    'Page-Rules-Legacy'                = '/pagerules'
    'Custom-Pages'                     = '/custom_pages'
    'Page-Shield'                      = '/page_shield'
    'SSL-Universal-Settings'           = '/ssl/universal/settings'
    'SSL-Certificate-Packs'            = '/ssl/certificate_packs?status=all'
    'SSL-Origin-Pull-Settings'         = '/origin_tls_client_auth/settings'
    'SSL-Origin-Pull-Certificates'     = '/origin_tls_client_auth'
    'Custom-Hostnames'                 = '/custom_hostnames'
    'Custom-Hostnames-Fallback-Origin' = '/custom_hostnames/fallback_origin'
    'Tiered-Caching'                   = '/argo/tiered_caching'
    'Tiered-Cache-Smart-Topology'      = '/cache/tiered_cache_smart_topology_enable'
    'Load-Balancers'                   = '/load_balancers'
    'Healthchecks'                     = '/healthchecks'
    'Workers-Routes'                   = '/workers/routes'
    'Email-Routing-Settings'           = '/email/routing'
    'Email-Routing-DNS'                = '/email/routing/dns'
    'Email-Routing-Rules'              = '/email/routing/rules'
    'Email-Routing-CatchAll'           = '/email/routing/rules/catch_all'
    'Security-Txt'                     = '/security-center/securitytxt'
}

# Account-level JSON endpoints: Name = path relative to /accounts/{account_id}
$AccountEndpoints = [ordered]@{
    'Account'                             = ''
    'Members'                             = '/members'
    'Custom-Pages'                        = '/custom_pages'
    'Load-Balancer-Pools'                 = '/load_balancers/pools'
    'Load-Balancer-Monitors'              = '/load_balancers/monitors'
    'Email-Routing-Destination-Addresses' = '/email/routing/addresses'
    'Workers-Custom-Domains'              = '/workers/domains'
    'KV-Namespaces'                       = '/storage/kv/namespaces'
    'Pages-Projects'                      = '/pages/projects'
    'D1-Databases'                        = '/d1/database'
    'R2-Buckets'                          = '/r2/buckets'
    'Notification-Policies'               = '/alerting/v3/policies'
    'Notification-Webhooks'               = '/alerting/v3/destinations/webhooks'
    'Turnstile-Widgets'                   = '/challenges/widgets'
    'Web-Analytics-Sites'                 = '/rum/site_info/list'
    'Registrar-Domains'                   = '/registrar/domains'
    'Access-Apps'                         = '/access/apps'
    'Access-Policies'                     = '/access/policies'
    'Access-Groups'                       = '/access/groups'
    'Access-Identity-Providers'           = '/access/identity_providers'
    'Gateway-Rules'                       = '/gateway/rules'
    'Gateway-Lists'                       = '/gateway/lists'
}

# ---------------------------------------------------------------------------
# Backup routines
# ---------------------------------------------------------------------------

function Backup-Zone {
    param($Zone)

    $zid    = $Zone.id
    $base   = "/zones/$zid"
    $folder = New-BackupFolder $Zone.name
    Write-Log "=== Zone $($Zone.name) ($zid, plan: $($Zone.plan.name)) -> $folder"

    foreach ($name in $ZoneEndpoints.Keys) {
        Save-CF $folder $name ($base + $ZoneEndpoints[$name]) | Out-Null
    }

    # BIND export (complete zone file, easy to re-import)
    Save-CF $folder 'DNS-Export' "$base/dns_records/export" -Raw -Extension 'bind.txt' | Out-Null

    # Origin CA certificates are listed outside /zones
    Save-CF $folder 'SSL-Origin-CA-Certificates' "/certificates?zone_id=$zid" | Out-Null

    # Every zone ruleset, whatever its phase (skip Cloudflare-owned "managed" rulesets)
    $rulesets = Save-CF $folder 'Rulesets-Inventory' "$base/rulesets"
    foreach ($rs in @($rulesets) | Where-Object { $_ -and $_.kind -eq 'zone' }) {
        Save-CF $folder ("Ruleset-{0}-{1}" -f $rs.phase, $rs.id) "$base/rulesets/$($rs.id)" | Out-Null
    }

    # Snippets: list, rules and the code of each snippet
    $snippets = Save-CF $folder 'Snippets' "$base/snippets"
    foreach ($s in @($snippets) | Where-Object { $_ }) {
        $sname = if ($s.snippet_name) { $s.snippet_name } else { $s.name }
        if ($sname) {
            Save-CF $folder "Snippet-$sname-content" "$base/snippets/$sname/content" -Raw -Extension 'txt' | Out-Null
        }
    }
    Save-CF $folder 'Snippet-Rules' "$base/snippets/snippet_rules" | Out-Null
}

function Backup-Account {
    param([string]$AccountId, [string]$AccountName)

    $base   = "/accounts/$AccountId"
    $label  = if ($AccountName) { "account $AccountName" } else { "account $AccountId" }
    $folder = New-BackupFolder $label
    Write-Log "=== $label ($AccountId) -> $folder"

    foreach ($name in $AccountEndpoints.Keys) {
        Save-CF $folder $name ($base + $AccountEndpoints[$name]) | Out-Null
    }

    # Account rulesets (Bulk Redirects live in the http_request_redirect root ruleset)
    $rulesets = Save-CF $folder 'Rulesets-Inventory' "$base/rulesets"
    foreach ($rs in @($rulesets) | Where-Object { $_ -and $_.kind -in 'root', 'custom' }) {
        Save-CF $folder ("Ruleset-{0}-{1}" -f $rs.phase, $rs.id) "$base/rulesets/$($rs.id)" | Out-Null
    }

    # Lists (IP, hostname, ASN, redirect) and their items
    $lists = Save-CF $folder 'Lists' "$base/rules/lists"
    foreach ($l in @($lists) | Where-Object { $_ }) {
        Save-CF $folder ("List-{0}-items" -f $l.name) "$base/rules/lists/$($l.id)/items" | Out-Null
    }

    # Workers: list, settings and downloadable script content
    $scripts = Save-CF $folder 'Workers-Scripts' "$base/workers/scripts"
    foreach ($w in @($scripts) | Where-Object { $_ }) {
        Save-CF $folder "Worker-$($w.id)-settings" "$base/workers/scripts/$($w.id)/settings" | Out-Null
        Save-CF $folder "Worker-$($w.id)-content" "$base/workers/scripts/$($w.id)" -Raw -Extension 'multipart.txt' | Out-Null
    }

    # Cloudflare Tunnels and their remotely-managed configuration
    $tunnels = Save-CF $folder 'Tunnels' "$base/cfd_tunnel?is_deleted=false"
    foreach ($t in @($tunnels) | Where-Object { $_ }) {
        Save-CF $folder "Tunnel-$($t.name)-config" "$base/cfd_tunnel/$($t.id)/configurations" | Out-Null
    }
}

function Remove-OldBackups {
    foreach ($dir in Get-ChildItem -LiteralPath $BackupRoot -Directory) {
        if ($dir.Name -eq '_logs') { continue }
        $old = Get-ChildItem -LiteralPath $dir.FullName -Directory |
            Where-Object { $_.Name -match $StampRx } |
            Sort-Object Name -Descending |
            Select-Object -Skip $KeepBackups
        foreach ($o in $old) {
            Write-Log "Removing old backup: $($o.FullName)"
            Remove-Item -LiteralPath $o.FullName -Recurse -Force
        }
    }
    # Logs: keep as many as backups
    Get-ChildItem -LiteralPath $LogDir -File -Filter 'backup *.log' |
        Sort-Object Name -Descending |
        Select-Object -Skip $KeepBackups |
        Remove-Item -Force
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

try {
    $token = $env:CF_API_TOKEN
    if (-not $token -and (Test-Path -LiteralPath $TokenFile)) {
        $token = (Get-Content -LiteralPath $TokenFile -TotalCount 1).Trim()
    }
    if (-not $token) {
        throw ("No API token. Set CF_API_TOKEN or create $TokenFile")
    }
    $script:Headers = @{ Authorization = "Bearer $token" }

    Write-Log "Cloudflare backup started -> $BackupRoot (keeping $KeepBackups per folder)"

    # Zones
    $z = Get-CFResult '/zones?per_page=50'
    if (-not $z.Ok) {
        throw ("Could not list zones: HTTP $($z.Status) $($z.Error)")
    }
    $zones = @($z.Content | Where-Object { $_ })
    if ($zones.Count -eq 0) {
        throw ('No zones found - check the token has Zone:Read on the zones to back up.')
    }
    Write-Log "Found $($zones.Count) zone(s)."

    foreach ($zone in $zones) { Backup-Zone $zone }

    # Accounts: every account visible to the token, plus any seen on zones
    if (-not $SkipAccountLevel) {
        $accounts = @{}
        foreach ($zone in $zones) { $accounts[$zone.account.id] = $zone.account.name }
        $a = Get-CFResult '/accounts?per_page=50'
        if ($a.Ok) { foreach ($acc in @($a.Content | Where-Object { $_ })) { $accounts[$acc.id] = $acc.name } }
        foreach ($id in $accounts.Keys) { Backup-Account $id $accounts[$id] }
    }

    Write-Log ("Finished: {0} saved, {1} skipped, {2} failed." -f $script:Saved, $script:Skipped, $script:Failed)

    if ($script:Failed -eq 0) {
        Remove-OldBackups
        exit 0
    }
    Write-Log 'Some calls failed - old backups were NOT pruned this run.' 'WARN'
    exit 1
}
catch {
    # Fatal: bad/missing token, no zones, or an unexpected error
    Write-Log $_.Exception.Message 'FAIL'
    exit 2
}
