# Rotate a service account's API key
# Step type: Run a script (PowerShell), on a worker
# Runbook:   Rotate CI service account API key (Group infrastructure), run by a scheduled trigger
#
# Creates a new API key for the service account, then deletes its oldest keys so only the newest
# Project.KeyRotation.KeepKeys remain. Keeping more than one gives whatever uses the key an overlap
# window to pick up the new one. The runbook itself holds no long-lived key: it signs in through
# the Generic OIDC account.
#
# Each run writes "API key created" and "API key deleted" style entries to the audit log. The
# access audit subscription picks those up and calls the Access audit digest runbook's webhook.
#
# Project variables:
#   Project.markharrison.OIDC.Account     Generic OIDC account for this instance. Its service account
#                                         needs UserView and UserEdit (system permissions) to manage
#                                         another user's API keys.
#   Project.KeyRotation.ServiceAccount    Username of the service account whose key is rotated (e.g. svc-demo-ci)
#   Project.KeyRotation.KeepKeys          Optional, how many keys to keep, newest first (default 2)
#   Project.KeyRotation.KeyLifetimeMinutes  Optional, how long each new key lasts (default 50, at most 55).
#                                         Octopus won't let a key outlive the credential that creates it,
#                                         and the OIDC access token lasts about an hour. With the trigger
#                                         every 30 minutes, 50 minutes leaves about 20 minutes of overlap.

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

$accountName = $OctopusParameters["Project.KeyRotation.ServiceAccount"]
if ([string]::IsNullOrWhiteSpace($accountName)) { throw "Set Project.KeyRotation.ServiceAccount to the service account's username." }
$accountName  = $accountName.Trim()
$keepKeys     = [int](Get-OptionalValue "Project.KeyRotation.KeepKeys" "2")
$lifetimeMinutes = [int](Get-OptionalValue "Project.KeyRotation.KeyLifetimeMinutes" "50")
if ($keepKeys -lt 1) { throw "Project.KeyRotation.KeepKeys must be at least 1, or the new key would be deleted too." }

$server  = $OctopusParameters["Octopus.Web.ServerUri"].TrimEnd('/')
$taskId  = $OctopusParameters["Octopus.Task.Id"]
$headers = @{ Authorization = "Bearer $(Get-OidcAccessToken -AccountVariable 'Project.markharrison.OIDC.Account' -Server $server)" }

# Find the service account by username (or display name)
$f    = [uri]::EscapeDataString($accountName)
$user = (Invoke-RestMethod -Uri "$server/api/users?filter=$f&take=100" -Headers $headers).Items |
        Where-Object { $_.Username -eq $accountName -or $_.DisplayName -eq $accountName } | Select-Object -First 1
if (-not $user) { throw "User '$accountName' not found in $server, or the OIDC service account can't see users (needs UserView)." }
if (-not $user.IsService) { throw "'$accountName' is a person, not a service account. This runbook only rotates service account keys." }
if (-not $user.IsActive) { throw "'$accountName' is inactive, so there's nothing to rotate." }
Write-Host "Rotating API keys for $($user.DisplayName) ($($user.Id))."

# 1. Create the new key. Expires uses the same format as the portal (UTC, millisecond precision).
#    A key can't outlive the credential that creates it: here, the OIDC access token (about an hour).
if ($lifetimeMinutes -lt 5 -or $lifetimeMinutes -gt 55) { throw "Project.KeyRotation.KeyLifetimeMinutes must be between 5 and 55, because a key can't outlive the OIDC access token that creates it (it's $lifetimeMinutes)." }
$expires = [DateTime]::UtcNow.AddMinutes($lifetimeMinutes).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
# Same shape as the request the web portal sends when you create a key by hand
$body = [ordered]@{
    Purpose     = "Rotated by $($OctopusParameters['Octopus.Runbook.Name']) ($taskId)"
    Expires     = $expires
    ActorType   = "User"
    AccessLevel = "FullAccess"
} | ConvertTo-Json -Compress
Write-Host "Requesting a key that expires $expires ($lifetimeMinutes minutes)."
try {
    $created = Invoke-RestMethod -Method Post -Uri "$server/api/users/$($user.Id)/apikeys" -Headers $headers -Body $body -ContentType "application/json"
} catch {
    $status = [int]$_.Exception.Response.StatusCode
    if ($status -in 401, 403) {
        throw "Couldn't create an API key for '$accountName' (HTTP $status). The OIDC service account needs UserEdit. $($_.ErrorDetails.Message)"
    }
    throw "Octopus rejected the new API key for '$accountName' (HTTP $status). Request body: $body`n$($_.ErrorDetails.Message)"
}
# The secret only comes back once, in this response. A real rotation would hand it to a secret store
# here (Azure Key Vault, AWS Secrets Manager, a GitHub secret). The demo drops it and never logs it.
$newKeyId = $created.Id
$created.ApiKey = $null
$created = $null
Write-Host "Created key $newKeyId, expiring $expires."

# 2. Keep the newest $keepKeys keys and delete the rest, oldest first
$keys = @((Invoke-RestMethod -Uri "$server/api/users/$($user.Id)/apikeys?take=100" -Headers $headers).Items |
          Sort-Object { [DateTimeOffset]::Parse("$($_.Created)") } -Descending)
$remove = @($keys | Select-Object -Skip $keepKeys | Where-Object { $_.Id -ne $newKeyId })
foreach ($k in ($remove | Sort-Object { [DateTimeOffset]::Parse("$($_.Created)") })) {
    Invoke-RestMethod -Method Delete -Uri "$server/api/users/$($user.Id)/apikeys/$($k.Id)" -Headers $headers | Out-Null
    Write-Host "Deleted key $($k.Id) ('$($k.Purpose)', created $($k.Created))."
}

Write-Highlight "Rotated the API key for $accountName. $([Math]::Min($keys.Count, $keepKeys)) key(s) active, $($remove.Count) deleted."
$global:LASTEXITCODE = 0
