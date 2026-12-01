# Disable this instance's targets for the shared demo VMs before demo tears the VMs down
# Step type: Run a script (PowerShell), on a worker
#
# The VMs are rebuilt every week, so between teardown and the next Register Demo VMs run their
# targets would only show as Unavailable. Disabling them (rather than deleting them) keeps each
# target's ID, policy, tenants and history; Register Demo VMs updates and re-enables them.
# Targets that don't exist or are already disabled are skipped, so it's safe to run any time.
#
# Project variables:
#   Project.markharrison.OIDC.Account   Generic OIDC account for this instance (view/edit targets)
#   Project.Vm.Environments             Same VM-to-environment map as Register Demo VMs; only the VM names are used
#   Project.Vm.LinkedTargets            Optional, other targets on the same VMs to include, comma-separated,
#                                       e.g. retail-pos-api-1,retail-pos-api-2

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

if ([string]::IsNullOrWhiteSpace($OctopusParameters["Project.Vm.Environments"])) { throw "Missing project variable: Project.Vm.Environments" }

$server    = $OctopusParameters["Octopus.Web.ServerUri"].TrimEnd('/')
$spaceId   = $OctopusParameters["Octopus.Space.Id"]
$spaceName = $OctopusParameters["Octopus.Space.Name"]

# VM names are the keys of "vm=env|env,vm=env"
$vmNames = @($OctopusParameters["Project.Vm.Environments"] -split ',' |
             ForEach-Object { ($_ -split '=', 2)[0].Trim() } | Where-Object { $_ })

# Plus any other targets that live on the same VMs (e.g. the retail-pos-api targets)
$vmNames += @(($OctopusParameters["Project.Vm.LinkedTargets"] ?? "") -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$vmNames  = @($vmNames | Select-Object -Unique)

$headers = @{ Authorization = "Bearer $(Get-OidcAccessToken -AccountVariable 'Project.markharrison.OIDC.Account' -Server $server)" }

$disabled = 0
foreach ($vm in $vmNames) {
    $n = [uri]::EscapeDataString($vm)
    $targets = @((Invoke-RestMethod -Uri "$server/api/$spaceId/machines?partialName=$n&take=100" -Headers $headers).Items |
                 Where-Object { $_.Name -eq $vm })
    if ($targets.Count -eq 0) { Write-Host "${vm}: no target in $spaceName. Nothing to do."; continue }

    foreach ($t in $targets) {
        if ($t.IsDisabled) { Write-Host "${vm}: already disabled ($($t.Id))."; continue }
        $m = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($t.Id)" -Headers $headers
        $m.IsDisabled = $true
        Invoke-RestMethod -Method Put -Uri "$server/api/$spaceId/machines/$($m.Id)" -Headers $headers `
            -Body ($m | ConvertTo-Json -Depth 10) -ContentType "application/json" | Out-Null
        Write-Host "${vm}: disabled ($($m.Id))."
        $disabled++
    }
}

Write-Highlight "Disabled $disabled demo VM target(s) in $spaceName."
