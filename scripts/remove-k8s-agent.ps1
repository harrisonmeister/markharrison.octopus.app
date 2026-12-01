# Remove this instance's Kubernetes agent from the shared demo cluster
# Step type: Run an Azure CLI script (PowerShell), on a worker with helm and kubectl
# (the octopusdeploy/worker-tools image works)
#
# Removes, in order, whatever exists:
#   1. The Helm release in the demo cluster
#   2. The agent's namespace
#   3. The agent's target in this Octopus space
# If the cluster has already been torn down, it skips 1 and 2 with a warning and still removes the target.
#
# Project variables (same as the install runbook):
#   Project.Azure.Account               Azure account, bound to the step's Azure account field
#   Project.markharrison.OIDC.Account   Generic OIDC account; service account needs MachineView and MachineDelete
#   Project.Demo.Aks.ClusterName        AKS cluster name
#   Project.Demo.Aks.ResourceGroup      AKS resource group
#   Project.Agent.Name                  Target name in this space
#   Project.Agent.Namespace             Agent namespace in the cluster
#   Project.Agent.HelmRelease           Helm release name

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

# Run a native command, send its stderr to the normal log, and return its exit code
function Invoke-Native {
    param([scriptblock]$Command)
    $out = & $Command 2>&1
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Host "$_" }
    return $code
}

$required = "Project.Agent.Name","Project.Agent.Namespace","Project.Agent.HelmRelease",
            "Project.Demo.Aks.ClusterName","Project.Demo.Aks.ResourceGroup"
$missing = $required | Where-Object { [string]::IsNullOrWhiteSpace($OctopusParameters[$_]) }
if ($missing) { throw "Missing project variables: $($missing -join ', ')" }

$server        = $OctopusParameters["Octopus.Web.ServerUri"].TrimEnd('/')
$spaceId       = $OctopusParameters["Octopus.Space.Id"]
$spaceName     = $OctopusParameters["Octopus.Space.Name"]
$agentName     = $OctopusParameters["Project.Agent.Name"]
$namespace     = $OctopusParameters["Project.Agent.Namespace"]
$release       = $OctopusParameters["Project.Agent.HelmRelease"]
$clusterName   = $OctopusParameters["Project.Demo.Aks.ClusterName"]
$resourceGroup = $OctopusParameters["Project.Demo.Aks.ResourceGroup"]

$kubeconfig = Join-Path ([IO.Path]::GetTempPath()) "kubeconfig-$([guid]::NewGuid())"
try {
    # 1 and 2: the cluster side, only if the cluster still exists
    az aks show --resource-group $resourceGroup --name $clusterName --only-show-errors *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "AKS cluster '$clusterName' not found in '$resourceGroup'. Skipping the Helm release and namespace."
    }
    else {
        az aks get-credentials --resource-group $resourceGroup --name $clusterName `
            --file $kubeconfig --overwrite-existing --only-show-errors | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Couldn't get credentials for AKS cluster '$clusterName'." }
        $env:KUBECONFIG = $kubeconfig

        helm status $release --namespace $namespace *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Uninstalling Helm release '$release' from '$namespace'."
            if ((Invoke-Native { helm uninstall $release --namespace $namespace --wait --timeout 5m }) -ne 0) {
                throw "helm uninstall of '$release' failed."
            }
        } else {
            Write-Host "Helm release '$release' not found. Nothing to uninstall."
        }

        kubectl get namespace $namespace *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Deleting namespace '$namespace'."
            if ((Invoke-Native { kubectl delete namespace $namespace --wait=true --timeout=5m }) -ne 0) {
                throw "Deleting namespace '$namespace' failed."
            }
        } else {
            Write-Host "Namespace '$namespace' not found. Nothing to delete."
        }
    }

    # 3: the target in this Octopus space
    $token   = Get-OidcAccessToken -AccountVariable "Project.markharrison.OIDC.Account" -Server $server
    $headers = @{ Authorization = "Bearer $token" }
    $n       = [uri]::EscapeDataString($agentName)
    $targets = @((Invoke-RestMethod -Uri "$server/api/$spaceId/machines?partialName=$n&take=100" -Headers $headers).Items |
                 Where-Object { $_.Name -eq $agentName })

    if ($targets.Count -eq 0) {
        Write-Host "Target '$agentName' not found in $spaceName. Nothing to remove."
    }
    foreach ($t in $targets) {
        Invoke-RestMethod -Method Delete -Uri "$server/api/$spaceId/machines/$($t.Id)" -Headers $headers | Out-Null
        Write-Host "Removed target '$($t.Name)' ($($t.Id)) from $spaceName."
    }

    Write-Highlight "Agent '$agentName' cleaned up."
    $global:LASTEXITCODE = 0
}
finally {
    Remove-Item $kubeconfig -ErrorAction SilentlyContinue
}
