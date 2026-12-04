#requires -Version 5.1
<#
.SYNOPSIS
Deploy the local monOpus client to Windows servers, one server at a time.
.EXAMPLE
.\action_scripts\Deploy-Monitor-Host.ps1 -ComputerName 'srv01', 'srv02'
.EXAMPLE
.\action_scripts\Deploy-Monitor-Host.ps1 -ComputerListPath C:\Temp\servers.txt -Credential (Get-Credential)
#>
[CmdletBinding(DefaultParameterSetName = 'Names')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Names')]
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,

    [Parameter(Mandatory = $true, ParameterSetName = 'File')]
    [ValidateNotNullOrEmpty()]
    [string]$ComputerListPath,

    [string]$SourcePath = (Join-Path $PSScriptRoot '..'),
    [string]$ApiKey,
    [PSCredential]$Credential,

    [ValidateRange(10, 1800)]
    [int]$RegistrationTimeoutSeconds = 120
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -eq 'Core') {
    throw 'Run this script in Windows PowerShell 5.1 (powershell.exe).'
}

$sourceRoot = (Resolve-Path -LiteralPath $SourcePath).ProviderPath
foreach ($required in @('Monitor-Host.ps1', 'action_scripts\setup\Install-Monitor-Host.ps1',
        'action_scripts\setup\Monitor-Host-Service.cs')) {
    if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot $required) -PathType Leaf)) {
        throw "Required source file not found: $required (source: $sourceRoot)"
    }
}

if ($PSCmdlet.ParameterSetName -eq 'File') {
    $entries = @(Get-Content -LiteralPath $ComputerListPath)
}
else { $entries = $ComputerName }
$targets = @($entries | ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -Unique)
if ($targets.Count -eq 0) { throw 'The server list is empty.' }

# Reuse only the API key. Never send the source configuration or its host ID.
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    $sourceConfig = Join-Path $sourceRoot 'main.cfg'
    if (Test-Path -LiteralPath $sourceConfig -PathType Leaf) {
        $ApiKey = [string](Get-Content -LiteralPath $sourceConfig -Raw | ConvertFrom-Json).api_key
    }
}
if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    $secureKey = Read-Host 'monOpus API key' -AsSecureString
    $keyPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureKey)
    try { $ApiKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($keyPointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($keyPointer) }
}
if ([string]::IsNullOrWhiteSpace($ApiKey)) { throw 'The API key must be non-empty.' }

function Copy-DeploymentPayload {
    param([string]$From, [string]$To)

    New-Item -ItemType Directory -Path $To -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $From -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Links are not supported in the deployment source: $($item.FullName)"
        }
        if ($item.PSIsContainer) {
            if ($item.Name -in @('.git', '.agents', '.codex', 'tmp')) { continue }
            Copy-DeploymentPayload -From $item.FullName -To (Join-Path $To $item.Name)
        }
        elseif ($item.Name -ne 'main.cfg' -and $item.Extension -ne '.log' -and
                $item.Name -ne 'Monitor-Host-Service.exe') {
            Copy-Item -LiteralPath $item.FullName -Destination $To -Force
        }
    }
}

$stageName = 'MonOpus-deploy-' + [guid]::NewGuid().ToString('N')
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$payload = Join-Path $tempRoot $stageName
if ($payload.StartsWith($sourceRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The source folder must not contain the temporary deployment directory. Move the client to its installation folder first.'
}
$results = @()

try {
    # Take one snapshot so every server receives the same files.
    Copy-DeploymentPayload -From $sourceRoot -To $payload
    $monitorHash = (Get-FileHash -LiteralPath (Join-Path $payload 'Monitor-Host.ps1') -Algorithm SHA256).Hash

    foreach ($target in $targets) {
        $session = $null
        $remote = $null
        $step = 'Connect'
        try {
            Write-Host "[$target] Connecting through WinRM."
            $sessionParameters = @{
                ComputerName = $target
                ConfigurationName = 'Microsoft.PowerShell'
                SessionOption = New-PSSessionOption -OpenTimeout 15000 -OperationTimeout 240000
            }
            if ($Credential) { $sessionParameters.Credential = $Credential }
            $session = New-PSSession @sessionParameters
            $step = 'Preflight'
            $remote = Invoke-Command -Session $session -ArgumentList $env:COMPUTERNAME, $stageName -ScriptBlock {
                param($SourceComputer, $StageName)
                $ErrorActionPreference = 'Stop'
                if ($env:COMPUTERNAME -ieq $SourceComputer) {
                    throw 'The source server cannot also be a deployment target.'
                }
                if ($PSVersionTable.PSVersion -lt [version]'5.1' -or $PSVersionTable.PSEdition -eq 'Core') {
                    throw 'The target requires Windows PowerShell 5.1.'
                }
                $principal = New-Object Security.Principal.WindowsPrincipal(
                    [Security.Principal.WindowsIdentity]::GetCurrent())
                if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                    throw 'The remote account must have administrator rights.'
                }
                if (-not ${env:ProgramFiles(x86)}) { throw 'A 64-bit Windows server is required.' }
                $root = Join-Path ${env:ProgramFiles(x86)} 'MonOpus'
                $stage = Join-Path ([IO.Path]::GetTempPath()) $StageName
                New-Item -ItemType Directory -Path $stage | Out-Null
                [pscustomobject]@{ Root = $root; Stage = $stage }
            }

            $step = 'Copy'
            Write-Host "[$target] Copying files without main.cfg to a temporary directory."
            Copy-Item -Path (Join-Path $payload '*') -Destination $remote.Stage -ToSession $session -Recurse -Force

            $step = 'Install'
            Write-Host "[$target] Installing the client in $($remote.Root)."
            Invoke-Command -Session $session -ArgumentList $remote.Stage, $remote.Root, $ApiKey -ScriptBlock {
                param($Stage, $Root, $Key)
                $ErrorActionPreference = 'Stop'
                $service = Get-Service -Name 'MonOpusMonitorHost' -ErrorAction SilentlyContinue
                if ($service -and $service.Status -ne 'Stopped') {
                    Stop-Service -Name $service.Name
                    $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
                }
                New-Item -ItemType Directory -Path $Root -Force | Out-Null
                # The payload has no main.cfg; keep an existing target's identity on reruns.
                Copy-Item -Path (Join-Path $Stage '*') -Destination $Root -Recurse -Force
                & (Join-Path $Root 'action_scripts\setup\Install-Monitor-Host.ps1') -ApiKey $Key
            } | Out-Host

            $step = 'Replace monitor and verify'
            Write-Host "[$target] Replacing Monitor-Host.ps1 after installation and restarting the service."
            $verification = Invoke-Command -Session $session -ArgumentList $remote.Stage, $remote.Root,
                $monitorHash, $RegistrationTimeoutSeconds -ScriptBlock {
                param($Stage, $Root, $ExpectedHash, $TimeoutSeconds)
                $ErrorActionPreference = 'Stop'
                $serviceName = 'MonOpusMonitorHost'
                Stop-Service -Name $serviceName
                (Get-Service -Name $serviceName).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
                $monitor = Join-Path $Root 'Monitor-Host.ps1'
                # Temporary workaround for an outdated Monitor-Host.ps1 in the installation package.
                Copy-Item -LiteralPath (Join-Path $Stage 'Monitor-Host.ps1') -Destination $monitor -Force
                if ((Get-FileHash -LiteralPath $monitor -Algorithm SHA256).Hash -ne $ExpectedHash) {
                    throw 'Monitor-Host.ps1 does not match the source after copying.'
                }
                Start-Service -Name $serviceName
                (Get-Service -Name $serviceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))

                Write-Host "Waiting up to $TimeoutSeconds seconds for the monitoring point ID."
                $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
                $pointId = $null
                do {
                    # The monitor writes this file during registration; retry partial reads.
                    try {
                        $config = Get-Content -LiteralPath (Join-Path $Root 'main.cfg') -Raw | ConvertFrom-Json
                        $pointId = [string]$config.id
                    }
                    catch { $pointId = $null }
                    if (-not [string]::IsNullOrWhiteSpace($pointId)) { break }
                    Start-Sleep -Seconds 2
                } while ((Get-Date) -lt $deadline)
                if ([string]::IsNullOrWhiteSpace($pointId)) {
                    throw "No monitoring point ID within $TimeoutSeconds seconds. Check $Root\monitor-host-service.log and API connectivity. The installed service has been left running."
                }
                if ((Get-Service -Name $serviceName).Status -ne 'Running') {
                    throw 'The service is no longer running after registration.'
                }
                if ((Get-FileHash -LiteralPath $monitor -Algorithm SHA256).Hash -ne $ExpectedHash) {
                    throw 'Monitor-Host.ps1 changed again after the service restart.'
                }
                [pscustomobject]@{ PointId = $pointId; Service = 'Running' }
            }
            $results += [pscustomobject]@{
                ComputerName = $target; Success = $true; Step = 'Complete'
                Details = "Service $($verification.Service); point ID $($verification.PointId); SHA256 matches source"
            }
            Write-Host "[$target] Deployment completed."
        }
        catch {
            $message = $_.Exception.Message.Replace($ApiKey, '[hidden]')
            Write-Warning "[$target] $step failed: $message"
            $results += [pscustomobject]@{
                ComputerName = $target; Success = $false; Step = $step; Details = $message
            }
        }
        finally {
            if ($session) {
                if ($remote) {
                    try {
                        Invoke-Command -Session $session -ArgumentList $remote.Stage, $stageName -ScriptBlock {
                            param($Stage, $StageName)
                            $ErrorActionPreference = 'Stop'
                            $expected = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) $StageName))
                            if ([IO.Path]::GetFullPath($Stage) -ine $expected -or
                                    $StageName -notmatch '^MonOpus-deploy-[0-9a-f]{32}$') {
                                throw 'Refusing to remove an unexpected staging directory.'
                            }
                            Remove-Item -LiteralPath $expected -Recurse -Force
                        }
                    }
                    catch { Write-Warning "[$target] Could not remove temporary deployment files: $($_.Exception.Message)" }
                }
                Remove-PSSession -Session $session -ErrorAction SilentlyContinue
            }
        }
    }
}
finally {
    $resolvedPayload = [IO.Path]::GetFullPath($payload)
    if ((Split-Path -Path $resolvedPayload -Parent).TrimEnd('\') -ieq $tempRoot -and
            (Split-Path -Path $resolvedPayload -Leaf) -match '^MonOpus-deploy-[0-9a-f]{32}$' -and
            (Test-Path -LiteralPath $resolvedPayload)) {
        Remove-Item -LiteralPath $resolvedPayload -Recurse -Force
    }
}

$results | Format-Table ComputerName, Success, Step, Details -AutoSize -Wrap | Out-Host
if (@($results | Where-Object { -not $_.Success }).Count -gt 0) {
    throw 'Deployment failed on one or more servers. See the table above; the remaining servers were still processed.'
}
