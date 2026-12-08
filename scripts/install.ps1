$ErrorActionPreference = 'Stop'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("install.ps1: $Message")
    exit 1
}

function Normalize-EnvValue([object]$Value, [bool]$StripBearer = $false) {
    if ($null -eq $Value) { return '' }
    $text = ([string]$Value).Trim()
    if ($text.Length -ge 2) {
        $first = $text.Substring(0, 1)
        $last = $text.Substring($text.Length - 1, 1)
        if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
            $text = $text.Substring(1, $text.Length - 2)
        }
    }
    if ($StripBearer) {
        $text = [regex]::Replace($text, '^[Bb]earer\s+', '')
    }
    if ($text -eq '<YOUR_HUB_TOKEN>') { return '' }
    return $text
}

function Get-EnvFileValue([string]$Path, [string]$Key) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return ''
    }
    foreach ($rawLine in [System.IO.File]::ReadLines($Path)) {
        $line = ([string]$rawLine).TrimEnd("`r").Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }
        if ($line -match '^export\s+') {
            $line = [regex]::Replace($line, '^export\s+', '')
        }
        $eq = $line.IndexOf('=')
        if ($eq -lt 1) { continue }
        $name = $line.Substring(0, $eq).Trim()
        if ($name -cne $Key) { continue }
        $value = $line.Substring($eq + 1).Trim()
        $normalized = Normalize-EnvValue $value $true
        return $normalized
    }
    return ''
}

function Test-Sha256([object]$Value) {
    if ($null -eq $Value) { return $false }
    return (([string]$Value) -cmatch '^[0-9a-f]{64}$')
}

function Get-Sha256Hex([string]$FilePath) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $FilePath).Hash.ToLowerInvariant()
}

function Invoke-Download([string]$Uri, [string]$OutFile, [string]$AuthHeader = '') {
    try {
        $headers = @{}
        if (-not [string]::IsNullOrWhiteSpace($AuthHeader)) {
            $headers['Authorization'] = $AuthHeader
        }
        $requestParams = @{
            Uri = $Uri
            OutFile = $OutFile
            TimeoutSec = 120
            ErrorAction = 'Stop'
        }
        if ($headers.Count -gt 0) {
            $requestParams['Headers'] = $headers
        }
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            $requestParams['UseBasicParsing'] = $true
        }
        Invoke-WebRequest @requestParams | Out-Null
        return $true
    } catch {
        if (Test-Path -LiteralPath $OutFile) {
            Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
        }
        return $false
    }
}

if (($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') -and ($env:PROCESSOR_ARCHITEW6432 -ne 'AMD64')) {
    Fail "unsupported CPU architecture for peers-windows-amd64.exe: $env:PROCESSOR_ARCHITECTURE"
}

$binaryName = 'peers-windows-amd64.exe'
$brokerUrl = Normalize-EnvValue $env:CLAUDE_PEERS_BROKER_URL
$brokerAuth = Normalize-EnvValue $env:CLAUDE_PEERS_BROKER_AUTH $true
$hubToken = Normalize-EnvValue $env:CLAUDE_PEERS_HUB_TOKEN $true

$envCandidates = @(
    $env:PEERS_ENV_FILE,
    $env:PEERS_BRIDGE_ENV_FILE,
    (Join-Path $HOME '.peers-bridge\hub.env'),
    (Join-Path $HOME '.config\peers-bridge\hub.env')
)
foreach ($envFile in $envCandidates) {
    if ([string]::IsNullOrWhiteSpace($envFile) -or -not (Test-Path -LiteralPath $envFile -PathType Leaf)) { continue }
    if ([string]::IsNullOrWhiteSpace($brokerUrl)) {
        $brokerUrl = Normalize-EnvValue (Get-EnvFileValue $envFile 'CLAUDE_PEERS_BROKER_URL')
    }
    if ([string]::IsNullOrWhiteSpace($brokerAuth)) {
        $brokerAuth = Normalize-EnvValue (Get-EnvFileValue $envFile 'CLAUDE_PEERS_BROKER_AUTH') $true
    }
    if ([string]::IsNullOrWhiteSpace($hubToken)) {
        $hubToken = Normalize-EnvValue (Get-EnvFileValue $envFile 'CLAUDE_PEERS_HUB_TOKEN') $true
    }
}

$authToken = $brokerAuth
if ([string]::IsNullOrWhiteSpace($authToken)) { $authToken = $hubToken }
if ($brokerUrl -match '\s') { Fail 'CLAUDE_PEERS_BROKER_URL must not contain whitespace' }
if ($authToken -match '\s') { Fail 'hub token must not contain whitespace' }
$brokerUrl = $brokerUrl.TrimEnd('/')
if ($brokerUrl -and -not ($brokerUrl.StartsWith('http://') -or $brokerUrl.StartsWith('https://'))) {
    Fail 'CLAUDE_PEERS_BROKER_URL must start with http:// or https://'
}
$authHeader = ''
if (-not [string]::IsNullOrWhiteSpace($authToken)) {
    $authHeader = "Bearer $authToken"
}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$workDir = Join-Path ([IO.Path]::GetTempPath()) ('peers-install-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$downloadFile = Join-Path $workDir $binaryName
$sourceKind = ''

try {
    if (-not [string]::IsNullOrWhiteSpace($brokerUrl)) {
        $manifestPath = Join-Path $workDir 'manifest.json'
        if (Invoke-Download "$brokerUrl/api/bundle/manifest" $manifestPath $authHeader) {
            $manifest = $null
            try {
                $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            } catch {
                $manifest = $null
            }
            $expectedSha = ''
            if ($null -ne $manifest -and $null -ne $manifest.files) {
                $property = $manifest.files.PSObject.Properties[$binaryName]
                if ($null -ne $property -and $null -ne $property.Value) {
                    $expectedSha = ([string]$property.Value.sha256).ToLowerInvariant()
                }
            }
            if (Test-Sha256 $expectedSha) {
                if (Invoke-Download "$brokerUrl/api/bundle/$binaryName" $downloadFile $authHeader) {
                    $actualSha = Get-Sha256Hex $downloadFile
                    if ($actualSha -cne $expectedSha) {
                        Fail "SHA-256 mismatch for $binaryName from hub; refusing to install"
                    }
                    $sourceKind = 'hub'
                }
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($sourceKind)) {
        $releaseBase = Normalize-EnvValue $env:PEERS_RELEASE_BASE_URL
        if ([string]::IsNullOrWhiteSpace($releaseBase)) {
            $releaseBase = 'https://github.com/insightflo/peers-bridge/releases/latest/download'
        }
        $releaseBase = $releaseBase.TrimEnd('/')
        if (-not ($releaseBase.StartsWith('http://') -or $releaseBase.StartsWith('https://'))) {
            Fail 'PEERS_RELEASE_BASE_URL must start with http:// or https://'
        }
        $checksumsPath = Join-Path $workDir 'peers-checksums.txt'
        if (-not (Invoke-Download "$releaseBase/$binaryName" $downloadFile '')) {
            Fail "unable to download $binaryName from $releaseBase"
        }
        if (-not (Invoke-Download "$releaseBase/peers-checksums.txt" $checksumsPath '')) {
            Fail "unable to download peers-checksums.txt from $releaseBase"
        }
        $expectedSha = ''
        foreach ($line in Get-Content -LiteralPath $checksumsPath) {
            $parts = ([string]$line) -split '\s+'
            if ($parts.Count -ge 2) {
                $name = $parts[1].TrimStart('*')
                if ($name -ceq $binaryName) {
                    $expectedSha = $parts[0].ToLowerInvariant()
                    break
                }
            }
        }
        if (-not (Test-Sha256 $expectedSha)) {
            Fail "peers-checksums.txt does not contain a valid SHA-256 entry for $binaryName"
        }
        $actualSha = Get-Sha256Hex $downloadFile
        if ($actualSha -cne $expectedSha) {
            Fail "SHA-256 mismatch for $binaryName from release; refusing to install"
        }
        $sourceKind = 'release'
    }

    $installDir = Normalize-EnvValue $env:PEERS_INSTALL_DIR
    if ([string]::IsNullOrWhiteSpace($installDir)) {
        if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            Fail 'LOCALAPPDATA is not set; set PEERS_INSTALL_DIR instead'
        }
        $installDir = Join-Path $env:LOCALAPPDATA 'peers-bridge\bin'
    }
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    $target = Join-Path $installDir 'peers.exe'
    $tempInstall = Join-Path $installDir ('.peers-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Copy-Item -LiteralPath $downloadFile -Destination $tempInstall -Force
        Move-Item -LiteralPath $tempInstall -Destination $target -Force
    } catch {
        if (Test-Path -LiteralPath $tempInstall) {
            Remove-Item -LiteralPath $tempInstall -Force -ErrorAction SilentlyContinue
        }
        throw
    }

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $pathParts = @()
    if (-not [string]::IsNullOrWhiteSpace($userPath)) {
        $pathParts = @($userPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if ($pathParts -notcontains $installDir) {
        $newUserPath = if ([string]::IsNullOrWhiteSpace($userPath)) { $installDir } else { "$userPath;$installDir" }
        [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
        if (($env:Path -split ';') -notcontains $installDir) {
            $env:Path = "$env:Path;$installDir"
        }
        $pathNote = "Added $installDir to the user PATH. Restart your terminal if peers is not found."
    } else {
        $pathNote = ''
    }

    $installedVersion = ''
    try {
        $installedVersion = [string](& $target --version 2>$null | Select-Object -First 1)
    } catch {
        $installedVersion = ''
    }
    if (-not [string]::IsNullOrWhiteSpace($installedVersion)) {
        Write-Output "Installed $installedVersion to $target ($sourceKind source)"
    } else {
        Write-Output "Installed peers to $target ($sourceKind source)"
    }
    if (-not [string]::IsNullOrWhiteSpace($pathNote)) {
        Write-Output $pathNote
    }
} finally {
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
