# Step 2: Register this instance's Kubernetes agent in the shared demo cluster
# Step type: Run an Azure CLI script (PowerShell), on a worker with helm 3.16+ and kubectl
#
# Project variables:
#   Project.markharrison.OIDC.Account    Generic OIDC account. Audience = service account ID on this instance.
#                           The service account needs to create and delete targets in this space.
#   Project.Azure.Account   Azure account variable. Bind it to the step's Azure account field.
#                           Needs access to the demo AKS cluster.
#   Project.Demo.Aks.ResourceGroup  Resource group of the demo AKS cluster
#   Project.Demo.Aks.ClusterName    Name of the demo AKS cluster
#   Project.Agent.Name              Target name on this instance, e.g. demo-aks-main
#   Project.Agent.Namespace         octopus-agent-markharrison-octopus-app
#   Project.Agent.HelmRelease       markharrison-octopus-app-aks-main
#   Project.Agent.ChartVersion      4.*.* (v4 dropped the built-in NFS server; the cluster default ReadWriteOnce storage is used)
#   Project.Agent.Environments      development,test,staging,production,security,dr
#   Project.Agent.Tags              demo-k8s-cluster
#   Project.Agent.Tenants           Optional, tenants to connect the target to, comma-separated (names)
#   Project.Agent.TenantTags        Optional, tenant tags to connect the target to, comma-separated
#                                   (canonical "Tag Set/Tag" form)
#   Project.Agent.TenantedDeploymentParticipation
#                                   Optional: Untenanted, TenantedOrUntenanted or Tenanted. Defaults to
#                                   TenantedOrUntenanted when tenants or tenant tags are set, else Untenanted
#   Project.DockerHub.Account       Username/password account variable for Docker Hub (chart and image pulls).
#                           Use a read-only personal access token as the password.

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

# Fail early if a variable is missing. An empty value would be dropped from the helm
# command line and shift the other arguments, which gives confusing helm errors.
$required = "Project.Agent.Name","Project.Agent.Namespace","Project.Agent.HelmRelease","Project.Agent.ChartVersion",
            "Project.Agent.Environments","Project.Demo.Aks.ClusterName","Project.Demo.Aks.ResourceGroup"
$missing = $required | Where-Object { [string]::IsNullOrWhiteSpace($OctopusParameters[$_]) }
if ($missing) { throw "Missing project variables: $($missing -join ', ')" }

# This instance and space come from system variables, so nothing is hardcoded
$server     = $OctopusParameters["Octopus.Web.ServerUri"].TrimEnd('/')
$serverHost = ([uri]$server).Host
$spaceId    = $OctopusParameters["Octopus.Space.Id"]
$spaceName  = $OctopusParameters["Octopus.Space.Name"]

$agentName = $OctopusParameters["Project.Agent.Name"]
$namespace = $OctopusParameters["Project.Agent.Namespace"]
$release   = $OctopusParameters["Project.Agent.HelmRelease"]
$chartVer  = $OctopusParameters["Project.Agent.ChartVersion"]
$envs      = @($OctopusParameters["Project.Agent.Environments"] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$tags      = @($OctopusParameters["Project.Agent.Tags"] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$tenants   = @(($OctopusParameters["Project.Agent.Tenants"] ?? "") -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$tenantTags = @(($OctopusParameters["Project.Agent.TenantTags"] ?? "") -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$participation = $OctopusParameters["Project.Agent.TenantedDeploymentParticipation"]
if ([string]::IsNullOrWhiteSpace($participation)) {
    $participation = if ($tenants.Count -gt 0 -or $tenantTags.Count -gt 0) { "TenantedOrUntenanted" } else { "Untenanted" }
}
if (@("Untenanted", "TenantedOrUntenanted", "Tenanted") -notcontains $participation) {
    throw "Project.Agent.TenantedDeploymentParticipation must be Untenanted, TenantedOrUntenanted or Tenanted (got '$participation')."
}

# 1. Cluster credentials. Swap this block if the demo cluster is reached another way.
$kubeconfig = Join-Path ([IO.Path]::GetTempPath()) "kubeconfig-$([guid]::NewGuid())"
az aks get-credentials --resource-group $OctopusParameters["Project.Demo.Aks.ResourceGroup"] `
    --name $OctopusParameters["Project.Demo.Aks.ClusterName"] --file $kubeconfig --overwrite-existing --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Couldn't get credentials for the demo AKS cluster." }
$env:KUBECONFIG = $kubeconfig

$valuesFile = Join-Path ([IO.Path]::GetTempPath()) "agent-values-$([guid]::NewGuid()).json"
try {
    # 2. Token for this instance
    $token   = Get-OidcAccessToken -AccountVariable "Project.markharrison.OIDC.Account" -Server $server
    $headers = @{ Authorization = "Bearer $token" }

    # 3. If this instance's namespace or release is already in the cluster, leave it alone
    kubectl get namespace $namespace *> $null
    $namespaceExists = $LASTEXITCODE -eq 0
    helm status $release --namespace $namespace *> $null
    $releaseExists = $LASTEXITCODE -eq 0

    if ($namespaceExists -or $releaseExists) {
        $found = @()
        if ($namespaceExists) { $found += "namespace '$namespace'" }
        if ($releaseExists)   { $found += "Helm release '$release'" }
        Write-Warning "Skipped agent install: $($found -join ' and ') already in the demo cluster. Remove them if the agent needs reinstalling."
        # helm status / kubectl get left a non-zero exit code; reset it so the step passes with a warning
        $global:LASTEXITCODE = 0
        return
    }

    # 4. The cluster was rebuilt, so any target with this name is last week's. Remove it.
    $existing = @(Get-Target -Server $server -SpaceId $spaceId -Name $agentName -Headers $headers)
    foreach ($m in $existing) {
        Invoke-RestMethod -Method Delete -Uri "$server/api/$spaceId/machines/$($m.Id)" -Headers $headers | Out-Null
        Write-Host "Removed stale target '$($m.Name)' ($($m.Id))."
    }

    # 5. Docker Hub auth: log helm in for the chart, and create the pull secret the agent pods use
    $dhUser = $OctopusParameters["Project.DockerHub.Account.Username"]
    $dhPass = $OctopusParameters["Project.DockerHub.Account.Password"]
    if ([string]::IsNullOrWhiteSpace($dhUser) -or [string]::IsNullOrWhiteSpace($dhPass)) { throw "Project.DockerHub.Account isn't set, or isn't a username/password account variable." }
    # helm and kubectl write progress ("Login Succeeded", "Pulled:", API warnings) to stderr, which
    # Octopus flags as a warning. Merge it into the normal log and judge success by exit code instead.
    $out = $dhPass | helm registry login registry-1.docker.io --username $dhUser --password-stdin 2>&1
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Host "$_" }
    if ($code -ne 0) { throw "helm registry login to Docker Hub failed." }

    kubectl create namespace $namespace --dry-run=client -o yaml | kubectl apply -f - | Out-Null
    kubectl create secret docker-registry dockerhub --namespace $namespace `
        --docker-server=https://index.docker.io/v1/ --docker-username=$dhUser --docker-password=$dhPass `
        --dry-run=client -o yaml | kubectl apply -f - | Out-Null
    if ($LASTEXITCODE -ne 0) {
        kubectl delete namespace $namespace --wait=false | Out-Null
        throw "Couldn't create the dockerhub pull secret in '$namespace'."
    }

    # 6. Install. Values go in a file so the token isn't on the command line.
    @{
        agent = @{
            acceptEula           = "Y"
            space                = $spaceName
            serverUrl            = "$server/"
            serverCommsAddresses = @("https://polling.$serverHost/")
            bearerToken          = $token
            name                 = $agentName
            deploymentTarget     = @{
                enabled = $true
                initial = @{
                    environments                    = $envs
                    tags                            = $tags
                    tenants                         = $tenants
                    tenantTags                      = $tenantTags
                    tenantedDeploymentParticipation = $participation
                }
            }
        }
        kubernetesMonitor = @{
            enabled      = $true
            registration = @{ serverApiUrl = "$server/"; serverAccessToken = $token; spaceId = $spaceId; machineName = $agentName }
            monitor      = @{ serverGrpcUrl = "grpc://${serverHost}:8443" }
        }
        imagePullSecrets = @(@{ name = "dockerhub" })
    } | ConvertTo-Json -Depth 10 | Set-Content -Path $valuesFile

    # Helm 4 renamed --atomic to --rollback-on-failure
    $helmMajor = [int]((helm version --template '{{.Version}}') -replace '^v(\d+).*', '$1')
    $rollback  = if ($helmMajor -ge 4) { "--rollback-on-failure" } else { "--atomic" }

    Write-Host "Installing agent '$agentName' into namespace '$namespace' (Helm $helmMajor)."
    $out = helm install $release oci://registry-1.docker.io/octopusdeploy/kubernetes-agent `
        --version $chartVer --namespace $namespace --create-namespace `
        $rollback --timeout 10m -f $valuesFile 2>&1
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Host "$_" }
    if ($code -ne 0) {
        # This run created the namespace, so remove it. Otherwise the next run would skip the install.
        Write-Host "Removing namespace '$namespace' after the failed install."
        kubectl delete namespace $namespace --wait=false | Out-Null
        throw "helm install failed."
    }

    # 7. Confirm the target registered and went healthy
    $deadline = (Get-Date).AddMinutes(5)
    do {
        Start-Sleep -Seconds 20
        $target = Get-Target -Server $server -SpaceId $spaceId -Name $agentName -Headers $headers | Select-Object -First 1
        $state  = if ($target) { $target.HealthStatus } else { "not registered yet" }
        Write-Host "Target '$agentName': $state"
    } until (($target -and @("Healthy", "HasWarnings") -contains $target.HealthStatus) -or (Get-Date) -ge $deadline)

    if (-not $target) { throw "Helm install finished but '$agentName' didn't register within 5 minutes." }
    Write-Highlight "Agent '$agentName' registered in $spaceName ($($target.HealthStatus))."
    $global:LASTEXITCODE = 0
}
finally {
    Remove-Item $valuesFile, $kubeconfig -ErrorAction SilentlyContinue
}
