[CmdletBinding()]
param(
    [Alias('h')]
    [switch]$Help,
    [string]$InstallDir = '',
    [switch]$DryRun,
    [switch]$Force,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

function Fail([string]$Message, [int]$ExitCode = 1) {
    [Console]::Error.WriteLine("install.ps1: $Message")
    exit $ExitCode
}

function Show-Usage {
    $usageText = @'
Usage: install.ps1 [options]

Downloads and installs the peers CLI for Windows. With no options the installer
keeps the original behavior: hub bundle first when configured, then the GitHub
release fallback, installed into PEERS_INSTALL_DIR or %LOCALAPPDATA%\peers-bridge\bin.

Options:
  -Help, -h           Show this help and exit
  -InstallDir <dir>   Install into <dir> (overrides PEERS_INSTALL_DIR)
  -DryRun             Print detected platform, source, destination, and plan
                      without downloading or changing files
  -Force              Download and reinstall even when the installed version
                      already matches the target version
  -Uninstall          Remove only <install-dir>\peers.exe and exit

Environment:
  PEERS_INSTALL_DIR           Install destination (default: %LOCALAPPDATA%\peers-bridge\bin)
  PEERS_RELEASE_BASE_URL      Release asset base URL
  PEERS_ENV_FILE              hub.env path read for hub connection settings
  PEERS_BRIDGE_ENV_FILE       Alternate hub.env path
  CLAUDE_PEERS_BROKER_URL     Hub base URL (fallback: PEERS_HUB_URL)
  CLAUDE_PEERS_BROKER_AUTH or CLAUDE_PEERS_HUB_TOKEN  Hub bearer token
  PEERS_ALLOW_AMD64_EMULATION Set to 1 on Windows ARM64 to install the amd64 binary under x64 emulation

Examples:
  .\scripts\install.ps1
  .\scripts\install.ps1 -DryRun -InstallDir "$env:TEMP\peers-bin"
  .\scripts\install.ps1 -Force
  .\scripts\install.ps1 -Uninstall -InstallDir "$env:LOCALAPPDATA\peers-bridge\bin"
'@
    Write-Output $usageText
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

function Get-VersionToken([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $m = [regex]::Match($Text, '(?:^|\s)[vV]?([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?)')
    if ($m.Success) {
        return $m.Groups[1].Value
    }
    return ''
}

function Test-VersionsMatch([string]$TargetVersion, [string]$InstalledVersion) {
    if ([string]::IsNullOrWhiteSpace($TargetVersion) -or [string]::IsNullOrWhiteSpace($InstalledVersion)) {
        return $false
    }
    $targetNorm = Get-VersionToken $TargetVersion
    $installedNorm = Get-VersionToken $InstalledVersion
    if (-not [string]::IsNullOrWhiteSpace($targetNorm) -and -not [string]::IsNullOrWhiteSpace($installedNorm)) {
        return ($targetNorm -ceq $installedNorm)
    }
    return ($TargetVersion.Trim() -ceq $InstalledVersion.Trim())
}

function Get-ReleaseVersionFromBase([string]$ReleaseBase) {
    if ([string]::IsNullOrWhiteSpace($ReleaseBase)) { return '' }
    $m = [regex]::Match($ReleaseBase, '/download/([^/]+)$')
    if ($m.Success) {
        $tag = $m.Groups[1].Value
        if ($tag -and $tag -ine 'latest') {
            return $tag
        }
    }
    return ''
}

function Get-InstalledVersion([string]$BinaryPath) {
    if (-not (Test-Path -LiteralPath $BinaryPath -PathType Leaf)) { return '' }
    try {
        $out = & $BinaryPath --version 2>$null | Select-Object -First 1
        if ($null -eq $out) { return '' }
        return ([string]$out).Trim()
    } catch {
        return ''
    }
}

function Test-IsUnsafeUninstallDir([string]$DirPath) {
    if ([string]::IsNullOrWhiteSpace($DirPath)) { return $true }
    $trimmed = $DirPath.Trim()
    if ($trimmed -eq '/' -or $trimmed -eq '\') { return $true }
    if ($trimmed -match '^[A-Za-z]:[\\/]*$') { return $true }
    try {
        $full = [System.IO.Path]::GetFullPath($trimmed).TrimEnd('\', '/')
        $root = [System.IO.Path]::GetPathRoot($trimmed).TrimEnd('\', '/')
        if ([string]::IsNullOrWhiteSpace($full) -or $full -ieq $root) { return $true }
    } catch {
        return $true
    }
    return $false
}

function Write-NextSteps([string]$ResolvedInstallDir, [bool]$PathUpdated = $false) {
    Write-Output ''
    Write-Output 'Next steps:'
    if ($PathUpdated) {
        Write-Output "  1. PATH check: Added $ResolvedInstallDir to User PATH — restart your terminal before running peers"
    } else {
        Write-Output "  1. PATH check: Ensure $ResolvedInstallDir is in PATH (restart your terminal if peers is not found)"
    }
    Write-Output '  2. peers doctor --env-file ~/.peers-bridge/hub.env'
    Write-Output '  3. peers connect --cli auto --env-file ~/.peers-bridge/hub.env'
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

if ($Help) {
    Show-Usage
    exit 0
}

$resolvedInstallDir = ''
if ($PSBoundParameters.ContainsKey('InstallDir')) {
    $resolvedInstallDir = $InstallDir.Trim()
    if ([string]::IsNullOrWhiteSpace($resolvedInstallDir)) {
        Fail '-InstallDir must not be empty' 2
    }
} else {
    $resolvedInstallDir = Normalize-EnvValue $env:PEERS_INSTALL_DIR
    if ([string]::IsNullOrWhiteSpace($resolvedInstallDir)) {
        if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            $resolvedInstallDir = Join-Path $env:LOCALAPPDATA 'peers-bridge\bin'
        } elseif (-not $Uninstall) {
            Fail 'LOCALAPPDATA is not set; set PEERS_INSTALL_DIR or pass -InstallDir instead'
        }
    }
}

if ($Uninstall) {
    if (Test-IsUnsafeUninstallDir $resolvedInstallDir) {
        Fail 'refusing to uninstall from an empty or root install directory' 2
    }
    $target = Join-Path $resolvedInstallDir 'peers.exe'
    if ($DryRun) {
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            Write-Output "Dry run: would remove $target"
        } else {
            Write-Output "Dry run: $target is already absent"
        }
        exit 0
    }
    if (Test-Path -LiteralPath $target -PathType Leaf) {
        Remove-Item -LiteralPath $target -Force
        Write-Output "Removed $target"
    } else {
        Write-Output "peers.exe is already absent at $target"
    }
    exit 0
}

$procArch = ([string]$env:PROCESSOR_ARCHITECTURE).ToUpperInvariant()
$procArch64 = ([string]$env:PROCESSOR_ARCHITEW6432).ToUpperInvariant()
$isAmd64 = ($procArch -eq 'AMD64') -or ($procArch64 -eq 'AMD64')
$isArm64 = ($procArch -eq 'ARM64') -or ($procArch64 -eq 'ARM64')
$allowEmulation = (Normalize-EnvValue $env:PEERS_ALLOW_AMD64_EMULATION) -eq '1'

if (-not $isAmd64) {
    if ($isArm64) {
        if (-not $allowEmulation) {
            [Console]::Error.WriteLine('install.ps1: Prebuilt native Windows ARM64 binaries are not published yet (only peers-windows-amd64.exe is shipped).')
            [Console]::Error.WriteLine('Options on Windows ARM64:')
            [Console]::Error.WriteLine('  1. Install the x64 binary under Windows x64 emulation:')
            [Console]::Error.WriteLine('       $env:PEERS_ALLOW_AMD64_EMULATION = "1"; .\scripts\install.ps1')
            [Console]::Error.WriteLine('  2. Build or install a native ARM64 binary with Go:')
            [Console]::Error.WriteLine('       go install github.com/insightflo/peers-bridge/cmd/peers@latest')
            [Console]::Error.WriteLine('     or clone the repository and run: go build -o peers.exe ./cmd/peers')
            exit 1
        }
        Write-Output 'Windows ARM64 detected with PEERS_ALLOW_AMD64_EMULATION=1; using peers-windows-amd64.exe under x64 emulation.'
    } else {
        Fail "unsupported CPU architecture for peers-windows-amd64.exe: $env:PROCESSOR_ARCHITECTURE"
    }
}

$binaryName = 'peers-windows-amd64.exe'
$brokerUrl = Normalize-EnvValue $env:CLAUDE_PEERS_BROKER_URL
if ([string]::IsNullOrWhiteSpace($brokerUrl)) {
    $brokerUrl = Normalize-EnvValue $env:PEERS_HUB_URL
}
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

$releaseBase = Normalize-EnvValue $env:PEERS_RELEASE_BASE_URL
if ([string]::IsNullOrWhiteSpace($releaseBase)) {
    $releaseBase = 'https://github.com/insightflo/peers-bridge/releases/latest/download'
}
$releaseBase = $releaseBase.TrimEnd('/')
if (-not ($releaseBase.StartsWith('http://') -or $releaseBase.StartsWith('https://'))) {
    Fail 'PEERS_RELEASE_BASE_URL must start with http:// or https://'
}

$target = Join-Path $resolvedInstallDir 'peers.exe'

if ($DryRun) {
    $dryTargetVersion = Get-ReleaseVersionFromBase $releaseBase
    $detectedArchLabel = if ($isArm64) { 'windows/arm64 (x64 emulation)' } else { 'windows/amd64' }
    Write-Output 'Dry run: no files will be downloaded, written, or changed.'
    Write-Output "Detected platform: $detectedArchLabel ($binaryName)"
    Write-Output "Install destination: $target"
    if (-not [string]::IsNullOrWhiteSpace($brokerUrl)) {
        Write-Output "Download source: $brokerUrl/api/bundle/$binaryName (hub bundle; manifest $brokerUrl/api/bundle/manifest)"
        Write-Output "Fallback download source: $releaseBase/$binaryName"
        Write-Output "Expected checksum source: hub manifest sha256 entry for $binaryName, with $releaseBase/peers-checksums.txt as fallback"
        Write-Output 'Expected version source: hub manifest version, with release metadata as fallback'
    } else {
        Write-Output "Download source: $releaseBase/$binaryName"
        Write-Output "Expected checksum source: $releaseBase/peers-checksums.txt"
        if (-not [string]::IsNullOrWhiteSpace($dryTargetVersion)) {
            Write-Output "Expected version source: release metadata version $dryTargetVersion"
        } else {
            Write-Output 'Expected version source: release metadata (version unknown for this release URL)'
        }
    }
    Write-Output "Planned action: download $binaryName, verify its SHA-256, install it atomically as $target, then verify peers.exe --version."
    Write-NextSteps $resolvedInstallDir $false
    exit 0
}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$workDir = Join-Path ([IO.Path]::GetTempPath()) ('peers-install-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$downloadFile = Join-Path $workDir $binaryName
$sourceKind = ''
$targetVersion = ''
$targetVersionSource = ''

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
            $manifestVersion = ''
            if ($null -ne $manifest -and $null -ne $manifest.version) {
                $manifestVersion = ([string]$manifest.version).Trim()
            }
            if (-not $Force -and -not [string]::IsNullOrWhiteSpace($manifestVersion) -and (Test-Path -LiteralPath $target -PathType Leaf)) {
                $currentVersion = Get-InstalledVersion $target
                if (Test-VersionsMatch $manifestVersion $currentVersion) {
                    Write-Output "peers is already up to date at $target (version $currentVersion)"
                    Write-NextSteps $resolvedInstallDir $false
                    exit 0
                }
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
                    $targetVersion = $manifestVersion
                    $targetVersionSource = 'hub manifest'
                }
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($sourceKind)) {
        $releaseVersion = Get-ReleaseVersionFromBase $releaseBase
        if (-not $Force -and -not [string]::IsNullOrWhiteSpace($releaseVersion) -and (Test-Path -LiteralPath $target -PathType Leaf)) {
            $currentVersion = Get-InstalledVersion $target
            if (Test-VersionsMatch $releaseVersion $currentVersion) {
                Write-Output "peers is already up to date at $target (version $currentVersion)"
                Write-NextSteps $resolvedInstallDir $false
                exit 0
            }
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
        $targetVersion = $releaseVersion
        $targetVersionSource = 'release metadata'
    }

    New-Item -ItemType Directory -Path $resolvedInstallDir -Force | Out-Null
    $tempInstall = Join-Path $resolvedInstallDir ('.peers-' + [Guid]::NewGuid().ToString('N') + '.tmp')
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
    $pathUpdated = $false
    if ($pathParts -notcontains $resolvedInstallDir) {
        $newUserPath = if ([string]::IsNullOrWhiteSpace($userPath)) { $resolvedInstallDir } else { "$userPath;$resolvedInstallDir" }
        [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
        if (($env:Path -split ';') -notcontains $resolvedInstallDir) {
            $env:Path = "$env:Path;$resolvedInstallDir"
        }
        $pathNote = "Added $resolvedInstallDir to the user PATH. Restart your terminal if peers is not found."
        $pathUpdated = $true
    } else {
        $pathNote = ''
    }

    $installedVersion = Get-InstalledVersion $target
    if (-not [string]::IsNullOrWhiteSpace($targetVersion)) {
        if (Test-VersionsMatch $targetVersion $installedVersion) {
            Write-Output "Version verified against ${targetVersionSource}: $targetVersion"
        } else {
            [Console]::Error.WriteLine("install.ps1: WARNING: installed version `"$installedVersion`" does not match target version `"$targetVersion`" from $targetVersionSource")
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($installedVersion)) {
        Write-Output "Installed $installedVersion to $target ($sourceKind source)"
    } else {
        Write-Output "Installed peers to $target ($sourceKind source)"
    }
    if (-not [string]::IsNullOrWhiteSpace($pathNote)) {
        Write-Output $pathNote
    }
    Write-NextSteps $resolvedInstallDir $pathUpdated
} finally {
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
