# Access audit digest
# Step type: Run a script (PowerShell), on a worker
# Runbook:   Access audit digest (Group infrastructure), run by a webhook trigger
#
# Called by the "Access audit" subscription through the runbook's webhook trigger. It prints the
# event that fired the subscription, then reads the audit log for the last few hours and prints a
# digest to the task log:
#   - sign-ins: successful logins per user, failed and banned logins with their IP addresses
#     (on Octopus Cloud, failed sign-ins are handled by Octopus ID, so expect that list to be empty)
#   - webhook calls Octopus rejected for a wrong or missing secret, with the caller's IP
#   - OIDC token exchanges, counted per service account, identity and space
#   - changes to users, teams, roles and API keys, and who made them
#   - warnings for rejected webhook calls, repeated failed logins and sign-ins outside working hours
# Nothing is sent anywhere else. Run it by hand (no webhook body) to get the digest on its own.
#
# Project variables:
#   Project.markharrison.OIDC.Account   Generic OIDC account for this instance. Its service account
#                                       needs EventView and UserView (system permissions).
#   Project.AccessAudit.LookbackHours   Optional, how far back the digest reads (default 24)
#   Project.AccessAudit.IgnoreUsers     Optional, usernames left out of the sign-in summary, comma-separated.
#                                       Add the OIDC service accounts here so their token exchanges
#                                       don't drown out people.
#   Project.AccessAudit.FailedLoginLimit  Optional, failed logins per user or IP before a warning (default 3)
#   Project.AccessAudit.WorkingHours    Optional, working hours in Europe/London as start-end (default 07-19)

$ErrorActionPreference = "Stop"

function Get-OidcAccessToken {
    param([string]$AccountVariable, [string]$Server)
    $jwt = $OctopusParameters["$AccountVariable.OpenIdConnect.Jwt"]
    $aud = $OctopusParameters["$AccountVariable.Audience"]
    if ([string]::IsNullOrWhiteSpace($jwt)) { throw "No JWT on '$AccountVariable'. Is it a Generic OIDC account variable?" }
    if ([string]::IsNullOrWhiteSpace($aud)) { throw "No audience on '$AccountVariable'. Set it to the service account ID on $Server." }
    $discovery = Invoke-RestMethod -Method Get -Uri "$Server/.well-known/openid-configuration"
    $body = @{
        grant_type         = "urn:ietf:params:oauth:grant-type:token-exchange"
        audience           = $aud
        subject_token_type = "urn:ietf:params:oauth:token-type:jwt"
        subject_token      = $jwt
    } | ConvertTo-Json
    try {
        $r = Invoke-RestMethod -Method Post -Uri $discovery.token_endpoint -Body $body -ContentType "application/json; charset=utf-8"
    } catch {
        throw "Token exchange with $Server failed: $($_.ErrorDetails.Message)"
    }
    return $r.access_token
}

function Get-OptionalValue([string]$Name, [string]$Default) {
    $v = $OctopusParameters[$Name]
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

function Split-List([string]$Value) {
    @(($Value ?? "") -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

$london = [TimeZoneInfo]::FindSystemTimeZoneById("Europe/London")
function Format-Local($When) {
    [TimeZoneInfo]::ConvertTime([DateTimeOffset]::Parse("$When"), $london).ToString("ddd dd MMM HH:mm")
}

$server        = $OctopusParameters["Octopus.Web.ServerUri"].TrimEnd('/')
$lookbackHours = [int](Get-OptionalValue "Project.AccessAudit.LookbackHours" "24")
$failLimit     = [int](Get-OptionalValue "Project.AccessAudit.FailedLoginLimit" "3")
$ignoreUsers   = Split-List $OctopusParameters["Project.AccessAudit.IgnoreUsers"]
$hours         = (Get-OptionalValue "Project.AccessAudit.WorkingHours" "07-19") -split '-'
$dayStart      = [int]$hours[0]
$dayEnd        = [int]$hours[1]

# 1. What fired the subscription. Read the body at run time rather than with #{...} substitution.
$raw = $OctopusParameters["Octopus.WebhookTrigger.RequestBody"]
if ([string]::IsNullOrWhiteSpace($raw)) {
    Write-Host "No webhook body, so this run wasn't started by the subscription. Printing the digest only."
} else {
    try {
        $payload = ($raw | ConvertFrom-Json -Depth 20).Payload
        $evt     = $payload.Event
        Write-Host "==== Triggering event ===="
        Write-Host "Subscription: $($payload.Subscription.Name)"
        Write-Host "Event:        $($evt.Category) at $(Format-Local $evt.Occurred)"
        Write-Host "By:           $($evt.Username)$(if ($evt.IsService) { ' (service account)' })"
        Write-Host "Message:      $($evt.Message)"
        if ($evt.RelatedDocumentIds) { Write-Host "Documents:    $($evt.RelatedDocumentIds -join ', ')" }
        if ($payload.ServerAuditUri) { Write-Host "Audit link:   $($payload.ServerAuditUri)" }
        Write-Host ""
    } catch {
        Write-Warning "The webhook body isn't a subscription payload, so it's printed as-is:`n$raw"
    }
}

# 2. Read the audit log for the lookback window, newest first, up to 1,000 events
$headers = @{ Authorization = "Bearer $(Get-OidcAccessToken -AccountVariable 'Project.markharrison.OIDC.Account' -Server $server)" }
$from    = [Uri]::EscapeDataString((Get-Date).ToUniversalTime().AddHours(-$lookbackHours).ToString("o"))
$events  = [Collections.Generic.List[object]]::new()
$skip    = 0
do {
    try {
        $page = Invoke-RestMethod -Uri "$server/api/events?from=$from&includeSystem=true&skip=$skip&take=100" -Headers $headers
    } catch {
        throw "Couldn't read the audit log. The OIDC service account needs EventView. $($_.ErrorDetails.Message)"
    }
    $page.Items | ForEach-Object { $events.Add($_) }
    $skip += 100
} while ($page.Items.Count -eq 100 -and $skip -lt 1000)
if ($skip -ge 1000) { Write-Warning "More than 1,000 events in the last $lookbackHours hours. Only the newest 1,000 are summarised." }

# Rejected webhook calls are audited in the space, not at system level, so the read above misses
# them. Ask for that one category in this space rather than reading every deployment and runbook run.
$spaceId = $OctopusParameters["Octopus.Space.Id"]
try {
    $spaceEvents = (Invoke-RestMethod -Uri "$server/api/events?spaces=$spaceId&eventCategories=WebhookTriggerRejected&from=$from&take=200" -Headers $headers).Items
    $seen = @{}; $events | ForEach-Object { $seen[$_.Id] = $true }
    $spaceEvents | Where-Object { -not $seen.ContainsKey($_.Id) } | ForEach-Object { $events.Add($_) }
} catch {
    Write-Warning "Couldn't read rejected webhook calls in $spaceId. The OIDC service account needs EventView in this space. $($_.ErrorDetails.Message)"
}

$logins   = @($events | Where-Object { $_.Category -like "Login*" })
# Webhook calls Octopus turned away (wrong or missing secret). The docs say these are audited with
# the caller's IP but don't name the category, so match on the category or the message.
$rejected = @($events | Where-Object {
    "$($_.Category)" -match 'Webhook' -or
    ("$($_.Message)" -match 'webhook' -and "$($_.Message)" -match 'unauthori[sz]ed|invalid|incorrect|missing|denied|reject|fail')
})
# OIDC token exchanges are audited as "Created" events. Summarise them on their own rather than
# listing each one as a change.
$oidc     = @($events | Where-Object { "$($_.Message)" -match '^OIDC token exchanged' })
$identity = @($events | Where-Object {
    $_.Category -notlike "Login*" -and "$($_.Message)" -notmatch '^OIDC token exchanged' -and
    (@($_.RelatedDocumentIds) -match '^(Users|Teams|ApiKeys|ScopedUserRoles|UserRoles)-').Count -gt 0
})

Write-Host "==== Access audit: last $lookbackHours hours ($($events.Count) audit events read) ===="

# 3. Sign-ins
$ok = @($logins | Where-Object { $_.Category -eq "LoginSucceeded" -and $ignoreUsers -notcontains $_.Username })
Write-Host ""
Write-Host "-- Successful sign-ins --"
if ($ok.Count -eq 0) { Write-Host "None." }
$ok | Group-Object Username | Sort-Object Count -Descending | ForEach-Object {
    $last = $_.Group | Sort-Object { [DateTimeOffset]::Parse("$($_.Occurred)") } -Descending | Select-Object -First 1
    $ips  = @($_.Group.IpAddress | Where-Object { $_ } | Select-Object -Unique)
    Write-Host ("{0,-35} {1,3} sign-in(s), last {2}{3}" -f $_.Name, $_.Count, (Format-Local $last.Occurred),
        $(if ($ips) { ", from $($ips -join ', ')" }))
}

$bad = @($logins | Where-Object { $_.Category -in "LoginFailed", "LoginBanned" })
Write-Host ""
Write-Host "-- Failed and banned sign-ins --"
if ($bad.Count -eq 0) { Write-Host "None." }
foreach ($e in $bad) {
    Write-Host ("{0}  {1,-13} {2,-30} {3}" -f (Format-Local $e.Occurred), $e.Category, $e.Username, $e.IpAddress)
}

# 4. Rejected webhook calls
Write-Host ""
Write-Host "-- Rejected webhook calls --"
if ($rejected.Count -eq 0) { Write-Host "None." }
foreach ($e in $rejected) {
    Write-Host ("{0}  from {1,-15} {2}" -f (Format-Local $e.Occurred), $(if ($e.IpAddress) { $e.IpAddress } else { "unknown IP" }), $e.Message)
}

# 5. OIDC token exchanges, per identity and space
Write-Host ""
Write-Host "-- OIDC token exchanges --"
if ($oidc.Count -eq 0) { Write-Host "None." }
$oidc | Group-Object {
    if ("$($_.Message)" -match 'on behalf of (.+?), matching to OIDC identity (.+)$') { "$($Matches[1]) via '$($Matches[2])'" } else { "$($_.Message)" }
} | Sort-Object Count -Descending | ForEach-Object {
    $last = $_.Group | Sort-Object { [DateTimeOffset]::Parse("$($_.Occurred)") } -Descending | Select-Object -First 1
    Write-Host ("{0,3} x  {1}, last {2}" -f $_.Count, $_.Name, (Format-Local $last.Occurred))
}

# 6. Changes to users, teams, roles and API keys
Write-Host ""
Write-Host "-- Changes to users, teams and API keys --"
if ($identity.Count -eq 0) { Write-Host "None." }
foreach ($e in $identity) {
    Write-Host ("{0}  {1,-10} by {2}: {3}" -f (Format-Local $e.Occurred), $e.Category, $e.Username, $e.Message)
}

# 7. Things worth a look
$flags = @()
foreach ($g in ($rejected | Group-Object { if ($_.IpAddress) { $_.IpAddress } else { "an unknown IP" } })) {
    $flags += "$($g.Count) webhook call(s) with a wrong or missing secret from $($g.Name)"
}
foreach ($g in ($bad | Group-Object Username | Where-Object { $_.Count -ge $failLimit })) {
    $flags += "$($g.Count) failed sign-ins for '$($g.Name)'"
}
foreach ($g in ($bad | Where-Object { $_.IpAddress } | Group-Object IpAddress | Where-Object { $_.Count -ge $failLimit })) {
    $flags += "$($g.Count) failed sign-ins from $($g.Name)"
}
foreach ($e in $ok) {
    $local = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::Parse("$($e.Occurred)"), $london)
    $weekend = $local.DayOfWeek -in [DayOfWeek]::Saturday, [DayOfWeek]::Sunday
    if (-not $e.IsService -and ($weekend -or $local.Hour -lt $dayStart -or $local.Hour -ge $dayEnd)) {
        $flags += "'$($e.Username)' signed in out of hours ($(Format-Local $e.Occurred))"
    }
}
$newUsers = @($identity | Where-Object { $_.Category -eq "Created" -and "$($_.Message)" -match '^User .+ has been created' })
foreach ($e in $newUsers) { $flags += "New user: $($e.Message)" }

Write-Host ""
Write-Host "-- Worth a look --"
if ($flags.Count -eq 0) { Write-Host "Nothing unusual." }
$flags | Select-Object -Unique | ForEach-Object { Write-Warning $_ }

$people = @($ok.Username | Select-Object -Unique).Count
Write-Highlight "Access audit ($lookbackHours h): $($ok.Count) sign-ins by $people user(s), $($bad.Count) failed, $($rejected.Count) rejected webhook call(s), $($oidc.Count) OIDC token exchange(s), $($identity.Count) user/team/key change(s), $(@($flags | Select-Object -Unique).Count) flag(s)."
$global:LASTEXITCODE = 0
