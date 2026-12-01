# Step 1: Check the shared demo cluster exists in demo.octopus.app
# Step type: Run a script (PowerShell), on a worker
#
# Project variables:
#   Project.demo.OIDC.Account        Generic OIDC account. Audience = service account ID on demo.octopus.app
#   Project.Demo.ServerUrl          https://demo.octopus.app
#   Project.Demo.SpaceName          Name of the demo space; its ID is looked up
#   Project.Demo.Aks.ClusterName    AKS cluster name. Demo registers its agent target under this name.
#   Project.Demo.RequireHealthy     True to require a healthy target, not just one that exists (default True)
#   Project.Demo.WaitMinutes        How long to keep checking before failing (default 30)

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

$server         = $OctopusParameters["Project.Demo.ServerUrl"].TrimEnd('/')
$spaceName      = $OctopusParameters["Project.Demo.SpaceName"]
$targetName     = $OctopusParameters["Project.Demo.Aks.ClusterName"]
$requireHealthy = ($OctopusParameters["Project.Demo.RequireHealthy"] ?? "True") -eq "True"
$waitMinutes    = [int]($OctopusParameters["Project.Demo.WaitMinutes"] ?? "30")

# Look up the demo space ID from its name
$token   = Get-OidcAccessToken -AccountVariable "Project.demo.OIDC.Account" -Server $server
$headers = @{ Authorization = "Bearer $token" }
$n       = [uri]::EscapeDataString($spaceName)
$space   = (Invoke-RestMethod -Uri "$server/api/spaces?partialName=$n&take=100" -Headers $headers).Items |
           Where-Object { $_.Name -eq $spaceName } | Select-Object -First 1
if (-not $space) { throw "Space '$spaceName' not found in $server, or the service account can't see it." }
$spaceId = $space.Id
Write-Host "Demo space '$spaceName' is $spaceId."

$deadline = (Get-Date).AddMinutes($waitMinutes)
$healthyStates = @("Healthy", "HasWarnings")

while ($true) {
    $token   = Get-OidcAccessToken -AccountVariable "Project.demo.OIDC.Account" -Server $server
    $headers = @{ Authorization = "Bearer $token" }
    $name    = [uri]::EscapeDataString($targetName)
    $target  = (Invoke-RestMethod -Uri "$server/api/$spaceId/machines?partialName=$name&take=100" -Headers $headers).Items |
               Where-Object { $_.Name -eq $targetName } | Select-Object -First 1

    if ($target -and (-not $requireHealthy -or $healthyStates -contains $target.HealthStatus)) {
        Write-Highlight "Demo cluster '$targetName' found in $server ($($target.HealthStatus))."
        break
    }

    $state = if ($target) { "exists but is $($target.HealthStatus)" } else { "not found" }
    if ((Get-Date) -ge $deadline) {
        throw "Demo cluster '$targetName' $state in $server after $waitMinutes minutes."
    }
    Write-Host "Demo cluster '$targetName' $state. Checking again in 2 minutes."
    Start-Sleep -Seconds 120
}
