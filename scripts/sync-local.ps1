param(
    [string]$Repo = "Yuexuecheng/claude-desktop-mirror",
    [switch]$Force,
    [switch]$SkipCode
)

$ErrorActionPreference = "Stop"

function Get-ToolPath {
    param([string]$Name, [string[]]$Fallbacks)
    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }
    foreach ($path in $Fallbacks) {
        if (Test-Path -LiteralPath $path) {
            return $path
        }
    }
    throw "Required tool not found: $Name"
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Assert-File {
    param(
        [string]$Path,
        [string]$Sha256,
        [long]$Size
    )
    $file = Get-Item -LiteralPath $Path
    if ($Size -gt 0 -and $file.Length -ne $Size) {
        throw "Size mismatch: $Path expected=$Size actual=$($file.Length)"
    }
    $actual = Get-Sha256 -Path $Path
    if ($actual -ne $Sha256.ToLowerInvariant()) {
        throw "SHA256 mismatch: $Path expected=$Sha256 actual=$actual"
    }
}

function Invoke-Download {
    param(
        [string]$Url,
        [string]$Destination
    )
    & curl.exe -L --fail --show-error --retry 5 --retry-delay 5 `
        --retry-all-errors --connect-timeout 30 -C - `
        -o $Destination $Url
    if ($LASTEXITCODE -ne 0) {
        throw "Download failed: $Url"
    }
}

$gh = Get-ToolPath -Name "gh" -Fallbacks @("C:\Program Files\GitHub CLI\gh.exe")
$zstd = Get-ToolPath -Name "zstd" -Fallbacks @(
    "E:\ProgramData\anaconda3\Library\bin\zstd.exe",
    "C:\ProgramData\anaconda3\Library\bin\zstd.exe"
)

$cache = Join-Path $env:LOCALAPPDATA "ClaudeMirror\cache"
$work = Join-Path $env:LOCALAPPDATA "ClaudeMirror\work"
New-Item -ItemType Directory -Path $cache, $work -Force | Out-Null

$releaseJson = & $gh api "repos/$Repo/releases?per_page=1"
if ($LASTEXITCODE -ne 0) {
    throw "Unable to read mirror releases"
}
$release = ($releaseJson | ConvertFrom-Json)[0]
if (-not $release) {
    throw "No mirror release found"
}
$tag = $release.tag_name
Write-Host "Using mirror release: $tag"
$downloadBase = "https://github.com/$Repo/releases/download/$tag"

$targetPath = Join-Path $work "target.json"
if ($Force -and (Test-Path -LiteralPath $targetPath)) {
    Remove-Item -LiteralPath $targetPath -Force
}
Invoke-Download -Url "$downloadBase/target.json" -Destination $targetPath
$target = Get-Content -Raw -LiteralPath $targetPath | ConvertFrom-Json

$assets = @()
if (-not $SkipCode) {
    $win = $target.code_platforms.'win32-x64'
    $linux = $target.code_platforms.'linux-x64'
    $assets += [PSCustomObject]@{
        Name = "claude-win32-x64-$($target.code_version).zst"
        Sha256 = $win.checksum
        Size = [long]$win.size
    }
    $assets += [PSCustomObject]@{
        Name = "claude-linux-x64-$($target.code_version).zst"
        Sha256 = $linux.checksum
        Size = [long]$linux.size
    }
}
foreach ($entry in $target.vm.files.PSObject.Properties) {
    $assets += [PSCustomObject]@{
        Name = $entry.Value.filename
        Sha256 = $entry.Value.checksum
        Size = [long]$entry.Value.size
    }
}

foreach ($asset in $assets) {
    $path = Join-Path $cache $asset.Name
    $valid = $false
    if (-not $Force -and (Test-Path -LiteralPath $path)) {
        try {
            Assert-File -Path $path -Sha256 $asset.Sha256 -Size $asset.Size
            $valid = $true
        }
        catch {
            Remove-Item -LiteralPath $path -Force
        }
    }
    if (-not $valid) {
        Write-Host "Downloading $($asset.Name)"
        Invoke-Download -Url "$downloadBase/$($asset.Name)" -Destination $path
        Assert-File -Path $path -Sha256 $asset.Sha256 -Size $asset.Size
    }
}

Get-Process claude -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2

$utf8 = New-Object System.Text.UTF8Encoding($false)
if (-not $SkipCode) {
    $winRaw = Join-Path $work "claude.exe"
    $linuxRaw = Join-Path $work "claude"
    & $zstd -d -f -q (Join-Path $cache "claude-win32-x64-$($target.code_version).zst") -o $winRaw
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to decompress Windows Claude Code"
    }
    & $zstd -d -f -q (Join-Path $cache "claude-linux-x64-$($target.code_version).zst") -o $linuxRaw
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to decompress Linux Claude Code"
    }

    $winSha = Get-Sha256 -Path $winRaw
    $linuxSha = Get-Sha256 -Path $linuxRaw
    $winSize = (Get-Item -LiteralPath $winRaw).Length
    $linuxSize = (Get-Item -LiteralPath $linuxRaw).Length

    $winDir = Join-Path $env:LOCALAPPDATA "Claude-3p\claude-code\$($target.code_version)\$($win.checksum.Substring(0, 12))"
    $linuxDir = Join-Path $env:LOCALAPPDATA "Claude-3p\claude-code-vm\$($target.code_version)"
    New-Item -ItemType Directory -Path $winDir, $linuxDir -Force | Out-Null
    Copy-Item -LiteralPath $winRaw -Destination (Join-Path $winDir "claude.exe") -Force
    Copy-Item -LiteralPath $linuxRaw -Destination (Join-Path $linuxDir "claude") -Force

    foreach ($entry in @(
        @{ Dir = $winDir; Compressed = $win.checksum; RawSha = $winSha; RawSize = $winSize },
        @{ Dir = $linuxDir; Compressed = $linux.checksum; RawSha = $linuxSha; RawSize = $linuxSize }
    )) {
        $payload = @{ sha256 = $entry.RawSha; size = $entry.RawSize } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText((Join-Path $entry.Dir ".payload"), $payload, $utf8)
        [System.IO.File]::WriteAllText((Join-Path $entry.Dir ".verified"), $entry.Compressed, $utf8)
    }

    $signature = Get-AuthenticodeSignature -LiteralPath (Join-Path $winDir "claude.exe")
    if ($signature.Status -ne "Valid" -or $signature.SignerCertificate.Subject -notmatch "Anthropic") {
        throw "Windows Claude Code signature validation failed"
    }
}

$bundle = Join-Path $env:LOCALAPPDATA "Claude-3p\vm_bundles\claudevm.bundle"
New-Item -ItemType Directory -Path $bundle -Force | Out-Null
foreach ($entry in $target.vm.files.PSObject.Properties) {
    $name = $entry.Name
    $item = $entry.Value
    $output = Join-Path $bundle $name
    $compressed = Join-Path $cache $item.filename
    & $zstd -d -f -q $compressed -o $output
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to decompress $name"
    }
    Assert-File -Path $output -Sha256 $item.raw_checksum -Size ([long]$item.raw_size)
    [System.IO.File]::WriteAllText((Join-Path $bundle ".$name.origin"), $target.vm.sha, $utf8)
}

Get-ChildItem -LiteralPath $bundle -Filter "rootfs.vhdx.zst.*.partial" -File -ErrorAction SilentlyContinue |
    Remove-Item -Force

Write-Host "Installed Claude Desktop app $($target.app_version), Claude Code $($target.code_version), VM $($target.vm.sha)"
