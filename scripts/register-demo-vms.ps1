# Register the shared demo VMs' Tentacles with this instance as well as demo
# Step type: Run an Azure CLI script (PowerShell), on a worker (octopusdeploy/worker-tools works)
#
# 1. Checks every VM is registered in demo.octopus.app, healthy, and a listening Tentacle.
#    If any isn't, it fails before changing anything.
# 2. Adds this instance's thumbprint to every VM's Tentacle trust list and restarts it (az vm run-command),
#    running the VMs in parallel. Then registers each one as a listening target in this space,
#    using its Azure DNS name, replacing any old target with the same name.
# 3. Health checks the new targets. If any VM failed along the way, the step fails at the end.
#
# Project variables:
#   Project.Azure.Account               Azure account, bound to the step's Azure account field
#   Project.demo.OIDC.Account           Generic OIDC account for demo.octopus.app (view targets)
#   Project.markharrison.OIDC.Account   Generic OIDC account for this instance
#                                       (view/create/delete targets, view environments, create tasks)
#   Project.Demo.ServerUrl              https://demo.octopus.app
#   Project.Demo.SpaceName              Demo space name
#   Project.Octopus.Thumbprint          This instance's thumbprint (Configuration > Thumbprint)
#   Project.Vm.Environments             VM-to-environment map, one entry per VM, comma-separated.
#                                       Use | for more than one environment on a VM. For example:
#                                       demo-app-1=production,demo-iis-1=development,demo-iis-2=test,
#                                       demo-iis-3=production,demo-iis-4=production,
#                                       demo-java=development|test|production
#   Project.Vm.ResourceGroup            Resource group of the VMs (optional, defaults to Project.Demo.Aks.ResourceGroup)
#   Project.Vm.ExtraTags                Optional tags added to every VM, on top of the tags copied from demo
#   Project.Vm.LinuxTentacleInstance    Optional, Linux Tentacle instance name (default Tentacle)
#   Project.Vm.Parallelism              Optional, how many VMs to update at once (default 6)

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
$resourceGroup = $OctopusParameters["Project.Vm.ResourceGroup"] ?? $OctopusParameters["Project.Demo.Aks.ResourceGroup"]
$linuxInstance = $OctopusParameters["Project.Vm.LinuxTentacleInstance"] ?? "Tentacle"
$throttle      = [int]($OctopusParameters["Project.Vm.Parallelism"] ?? "6")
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
    if (@("Healthy", "HasWarnings") -notcontains $t.HealthStatus) { $notReady += "$vm is $($t.HealthStatus) in demo"; continue }
    if ($t.Endpoint.CommunicationStyle -ne "TentaclePassive") { $notReady += "$vm is a $($t.Endpoint.CommunicationStyle) target in demo, not a listening Tentacle"; continue }
    Write-Host "$vm`: $($t.HealthStatus) in demo at $($t.Endpoint.Uri)"
    $demoTargets[$vm] = $t
}
if ($notReady.Count -gt 0) {
    throw "Not all demo VMs are ready, so nothing was changed:`n - $($notReady -join "`n - ")"
}

$registered = @()
$problems   = @()

# 2a. Trust this instance on every VM in parallel. az vm run-command takes 30-60 seconds per VM,
#     so this is the slow part. Each VM's output is collected and printed once it finishes.
Write-Host "Adding trust and restarting Tentacles on $($vmNames.Count) VMs in parallel (up to $throttle at a time)..."
$vmResults = $vmNames | ForEach-Object -ThrottleLimit $throttle -Parallel {
    $ErrorActionPreference = "Stop"
    $vm            = $_
    $resourceGroup = $using:resourceGroup
    $thumbprint    = $using:thumbprint
    $linuxInstance = $using:linuxInstance
    $targets       = $using:demoTargets
    $ep            = $targets[$vm].Endpoint
    $result = [pscustomobject]@{ Vm = $vm; Uri = $null; Problem = $null; Log = [Collections.Generic.List[string]]::new(); Warnings = [Collections.Generic.List[string]]::new() }

    try {
        $vmInfo = az vm show --show-details --resource-group $resourceGroup --name $vm `
                  --query "{os:storageProfile.osDisk.osType, fqdns:fqdns}" -o json --only-show-errors | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or -not $vmInfo.os) { throw "not found in resource group '$resourceGroup'" }

        # Use the VM's Azure DNS name rather than demo's IP address, keeping demo's port
        $demoUri = [uri]$ep.Uri
        $fqdn = ($vmInfo.fqdns -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1)
        if ($fqdn) { $result.Uri = "https://${fqdn}:$($demoUri.Port)/" }
        else {
            $result.Uri = $ep.Uri
            $result.Warnings.Add("$vm has no Azure DNS name, so its IP address from demo is used: $($ep.Uri)")
        }
        $result.Log.Add("Tentacle URL: $($result.Uri) ($($vmInfo.os))")

        if ($vmInfo.os -eq "Windows") {
            $cmdId  = "RunPowerShellScript"
            $script = "`$t = 'C:\Program Files\Octopus Deploy\Tentacle\Tentacle.exe'; " +
                      "& `$t configure --instance Tentacle --trust=$thumbprint --console; " +
                      "if (`$LASTEXITCODE -ne 0) { throw 'Tentacle configure failed' }; " +
                      "& `$t service --instance Tentacle --restart --console"
        } else {
            $cmdId  = "RunShellScript"
            $script = "set -e; /opt/octopus/tentacle/Tentacle configure --instance $linuxInstance --trust=$thumbprint; " +
                      "/opt/octopus/tentacle/Tentacle service --instance $linuxInstance --restart"
        }

        $run = az vm run-command invoke --resource-group $resourceGroup --name $vm --command-id $cmdId `
               --scripts $script -o json --only-show-errors | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw "az vm run-command failed" }
        $run.value | ForEach-Object { if ($_.message) { $result.Log.Add($_.message.Trim()) } }
    }
    catch {
        $result.Problem = "${vm}: $($_.Exception.Message)"
    }
    $result
}

# 2b. Register each VM in this space (quick, so done one at a time), replacing any old target
foreach ($r in ($vmResults | Sort-Object { [array]::IndexOf($vmNames, $_.Vm) })) {
    $vm = $r.Vm
    Write-Host "---- $vm ----"
    $r.Log      | ForEach-Object { Write-Host $_ }
    $r.Warnings | ForEach-Object { Write-Warning $_ }
    if ($r.Problem) { $problems += $r.Problem; continue }

    $demoTarget = $demoTargets[$vm]
    foreach ($old in @(Get-Target -Server $server -SpaceId $spaceId -Name $vm -Headers $headers)) {
        Invoke-RestMethod -Method Delete -Uri "$server/api/$spaceId/machines/$($old.Id)" -Headers $headers | Out-Null
        Write-Host "Removed old target '$vm' ($($old.Id))."
    }

    $body = @{
        Name                            = $vm
        EnvironmentIds                  = @($vmEnvMap[$vm] | ForEach-Object { $envIdByName[$_] })
        Roles                           = @(@($demoTarget.Roles) + $extraTags | Select-Object -Unique)
        TenantedDeploymentParticipation = "Untenanted"
        MachinePolicyId                 = $policy.Id
        Endpoint                        = @{ CommunicationStyle = "TentaclePassive"; Uri = $r.Uri; Thumbprint = $demoTarget.Endpoint.Thumbprint }
    } | ConvertTo-Json -Depth 5
    $new = Invoke-RestMethod -Method Post -Uri "$server/api/$spaceId/machines" -Headers $headers -Body $body -ContentType "application/json"
    Write-Host "Registered '$vm' in $spaceName ($($new.Id)) in $($vmEnvMap[$vm] -join ', ') with tags $($new.Roles -join ', ')."
    $registered += $new
}

# 3. Health checks the new targets. If any VM failed along the way, the step fails at the end.
#
# Project variables:
#   Project.Azure.Account               Azure account, bound to the step's Azure account field
#   Project.demo.OIDC.Account           Generic OIDC account for demo.octopus.app (view targets)
#   Project.markharrison.OIDC.Account   Generic OIDC account for this instance
#                                       (view/create/delete targets, view environments, create tasks)
#   Project.Demo.ServerUrl              https://demo.octopus.app
#   Project.Demo.SpaceName              Demo space name
#   Project.Octopus.Thumbprint          This instance's thumbprint (Configuration > Thumbprint)
#   Project.Vm.Environments             VM-to-environment map, one entry per VM, comma-separated.
#                                       Use | for more than one environment on a VM. For example:
#                                       demo-app-1=production,demo-iis-1=development,demo-iis-2=test,
#                                       demo-iis-3=production,demo-iis-4=production,
#                                       demo-java=development|test|production
#   Project.Vm.ResourceGroup            Resource group of the VMs (optional, defaults to Project.Demo.Aks.ResourceGroup)
#   Project.Vm.ExtraTags                Optional tags added to every VM, on top of the tags copied from demo
#   Project.Vm.LinuxTentacleInstance    Optional, Linux Tentacle instance name (default Tentacle)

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
$resourceGroup = $OctopusParameters["Project.Vm.ResourceGroup"] ?? $OctopusParameters["Project.Demo.Aks.ResourceGroup"]
$linuxInstance = $OctopusParameters["Project.Vm.LinuxTentacleInstance"] ?? "Tentacle"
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
    if (@("Healthy", "HasWarnings") -notcontains $t.HealthStatus) { $notReady += "$vm is $($t.HealthStatus) in demo"; continue }
    if ($t.Endpoint.CommunicationStyle -ne "TentaclePassive") { $notReady += "$vm is a $($t.Endpoint.CommunicationStyle) target in demo, not a listening Tentacle"; continue }
    Write-Host "$vm`: $($t.HealthStatus) in demo at $($t.Endpoint.Uri)"
    $demoTargets[$vm] = $t
}
if ($notReady.Count -gt 0) {
    throw "Not all demo VMs are ready, so nothing was changed:`n - $($notReady -join "`n - ")"
}

$registered = @()
$problems   = @()

foreach ($vm in $vmNames) {
    Write-Host "---- $vm ----"

    $demoTarget = $demoTargets[$vm]
    $ep         = $demoTarget.Endpoint

    # 2. Trust this instance and restart the Tentacle
    $vmInfo = az vm show --show-details --resource-group $resourceGroup --name $vm `
              --query "{os:storageProfile.osDisk.osType, fqdns:fqdns}" -o json --only-show-errors | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or -not $vmInfo.os) { $problems += "$vm not found in resource group '$resourceGroup'"; continue }
    $osType = $vmInfo.os

    # Use the VM's Azure DNS name rather than demo's IP address, keeping demo's port
    $demoUri  = [uri]$ep.Uri
    $fqdn     = ($vmInfo.fqdns -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1)
    $tentacleUri = if ($fqdn) { "https://${fqdn}:$($demoUri.Port)/" } else { $ep.Uri }
    if (-not $fqdn) { Write-Warning "$vm has no Azure DNS name, so its IP address from demo is used: $($ep.Uri)" }
    Write-Host "Tentacle URL: $tentacleUri"

    if ($osType -eq "Windows") {
        $cmdId  = "RunPowerShellScript"
        $script = "`$t = 'C:\Program Files\Octopus Deploy\Tentacle\Tentacle.exe'; " +
                  "& `$t configure --instance Tentacle --trust=$thumbprint --console; " +
                  "if (`$LASTEXITCODE -ne 0) { throw 'Tentacle configure failed' }; " +
                  "& `$t service --instance Tentacle --restart --console"
    } else {
        $cmdId  = "RunShellScript"
        $script = "set -e; /opt/octopus/tentacle/Tentacle configure --instance $linuxInstance --trust=$thumbprint; " +
                  "/opt/octopus/tentacle/Tentacle service --instance $linuxInstance --restart"
    }

    Write-Host "Adding trust on $vm ($osType) and restarting the Tentacle..."
    $result = az vm run-command invoke --resource-group $resourceGroup --name $vm --command-id $cmdId `
              --scripts $script -o json --only-show-errors | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { $problems += "run-command failed on $vm"; continue }
    $result.value | ForEach-Object { if ($_.message) { Write-Host $_.message.Trim() } }

    # Register in this space, replacing any old target with the same name
    foreach ($old in @(Get-Target -Server $server -SpaceId $spaceId -Name $vm -Headers $headers)) {
        Invoke-RestMethod -Method Delete -Uri "$server/api/$spaceId/machines/$($old.Id)" -Headers $headers | Out-Null
        Write-Host "Removed old target '$vm' ($($old.Id))."
    }

    $body = @{
        Name                            = $vm
        EnvironmentIds                  = @($vmEnvMap[$vm] | ForEach-Object { $envIdByName[$_] })
        Roles                           = @(@($demoTarget.Roles) + $extraTags | Select-Object -Unique)
        TenantedDeploymentParticipation = "Untenanted"
        MachinePolicyId                 = $policy.Id
        Endpoint                        = @{ CommunicationStyle = "TentaclePassive"; Uri = $tentacleUri; Thumbprint = $ep.Thumbprint }
    } | ConvertTo-Json -Depth 5
    $new = Invoke-RestMethod -Method Post -Uri "$server/api/$spaceId/machines" -Headers $headers -Body $body -ContentType "application/json"
    Write-Host "Registered '$vm' in $spaceName ($($new.Id)) in $($vmEnvMap[$vm] -join ', ') with tags $($new.Roles -join ', ')."
    $registered += $new
}

# 3. Health check everything just registered
if ($registered.Count -gt 0) {
    $task = @{
        Name        = "Health"
        Description = "Health check of shared demo VMs"
        SpaceId     = $spaceId
        Arguments   = @{ Timeout = "00:05:00"; MachineIds = @($registered.Id) }
    } | ConvertTo-Json -Depth 5
    $t = Invoke-RestMethod -Method Post -Uri "$server/api/tasks" -Headers $headers -Body $task -ContentType "application/json"
    Write-Host "Running health check ($($t.Id))..."
    do {
        Start-Sleep -Seconds 10
        $t = Invoke-RestMethod -Uri "$server/api/tasks/$($t.Id)" -Headers $headers
    } until ($t.IsCompleted)

    foreach ($m in $registered) {
        $now = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($m.Id)" -Headers $headers
        Write-Host "$($now.Name): $($now.HealthStatus)"
        if (@("Healthy", "HasWarnings") -notcontains $now.HealthStatus) {
            $problems += "$($now.Name) is $($now.HealthStatus) here (check port 10933 in webserver-nsg)"
        }
    }
}

if ($problems.Count -gt 0) {
    throw "$($registered.Count) of $($vmNames.Count) demo VMs registered, with problems:`n - $($problems -join "`n - ")"
}
Write-Highlight "$($registered.Count) of $($vmNames.Count) demo VMs registered in $spaceName."
$global:LASTEXITCODE = 0
