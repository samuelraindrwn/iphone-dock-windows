# Shared helpers for the Windows PowerShell 5.1 build and test scripts.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-iDockPrerequisites {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'iDock for Windows builds and tests require Windows.'
    }
    if (-not [Environment]::Is64BitOperatingSystem) {
        throw 'The bundled UxPlay release requires x64 Windows.'
    }
    if ([Environment]::OSVersion.Version.Build -lt 19041) {
        throw 'Windows 10 build 19041 or later is required; Windows 11 is recommended.'
    }
    $null = Get-Command dotnet -ErrorAction Stop
    $sdkVersion = & dotnet --version
    if ($LASTEXITCODE -ne 0 -or "$sdkVersion" -notmatch '^10\.') {
        throw 'Install the .NET 10 SDK (x64), then open a new PowerShell window.'
    }
}

function Invoke-CheckedDotnet {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    & dotnet @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet failed with exit code $LASTEXITCODE."
    }
}

function Get-iDockFullPath {
    param([Parameter(Mandatory = $true)][string]$Path, [string]$RelativeTo)
    if (-not [IO.Path]::IsPathRooted($Path)) {
        $Path = Join-Path $RelativeTo $Path
    }
    return [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

function Assert-NoReparsePoint {
    param([Parameter(Mandatory = $true)][string]$Path)
    $currentPath = $Path
    while ($currentPath) {
        if (Test-Path -LiteralPath $currentPath) {
            $item = Get-Item -LiteralPath $currentPath -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing a path through a symbolic link or junction: $currentPath"
            }
        }
        $parentPath = Split-Path -Parent $currentPath
        if ($parentPath -eq $currentPath) { break }
        $currentPath = $parentPath
    }
}

function Assert-iDockOutputIdle {
    param([Parameter(Mandatory = $true)][string]$Directory)
    $prefix = $Directory.TrimEnd('\') + '\'
    foreach ($process in @(Get-Process)) {
        try {
            $processPath = $process.Path
            if ($processPath -and $processPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Close the application using this output folder first: $processPath (PID $($process.Id))."
            }
            if (-not $processPath -and $process.ProcessName -in @('iDock', 'BleHid.Cli', 'uxplay-windows', 'uxplay-bluetooth-beacon', 'mDNSResponder')) {
                throw "Cannot verify the path of $($process.ProcessName) (PID $($process.Id)). Close it before replacing an existing build, or choose a new -OutputDirectory."
            }
        }
        finally { $process.Dispose() }
    }
}

function Get-iDockRestoreArguments {
    param([string]$Project, [string]$RestoreSource, [string]$PackagesDirectory, [string]$Runtime)
    $arguments = @('restore', $Project, '-p:PlatformTarget=x64')
    if ($Runtime) { $arguments += @('--runtime', $Runtime) }
    if ($RestoreSource) { $arguments += @('--source', $RestoreSource) }
    if ($PackagesDirectory) { $arguments += @('--packages', $PackagesDirectory) }
    return $arguments
}

function Copy-iDockSourceTree {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$DestinationDirectory
    )
    # Package reviewed, text-based build inputs only. Never traverse generated output,
    # private runtime state, VCS metadata, dependency caches, or directory junctions.
    $excludedDirectories = @(
        '.git', '.vs', '.idea', '.cache', '.artifacts', '.nuget', '.venv',
        'bin', 'obj', 'dist', 'vendor', 'packages', 'node_modules', 'venv',
        '__pycache__', 'TestResults', 'data', 'logs', 'validation', 'captures'
    )
    $sourceExtensions = @(
        '.cs', '.csproj', '.sln', '.slnx', '.props', '.targets', '.xaml',
        '.manifest', '.config', '.json', '.example', '.md', '.ps1', '.psm1',
        '.psd1', '.yml', '.yaml', '.py', '.txt', '.xml', '.resx', '.ico', '.iss'
    )
    $sourceNames = @('LICENSE', 'NOTICE', 'COPYING', '.gitignore', '.gitattributes', '.editorconfig', 'installed.mode')
    $privateNames = @('secrets.json', 'device.json', 'pointer-settings.json', 'pointer-pacing.json', 'ui-settings.json', 'hotkey-settings.json', 'hosts.json')
    Assert-NoReparsePoint $SourceDirectory
    $null = New-Item -ItemType Directory -Path $DestinationDirectory -Force
    foreach ($item in @(Get-ChildItem -LiteralPath $SourceDirectory -Force)) {
        if ($item.PSIsContainer -and $item.Name -in $excludedDirectories) { continue }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to package a symbolic link or junction: $($item.FullName)"
        }
        $destination = Join-Path $DestinationDirectory $item.Name
        if ($item.PSIsContainer) {
            Copy-iDockSourceTree -SourceDirectory $item.FullName -DestinationDirectory $destination
        }
        elseif ($item.Name -notin $privateNames -and $item.Name -notlike '*.local.*' -and ($item.Extension -in $sourceExtensions -or $item.Name -in $sourceNames)) {
            Copy-Item -LiteralPath $item.FullName -Destination $destination
        }
    }
}

function Assert-iDockUxPlayPayload {
    # Release packages must ship the pinned receiver unchanged: every file in
    # vendor\uxplay is compared by SHA-256 with the verified upstream archive,
    # so a missing, extra or modified receiver file stops packaging.
    param(
        [Parameter(Mandatory)][string]$PayloadDirectory,
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [string]$ArchivePath,
        [string]$ExpectedSha256
    )
    if (-not $ArchivePath -or -not $ExpectedSha256) {
        $component = @((Get-Content -LiteralPath (Join-Path $RepositoryRoot 'COMPONENTS.json') -Raw | ConvertFrom-Json).components |
            Where-Object { $_.name -eq 'UxPlay Windows' })
        if ($component.Count -ne 1) { throw 'COMPONENTS.json must list exactly one UxPlay Windows component.' }
        if (-not $ExpectedSha256) { $ExpectedSha256 = $component[0].archiveSha256 }
        if (-not $ArchivePath) { $ArchivePath = Join-Path $RepositoryRoot ('.cache\uxplay\' + $component[0].version + '\uxplay-windows.zip') }
    }
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "Pinned UxPlay archive not found: $ArchivePath. Run build.ps1 first or pass -UxPlayArchive."
    }
    $ArchivePath = (Resolve-Path -LiteralPath $ArchivePath).Path
    if ((Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA256).Hash -ne $ExpectedSha256) {
        throw "UxPlay archive SHA256 does not match the pinned value: $ArchivePath"
    }
    $uxplayPath = Join-Path $PayloadDirectory 'vendor\uxplay'
    if (-not (Test-Path -LiteralPath $uxplayPath -PathType Container)) { throw "Payload has no vendor\uxplay folder: $PayloadDirectory" }
    $uxplayRoot = (Get-Item -LiteralPath $uxplayPath -Force).FullName
    $actual = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $uxplayRoot -File -Force -Recurse)) {
        $actual[$file.FullName.Substring($uxplayRoot.Length + 1)] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $problems = [Collections.Generic.List[string]]::new()
    $verified = 0
    $sha256 = [Security.Cryptography.SHA256]::Create()
    $zip = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName.EndsWith('/')) { continue }
            $relative = $entry.FullName.Replace('/', '\')
            if (-not $actual.ContainsKey($relative)) { $problems.Add("missing: $relative"); continue }
            $stream = $entry.Open()
            try { $expected = [BitConverter]::ToString($sha256.ComputeHash($stream)).Replace('-', '') }
            finally { $stream.Dispose() }
            if ($actual[$relative] -ne $expected) { $problems.Add("modified: $relative") } else { $verified++ }
            $actual.Remove($relative)
        }
    }
    finally {
        $zip.Dispose()
        $sha256.Dispose()
    }
    foreach ($relative in @($actual.Keys | Sort-Object)) { $problems.Add("extra: $relative") }
    if ($problems.Count) {
        throw ("vendor\uxplay does not match the pinned UxPlay archive ($($problems.Count) difference(s)): " + (@($problems | Select-Object -First 5) -join '; '))
    }
    return $verified
}
