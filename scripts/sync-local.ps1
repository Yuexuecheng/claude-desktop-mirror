param(
    [string]$GiteeOwner = "yuexuecheng",
    [string]$RepoName = "claude-desktop-mirror",
    [string]$GitHubRepo = "Yuexuecheng/claude-desktop-mirror",
    [switch]$Force,
    [switch]$SkipCode,
    [switch]$GitHubOnly,
    [switch]$AllowAppVersionMismatch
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

function Convert-AppVersion {
    param([string]$Version)
    if (($Version -split '\.').Count -eq 3) {
        return [version]("$Version.0")
    }
    return [version]$Version
}

function Assert-File {
    param(
        [string]$Path,
        [string]$Sha256,
        [long]$Size
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "File missing: $Path"
    }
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
    $parent = Split-Path -Parent $Destination
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    & curl.exe -L --fail --show-error --retry 5 --retry-delay 5 `
        --retry-all-errors --connect-timeout 30 -C - `
        -o $Destination $Url
    if ($LASTEXITCODE -ne 0) {
        throw "Download failed: $Url"
    }
}

function Get-Json {
    param([string]$Url)
    $headers = @{ "User-Agent" = "ClaudeDesktopMirror" }
    return Invoke-RestMethod -Uri $Url -Headers $headers -TimeoutSec 60
}

function Get-Collection {
    param([object]$Value)
    if ($null -eq $Value) {
        return @()
    }
    $items = @($Value)
    if ($items.Count -eq 1 -and $items[0].PSObject.Properties["value"]) {
        return @($items[0].value)
    }
    return $items
}

function Get-LatestTag {
    if (-not $GitHubOnly) {
        try {
            $releases = Get-Collection -Value (
                Get-Json -Url "https://gitee.com/api/v5/repos/$GiteeOwner/$RepoName/releases?per_page=100"
            )
            $candidate = $releases |
                Where-Object {
                    $_.tag_name -match '^claude-[0-9a-f]{8}-cc-\d' -and
                    $_.tag_name -notmatch '-vm-\d+$'
                } |
                Sort-Object created_at -Descending |
                Select-Object -First 1
            if ($candidate) {
                return [PSCustomObject]@{ Tag = $candidate.tag_name; Source = "Gitee" }
            }
        }
        catch {
            Write-Warning "Gitee 版本列表读取失败，将尝试 GitHub"
        }
    }

    try {
        $releases = Get-Collection -Value (
            Get-Json -Url "https://api.github.com/repos/$GitHubRepo/releases?per_page=100"
        )
        $candidate = $releases |
            Where-Object { $_.tag_name -match '^claude-[0-9a-f]{8}-cc-\d' } |
            Sort-Object published_at -Descending |
            Select-Object -First 1
        if ($candidate) {
            return [PSCustomObject]@{ Tag = $candidate.tag_name; Source = "GitHub" }
        }
    }
    catch {
        Write-Warning "GitHub 版本列表读取失败"
    }

    throw "无法读取镜像版本列表"
}

function Get-Manifest {
    param([string]$Tag)
    if (-not $GitHubOnly) {
        $url = "https://gitee.com/$GiteeOwner/$RepoName/releases/download/$Tag/gitee-manifest-v2.json"
        $manifestPath = Join-Path $work "gitee-manifest-v2.json"
        try {
            if (Test-Path -LiteralPath $manifestPath) {
                Remove-Item -LiteralPath $manifestPath -Force
            }
            Invoke-Download -Url $url -Destination $manifestPath
            return [PSCustomObject]@{
                Data = (Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json)
                Url = $url
                Tag = $Tag
            }
        }
        catch {
            Write-Warning "Gitee 清单读取失败，将尝试 GitHub 直下"
        }
    }
    return $null
}

function Get-SourceFile {
    param(
        [string]$Name,
        [string]$Sha256,
        [long]$Size,
        [string]$Tag,
        [object]$Manifest
    )

    $cachePath = Join-Path $cache $Name
    if (-not $Force -and (Test-Path -LiteralPath $cachePath)) {
        try {
            Assert-File -Path $cachePath -Sha256 $Sha256 -Size $Size
            return
        }
        catch {
            Remove-Item -LiteralPath $cachePath -Force
        }
    }

    $giteeComplete = $false
    if (-not $GitHubOnly -and $Manifest) {
        $entry = $Manifest.files.PSObject.Properties[$Name]
        if ($entry) {
            $partDir = Join-Path $work "parts\$Name"
            New-Item -ItemType Directory -Path $partDir -Force | Out-Null
            $parts = @($entry.Value.parts)
            $partPaths = @()
            try {
                foreach ($part in $parts) {
                    $partPath = Join-Path $partDir $part.name
                    if (-not (Test-Path -LiteralPath $partPath)) {
                        $groupEntry = $Manifest.groups.PSObject.Properties[$part.group]
                        if (-not $groupEntry) {
                            throw "Manifest group not found: $($part.group)"
                        }
                        $groupTag = $groupEntry.Value.tag
                        $url = "https://gitee.com/$GiteeOwner/$RepoName/releases/download/$groupTag/$($part.name)"
                        Write-Host "Downloading Gitee part $($part.name)"
                        Invoke-Download -Url $url -Destination $partPath
                    }
                    Assert-File -Path $partPath -Sha256 $part.checksum -Size ([long]$part.size)
                    $partPaths += $partPath
                }

                $partial = "$cachePath.partial"
                if (Test-Path -LiteralPath $partial) {
                    Remove-Item -LiteralPath $partial -Force
                }
                $output = [System.IO.File]::Open(
                    $partial,
                    [System.IO.FileMode]::Create,
                    [System.IO.FileAccess]::Write,
                    [System.IO.FileShare]::None
                )
                try {
                    foreach ($partPath in $partPaths) {
                        $input = [System.IO.File]::OpenRead($partPath)
                        try {
                            $input.CopyTo($output)
                        }
                        finally {
                            $input.Dispose()
                        }
                    }
                }
                finally {
                    $output.Dispose()
                }
                Assert-File -Path $partial -Sha256 $Sha256 -Size $Size
                Move-Item -LiteralPath $partial -Destination $cachePath -Force
                $giteeComplete = $true
                Remove-Item -LiteralPath $partDir -Recurse -Force
            }
            catch {
                Write-Warning "Gitee 分片下载失败：$Name；将回退 GitHub 完整文件"
            }
        }
    }

    if (-not $giteeComplete) {
        $githubUrl = "https://github.com/$GitHubRepo/releases/download/$Tag/$Name"
        $urls = @(
            "https://ghfast.top/$githubUrl",
            "https://gh-proxy.com/$githubUrl",
            $githubUrl
        )
        $downloaded = $false
        foreach ($url in $urls) {
            try {
                Write-Host "Downloading fallback $Name from $url"
                Invoke-Download -Url $url -Destination $cachePath
                $downloaded = $true
                break
            }
            catch {
                Write-Warning "Fallback download failed: $Name"
            }
        }
        if (-not $downloaded) {
            throw "All download fallbacks failed: $Name"
        }
    }
    Assert-File -Path $cachePath -Sha256 $Sha256 -Size $Size
}

function Get-CodeAssets {
    param([object]$Target)
    $version = $Target.code_version
    $win = $Target.code_platforms.'win32-x64'
    $linux = $Target.code_platforms.'linux-x64'
    return @(
        [PSCustomObject]@{
            Name = "claude-win32-x64-$version.zst"
            Sha256 = $win.checksum
            Size = [long]$win.size
        },
        [PSCustomObject]@{
            Name = "claude-linux-x64-$version.zst"
            Sha256 = $linux.checksum
            Size = [long]$linux.size
        }
    )
}

function Get-VmAssets {
    param([object]$Target)
    $assets = @()
    foreach ($entry in $Target.vm.files.PSObject.Properties) {
        $assets += [PSCustomObject]@{
            Name = $entry.Value.filename
            Sha256 = $entry.Value.checksum
            Size = [long]$entry.Value.size
        }
    }
    return $assets
}

$zstd = Get-ToolPath -Name "zstd" -Fallbacks @(
    "E:\ProgramData\anaconda3\Library\bin\zstd.exe",
    "C:\ProgramData\anaconda3\Library\bin\zstd.exe"
)

$cache = Join-Path $env:LOCALAPPDATA "ClaudeMirror\cache"
$work = Join-Path $env:LOCALAPPDATA "ClaudeMirror\work"
New-Item -ItemType Directory -Path $cache, $work -Force | Out-Null

$latest = Get-LatestTag
$tag = $latest.Tag
Write-Host "Using mirror release: $tag ($($latest.Source))"

$manifestInfo = Get-Manifest -Tag $tag
$manifest = if ($manifestInfo) { $manifestInfo.Data } else { $null }

$targetPath = Join-Path $work "target.json"
if ($manifest) {
    $targetEntry = $manifest.files.PSObject.Properties["target.json"]
    if (-not $targetEntry) {
        throw "Manifest missing target.json"
    }
    Get-SourceFile -Name "target.json" `
        -Sha256 $targetEntry.Value.checksum `
        -Size ([long]$targetEntry.Value.size) `
        -Tag $tag -Manifest $manifest
    $target = Get-Content -Raw -LiteralPath (Join-Path $cache "target.json") | ConvertFrom-Json
}
else {
    $url = "https://github.com/$GitHubRepo/releases/download/$tag/target.json"
    Invoke-Download -Url $url -Destination $targetPath
    $target = Get-Content -Raw -LiteralPath $targetPath | ConvertFrom-Json
}

$installedApp = Get-AppxPackage -Name "AnthropicPBC.Claude" -ErrorAction SilentlyContinue |
    Sort-Object Version -Descending |
    Select-Object -First 1
if (-not $installedApp) {
    throw "Microsoft Store 版 Claude Desktop 未安装"
}
$installedVersion = Convert-AppVersion -Version $installedApp.Version.ToString()
$targetVersion = Convert-AppVersion -Version $target.app_version
if ($installedVersion -ne $targetVersion -and -not $AllowAppVersionMismatch) {
    Write-Host "已安装的 Claude Desktop 版本为 $installedVersion，镜像版本为 $targetVersion；等待微软商店更新后再补装组件"
    exit 0
}

$bundle = Join-Path $env:LOCALAPPDATA "Claude-3p\vm_bundles\claudevm.bundle"
$vmMarker = Join-Path $bundle ".mirror-ready.json"
$vmReady = $false
if (Test-Path -LiteralPath $vmMarker) {
    try {
        $marker = Get-Content -Raw -LiteralPath $vmMarker | ConvertFrom-Json
        $filesPresent = $true
        foreach ($entry in $target.vm.files.PSObject.Properties) {
            if (-not (Test-Path -LiteralPath (Join-Path $bundle $entry.Name))) {
                $filesPresent = $false
            }
        }
        $vmReady = $marker.vm_sha -eq $target.vm.sha -and $filesPresent
    }
    catch {
        $vmReady = $false
    }
}
if (-not $vmReady) {
    $originReady = $true
    foreach ($entry in $target.vm.files.PSObject.Properties) {
        $fileName = $entry.Name
        $originPath = Join-Path $bundle ".$fileName.origin"
        if (
            -not (Test-Path -LiteralPath (Join-Path $bundle $fileName)) -or
            -not (Test-Path -LiteralPath $originPath) -or
            (Get-Content -Raw -LiteralPath $originPath).Trim() -ne $target.vm.sha
        ) {
            $originReady = $false
        }
    }
    $vmReady = $originReady
}

$win = $target.code_platforms.'win32-x64'
$linux = $target.code_platforms.'linux-x64'
$winDir = Join-Path $env:LOCALAPPDATA "Claude-3p\claude-code\$($target.code_version)\$($win.checksum.Substring(0, 12))"
$linuxDir = Join-Path $env:LOCALAPPDATA "Claude-3p\claude-code-vm\$($target.code_version)"
$codeReady = $false
if (-not $SkipCode) {
    try {
        $winVerified = Get-Content -Raw -LiteralPath (Join-Path $winDir ".verified")
        $linuxVerified = Get-Content -Raw -LiteralPath (Join-Path $linuxDir ".verified")
        $codeReady = (
            $winVerified.Trim() -eq $win.checksum -and
            $linuxVerified.Trim() -eq $linux.checksum -and
            (Test-Path -LiteralPath (Join-Path $winDir "claude.exe")) -and
            (Test-Path -LiteralPath (Join-Path $linuxDir "claude"))
        )
    }
    catch {
        $codeReady = $false
    }
}

$needVm = $Force -or -not $vmReady
$needCode = -not $SkipCode -and ($Force -or -not $codeReady)
if (-not $needVm -and -not $needCode) {
    Write-Host "Claude Code 和 Cowork 镜像均已是最新且通过校验"
    exit 0
}

$assets = @()
if ($needCode) {
    $assets += Get-CodeAssets -Target $target
}
if ($needVm) {
    $assets += Get-VmAssets -Target $target
}

foreach ($asset in $assets) {
    Get-SourceFile -Name $asset.Name `
        -Sha256 $asset.Sha256 `
        -Size $asset.Size `
        -Tag $tag -Manifest $manifest
}

Get-Process claude -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2
$utf8 = New-Object System.Text.UTF8Encoding($false)

if ($needCode) {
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

if ($needVm) {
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

    $marker = @{
        vm_sha = $target.vm.sha
        app_version = $target.app_version
        verified_at = (Get-Date).ToUniversalTime().ToString("o")
    } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($vmMarker, $marker, $utf8)
}

foreach ($name in @("claude.exe", "claude")) {
    $raw = Join-Path $work $name
    if (Test-Path -LiteralPath $raw) {
        Remove-Item -LiteralPath $raw -Force
    }
}

Write-Host "Installed Claude Desktop app $($target.app_version), Claude Code $($target.code_version), VM $($target.vm.sha)"
