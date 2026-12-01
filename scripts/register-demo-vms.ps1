# Register the shared demo VMs' Tentacles with this instance as well as demo
# Step type: Run an Azure CLI script (PowerShell), on a worker (octopusdeploy/worker-tools works)
#
# 1. Checks every VM is registered in demo.octopus.app, healthy, and a listening Tentacle.
#    If any isn't, it fails before changing anything.
# 2. Health checks any VMs already registered here with the same Tentacle thumbprint as demo.
#    Those that are healthy already trust this instance, so their Tentacles are left alone.
# 3. For the rest, adds this instance's thumbprint to the Tentacle's trust list and restarts it
#    (az vm run-command), running the VMs in parallel.
# 4. Creates or updates each target here, using the VM's Azure DNS name. An existing target with
#    the same name is updated in place, so it keeps its ID, policy, tenants and history, and is
#    re-enabled if the Friday clean-up disabled it.
# 5. Health checks every target. If any VM failed along the way, the step fails at the end.
#
# Running it again is safe: VMs that are already set up only get their target details refreshed.
#
# Project variables:
#   Project.Azure.Account               Azure account, bound to the step's Azure account field
#   Project.demo.OIDC.Account           Generic OIDC account for demo.octopus.app (view targets)
#   Project.markharrison.OIDC.Account   Generic OIDC account for this instance
#                                       (view/create/edit targets, view environments, create tasks)
#   Project.Demo.ServerUrl              https://demo.octopus.app
#   Project.Demo.SpaceName              Demo space name
#   Project.Octopus.Thumbprint          This instance's thumbprint (Configuration > Thumbprint)
#   Project.Vm.Environments             VM-to-environment map, one entry per VM, comma-separated.
#                                       Use | for more than one environment on a VM. For example:
#                                       demo-app-1=production,demo-iis-1=development,demo-iis-2=test,
#                                       demo-iis-3=production,demo-iis-4=production,
#                                       demo-java=development|test|production
#   Project.Vm.ResourceGroup            Optional, resource group of the VMs (defaults to Project.Demo.Aks.ResourceGroup)
#   Project.Vm.ExtraTags                Optional tags added to every VM, on top of the tags copied from demo
#   Project.Vm.LinuxTentacleInstance    Optional, Linux Tentacle instance name (default Tentacle)
#   Project.Vm.Parallelism              Optional, how many VMs to update at once (default 6)
#   Project.Vm.LinkedTargets            Optional, other targets on the same VMs, comma-separated (e.g.
#                                       retail-pos-api-1,retail-pos-api-2). Re-enabled if Disable Demo VMs disabled
#                                       them; their thumbprints are updated by the later steps in this runbook.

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

function Get-Target {
    param([string]$Server, [string]$SpaceId, [string]$Name, [hashtable]$Headers)
    $n = [uri]::EscapeDataString($Name)
    (Invoke-RestMethod -Uri "$Server/api/$SpaceId/machines?partialName=$n&take=100" -Headers $Headers).Items |
        Where-Object { $_.Name -eq $Name }
}

function Split-List([string]$Value) {
    @(($Value ?? "") -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# Runs one Octopus health check task on the given targets and waits for it to finish
function Invoke-HealthCheck {
    param([string[]]$MachineIds)
    $task = @{
        Name        = "Health"
        Description = "Health check of shared demo VMs"
        SpaceId     = $spaceId
        Arguments   = @{ Timeout = "00:05:00"; MachineIds = @($MachineIds) }
    } | ConvertTo-Json -Depth 5
    $t = Invoke-RestMethod -Method Post -Uri "$server/api/tasks" -Headers $headers -Body $task -ContentType "application/json"
    Write-Host "Running health check ($($t.Id)) on $($MachineIds.Count) target(s)..."
    do {
        Start-Sleep -Seconds 10
        $t = Invoke-RestMethod -Uri "$server/api/tasks/$($t.Id)" -Headers $headers
    } until ($t.IsCompleted)
}

# Optional variables: fall back to the default when the variable is missing OR set to an empty value
# (?? only catches missing ones, and an empty Linux instance name breaks the Tentacle command line)
function Get-OptionalValue([string]$Name, [string]$Default) {
    $v = $OctopusParameters[$Name]
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

$healthyStates = @("Healthy", "HasWarnings")

$required = "Project.Demo.ServerUrl","Project.Demo.SpaceName","Project.Octopus.Thumbprint","Project.Vm.Environments"
$missing = $required | Where-Object { [string]::IsNullOrWhiteSpace($OctopusParameters[$_]) }
if ($missing) { throw "Missing project variables: $($missing -join ', ')" }

$demoServer    = $OctopusParameters["Project.Demo.ServerUrl"].TrimEnd('/')
$demoSpaceName = $OctopusParameters["Project.Demo.SpaceName"]
$server        = $OctopusParameters["Octopus.Web.ServerUri"].TrimEnd('/')
$spaceId       = $OctopusParameters["Octopus.Space.Id"]
$spaceName     = $OctopusParameters["Octopus.Space.Name"]
$thumbprint    = $OctopusParameters["Project.Octopus.Thumbprint"].Trim()

# Parse "vm=env|env,vm=env" into an ordered map of VM name to environment names
$vmEnvMap = [ordered]@{}
foreach ($entry in Split-List $OctopusParameters["Project.Vm.Environments"]) {
    $parts = $entry -split '=', 2
    if ($parts.Count -ne 2 -or -not $parts[0].Trim() -or -not $parts[1].Trim()) {
        throw "Can't read '$entry' in Project.Vm.Environments. Use vm=environment, e.g. demo-iis-1=development."
    }
    $vmEnvMap[$parts[0].Trim()] = @($parts[1] -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
$vmNames = @($vmEnvMap.Keys)

$extraTags     = Split-List $OctopusParameters["Project.Vm.ExtraTags"]
$resourceGroup = Get-OptionalValue "Project.Vm.ResourceGroup" (Get-OptionalValue "Project.Demo.Aks.ResourceGroup" "")
$linuxInstance = Get-OptionalValue "Project.Vm.LinuxTentacleInstance" "Tentacle"
$throttle      = [int](Get-OptionalValue "Project.Vm.Parallelism" "6")
if ([string]::IsNullOrWhiteSpace($resourceGroup)) { throw "Set Project.Vm.ResourceGroup (or Project.Demo.Aks.ResourceGroup)." }
if ($thumbprint -notmatch '^[0-9A-Fa-f]{40}$') { throw "Project.Octopus.Thumbprint doesn't look like a 40-character thumbprint." }

# Demo side
$demoHeaders = @{ Authorization = "Bearer $(Get-OidcAccessToken -AccountVariable 'Project.demo.OIDC.Account' -Server $demoServer)" }
$n = [uri]::EscapeDataString($demoSpaceName)
$demoSpace = (Invoke-RestMethod -Uri "$demoServer/api/spaces?partialName=$n&take=100" -Headers $demoHeaders).Items |
             Where-Object { $_.Name -eq $demoSpaceName } | Select-Object -First 1
if (-not $demoSpace) { throw "Space '$demoSpaceName' not found in $demoServer." }

# This instance
$headers = @{ Authorization = "Bearer $(Get-OidcAccessToken -AccountVariable 'Project.markharrison.OIDC.Account' -Server $server)" }
$allEnvs = Invoke-RestMethod -Uri "$server/api/$spaceId/environments/all" -Headers $headers

# Look up every environment named in the map up front (by name or slug, case-insensitive)
$envIdByName = @{}
foreach ($e in ($vmEnvMap.Values | ForEach-Object { $_ } | Select-Object -Unique)) {
    $match = $allEnvs | Where-Object { $_.Name -eq $e -or $_.Slug -eq $e } | Select-Object -First 1
    if (-not $match) { throw "Environment '$e' not found in $spaceName." }
    $envIdByName[$e] = $match.Id
}
$policy = (Invoke-RestMethod -Uri "$server/api/$spaceId/machinepolicies/all" -Headers $headers) |
          Where-Object { $_.IsDefault } | Select-Object -First 1

# 1. Pre-check: every VM must be in demo, healthy and listening, before anything is changed
$demoTargets = @{}
$notReady    = @()
foreach ($vm in $vmNames) {
    $t = Get-Target -Server $demoServer -SpaceId $demoSpace.Id -Name $vm -Headers $demoHeaders | Select-Object -First 1
    if (-not $t) { $notReady += "$vm isn't registered in demo"; continue }
    if ($healthyStates -notcontains $t.HealthStatus) { $notReady += "$vm is $($t.HealthStatus) in demo"; continue }
    if ($t.Endpoint.CommunicationStyle -ne "TentaclePassive") { $notReady += "$vm is a $($t.Endpoint.CommunicationStyle) target in demo, not a listening Tentacle"; continue }
    Write-Host "${vm}: $($t.HealthStatus) in demo at $($t.Endpoint.Uri)"
    $demoTargets[$vm] = $t
}
if ($notReady.Count -gt 0) {
    throw "Not all demo VMs are ready, so nothing was changed:`n - $($notReady -join "`n - ")"
}

# 2. Which VMs already trust this instance? A target here with the same Tentacle thumbprint as demo
#    that passes a health check proves the Tentacle trusts us, so it doesn't need touching.
$existingByVm = @{}
foreach ($vm in $vmNames) {
    $found = @(Get-Target -Server $server -SpaceId $spaceId -Name $vm -Headers $headers)
    if ($found.Count -gt 1) { Write-Warning "$($found.Count) targets are named '$vm' in $spaceName. Using $($found[0].Id)." }
    if ($found.Count -gt 0) { $existingByVm[$vm] = $found[0] }
}

$alreadyTrusted = @{}
$candidates = @($vmNames | Where-Object {
    $existingByVm.Contains($_) -and $existingByVm[$_].Endpoint.Thumbprint -eq $demoTargets[$_].Endpoint.Thumbprint
})
if ($candidates.Count -gt 0) {
    Write-Host "Checking $($candidates.Count) VM(s) already registered here: $($candidates -join ', ')"
    Invoke-HealthCheck -MachineIds @($candidates | ForEach-Object { $existingByVm[$_].Id })
    foreach ($vm in $candidates) {
        $now = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($existingByVm[$vm].Id)" -Headers $headers
        if ($healthyStates -contains $now.HealthStatus) {
            $alreadyTrusted[$vm] = $true
            Write-Host "${vm}: $($now.HealthStatus) here with demo's thumbprint, so its Tentacle won't be touched."
        } else {
            Write-Host "${vm}: $($now.HealthStatus) here, so it will be trusted again."
        }
    }
}

$registered = @()
$problems   = @()

# 3. Look up each VM's DNS name, and add trust where needed. az vm run-command takes 30-60 seconds
#    per VM, so the VMs run in parallel. Each VM's output is printed together once it finishes.
$toTrust = @($vmNames | Where-Object { -not $alreadyTrusted.Contains($_) })
Write-Host "Adding trust and restarting Tentacles on $($toTrust.Count) VM(s), up to $throttle at a time. $($alreadyTrusted.Count) already trusted."
$vmResults = $vmNames | ForEach-Object -ThrottleLimit $throttle -Parallel {
    $ErrorActionPreference = "Stop"
    $vm            = $_
    $resourceGroup = $using:resourceGroup
    $thumbprint    = $using:thumbprint
    $linuxInstance = $using:linuxInstance
    $targets       = $using:demoTargets
    $trusted       = $using:alreadyTrusted
    $ep            = $targets[$vm].Endpoint
    $result = [pscustomobject]@{
        Vm       = $vm
        Uri      = $null
        Problem  = $null
        Log      = [Collections.Generic.List[string]]::new()
        Warnings = [Collections.Generic.List[string]]::new()
    }

    try {
        $vmInfo = az vm show --show-details --resource-group $resourceGroup --name $vm `
                  --query "{os:storageProfile.osDisk.osType, fqdns:fqdns}" -o json --only-show-errors | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or -not $vmInfo.os) { throw "not found in resource group '$resourceGroup'" }

        # Use the VM's Azure DNS name rather than demo's IP address, keeping demo's port
        $demoUri = [uri]$ep.Uri
        $fqdn = $vmInfo.fqdns -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1
        if ($fqdn) {
            $result.Uri = "https://${fqdn}:$($demoUri.Port)/"
        } else {
            $result.Uri = $ep.Uri
            $result.Warnings.Add("$vm has no Azure DNS name, so its IP address from demo is used: $($ep.Uri)")
        }
        $result.Log.Add("Tentacle URL: $($result.Uri) ($($vmInfo.os))")

        if ($trusted.Contains($vm)) {
            $result.Log.Add("Tentacle already trusts this instance. Skipped trust and restart.")
        } else {
            if ($vmInfo.os -eq "Windows") {
                $cmdId  = "RunPowerShellScript"
                $script = "`$t = 'C:\Program Files\Octopus Deploy\Tentacle\Tentacle.exe'; " +
                          "& `$t configure --instance Tentacle --trust=$thumbprint --console; " +
                          "if (`$LASTEXITCODE -ne 0) { throw 'Tentacle configure failed' }; " +
                          "& `$t service --instance Tentacle --restart --console; " +
                          "if (`$LASTEXITCODE -ne 0) { throw 'Tentacle restart failed' }; Write-Output TRUST_OK"
            } else {
                $cmdId  = "RunShellScript"
                $script = "set -e; /opt/octopus/tentacle/Tentacle configure --instance $linuxInstance --trust=$thumbprint; " +
                          "/opt/octopus/tentacle/Tentacle service --instance $linuxInstance --restart; echo TRUST_OK"
            }
            $run = az vm run-command invoke --resource-group $resourceGroup --name $vm --command-id $cmdId `
                   --scripts $script -o json --only-show-errors | ConvertFrom-Json
            if ($LASTEXITCODE -ne 0) { throw "az vm run-command failed" }
            $output = ($run.value | ForEach-Object { $_.message }) -join "`n"
            $result.Log.Add($output.Trim())
            # az reports success even when the script on the VM fails, so look for the marker it prints at the end
            if ($output -notmatch 'TRUST_OK') { throw "the trust/restart script on the VM didn't finish. See its output above." }
        }
    }
    catch {
        $result.Problem = "${vm}: $($_.Exception.Message)"
    }
    $result
}

# 4. Create or update each target here (quick, so done one at a time, in the order of the map)
foreach ($r in ($vmResults | Sort-Object { [array]::IndexOf($vmNames, $_.Vm) })) {
    $vm = $r.Vm
    Write-Host "---- $vm ----"
    $r.Log      | ForEach-Object { Write-Host $_ }
    $r.Warnings | ForEach-Object { Write-Warning $_ }
    if ($r.Problem) { $problems += $r.Problem; continue }

    $demoTarget = $demoTargets[$vm]
    $envIds     = @($vmEnvMap[$vm] | ForEach-Object { $envIdByName[$_] })
    $roles      = @(@($demoTarget.Roles) + $extraTags | Select-Object -Unique)

    if ($existingByVm.Contains($vm)) {
        # Update in place, so the target keeps its ID, policy, tenants and history
        $m = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($existingByVm[$vm].Id)" -Headers $headers
        if ($m.Endpoint.CommunicationStyle -eq "TentaclePassive") {
            $m.Endpoint.Uri        = $r.Uri
            $m.Endpoint.Thumbprint = $demoTarget.Endpoint.Thumbprint
        } else {
            $m.Endpoint = @{ CommunicationStyle = "TentaclePassive"; Uri = $r.Uri; Thumbprint = $demoTarget.Endpoint.Thumbprint }
        }
        $m.EnvironmentIds = $envIds
        $m.Roles          = $roles
        if ($m.IsDisabled) {
            $m.IsDisabled = $false
            Write-Host "Re-enabling '$vm' (it was disabled by the Friday clean-up)."
        }
        $saved = Invoke-RestMethod -Method Put -Uri "$server/api/$spaceId/machines/$($m.Id)" -Headers $headers `
                 -Body ($m | ConvertTo-Json -Depth 10) -ContentType "application/json"
        Write-Host "Updated '$vm' ($($saved.Id)) in $($vmEnvMap[$vm] -join ', ') with tags $($saved.Roles -join ', ')."
    } else {
        $body = @{
            Name                            = $vm
            EnvironmentIds                  = $envIds
            Roles                           = $roles
            TenantedDeploymentParticipation = "Untenanted"
            MachinePolicyId                 = $policy.Id
            Endpoint                        = @{ CommunicationStyle = "TentaclePassive"; Uri = $r.Uri; Thumbprint = $demoTarget.Endpoint.Thumbprint }
        } | ConvertTo-Json -Depth 5
        $saved = Invoke-RestMethod -Method Post -Uri "$server/api/$spaceId/machines" -Headers $headers -Body $body -ContentType "application/json"
        Write-Host "Registered '$vm' in $spaceName ($($saved.Id)) in $($vmEnvMap[$vm] -join ', ') with tags $($saved.Roles -join ', ')."
    }
    $registered += $saved
}

# Re-enable linked targets that the Friday clean-up disabled. Their thumbprints are updated by the
# "Update retail-pos-api-*" steps that run after this one.
foreach ($name in (Split-List $OctopusParameters["Project.Vm.LinkedTargets"])) {
    foreach ($t in @(Get-Target -Server $server -SpaceId $spaceId -Name $name -Headers $headers)) {
        if (-not $t.IsDisabled) { continue }
        $lm = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($t.Id)" -Headers $headers
        $lm.IsDisabled = $false
        Invoke-RestMethod -Method Put -Uri "$server/api/$spaceId/machines/$($lm.Id)" -Headers $headers `
            -Body ($lm | ConvertTo-Json -Depth 10) -ContentType "application/json" | Out-Null
        Write-Host "Re-enabled linked target '$name' ($($lm.Id))."
    }
}

# 5. Health check every target once
if ($registered.Count -gt 0) {
    Invoke-HealthCheck -MachineIds @($registered.Id)
    foreach ($m in $registered) {
        $now = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($m.Id)" -Headers $headers
        Write-Host "$($now.Name): $($now.HealthStatus)"
        if ($healthyStates -notcontains $now.HealthStatus) {
            $problems += "$($now.Name) is $($now.HealthStatus) here"
        }
    }
}

if ($problems.Count -gt 0) {
    throw "$($registered.Count) of $($vmNames.Count) demo VMs registered, with problems:`n - $($problems -join "`n - ")"
}
Write-Highlight "$($registered.Count) of $($vmNames.Count) demo VMs registered in $spaceName ($($toTrust.Count) trusted this run, $($alreadyTrusted.Count) already trusted)."
$global:LASTEXITCODE = 0
