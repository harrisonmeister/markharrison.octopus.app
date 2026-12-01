# Register the shared demo VMs' Tentacles with this instance as well as demo
# Step type: Run an Azure CLI script (PowerShell), on a worker (octopusdeploy/worker-tools works)
#
# 1. Checks every VM is registered in demo.octopus.app, healthy, and a listening Tentacle.
#    If any isn't, it fails before changing anything.
# 2. Adds this instance's thumbprint to every VM's Tentacle trust list and restarts it (az vm run-command),
#    running the VMs in parallel. Then registers each one as a listening target in this space,
#    using its Azure DNS name, replacing any old target with the same name.
# 3. Health check everything just registered. A Tentacle can take a while to come back after its
#    restart (the Linux one especially), so retry the ones that aren't healthy yet with a back-off.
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

if ($registered.Count -gt 0) {
    $healthyStates = @("Healthy", "HasWarnings")
    $pending = @($registered)
    $delays  = @(15, 30, 60, 120)   # seconds to wait before each retry, about 4 minutes in total

    for ($attempt = 0; $attempt -le $delays.Count -and $pending.Count -gt 0; $attempt++) {
        if ($attempt -gt 0) {
            $wait = $delays[$attempt - 1]
            Write-Host "$($pending.Count) target(s) not healthy yet: $($pending.Name -join ', '). Retrying in $wait seconds (retry $attempt of $($delays.Count))."
            Start-Sleep -Seconds $wait
        }
        Invoke-HealthCheck -MachineIds $pending.Id

        $stillPending = @()
        foreach ($m in $pending) {
            $now = Invoke-RestMethod -Uri "$server/api/$spaceId/machines/$($m.Id)" -Headers $headers
            Write-Host "$($now.Name): $($now.HealthStatus)"
            if ($healthyStates -notcontains $now.HealthStatus) { $stillPending += $now }
        }
        $pending = $stillPending
    }

    foreach ($m in $pending) {
        $problems += "$($m.Name) is still $($m.HealthStatus) here after $($delays.Count) retries (check port 10933 in webserver-nsg)"
    }
}

if ($problems.Count -gt 0) {
    throw "$($registered.Count) of $($vmNames.Count) demo VMs registered, with problems:`n - $($problems -join "`n - ")"
}
Write-Highlight "$($registered.Count) of $($vmNames.Count) demo VMs registered in $spaceName."
$global:LASTEXITCODE = 0
