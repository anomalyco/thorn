# Run in an x64 VS Developer PowerShell with LLVM, CMake, Ninja, Git and the Windows SDK.
# -IrDirectory accepts the output of `./build.sh --emit-windows-ir <dir>` from Linux or macOS.
# Without -IrDirectory, builds IR locally using a matching Windows Blood compiler (-Blood).
# Compatible with Windows PowerShell 5.1 and PowerShell 7+.
param(
    [string]$IrDirectory,
    [switch]$Test,
    [string]$Blood = 'blood',
    [string]$Registry = $env:THORN_REGISTRY,
    [string]$Version = $env:THORN_VERSION,
    [string]$CacheDir
)
$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-Checked([string]$Command, [string[]]$Arguments) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Command @Arguments
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) { throw "$Command exited $code" }
}

function Invoke-Logged([string]$LogPath, [bool]$Append, [string]$Command, [string[]]$Arguments) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Append) {
            & $Command @Arguments >> $LogPath 2>&1
        } else {
            & $Command @Arguments > $LogPath 2>&1
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) {
        if (Test-Path -LiteralPath $LogPath) {
            Get-Content -LiteralPath $LogPath -Tail 40 | ForEach-Object { Write-Host $_ }
        }
        throw "$Command exited $code (see $LogPath)"
    }
}

function Find-Tool([string]$Name, [string[]]$ExtraDirs) {
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($dir in $ExtraDirs) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        $cand = Join-Path $dir $Name
        if (Test-Path -LiteralPath $cand) { return $cand }
        if (-not $Name.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) {
            $candExe = "$cand.exe"
            if (Test-Path -LiteralPath $candExe) { return $candExe }
        }
    }
    throw "Required tool not found: $Name"
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-TextSha256([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Fetch-Pinned([string]$Dest, [string]$ExpectedHash, [string]$Url) {
    if ((Test-Path -LiteralPath $Dest) -and ((Get-Sha256 $Dest) -eq $ExpectedHash)) {
        return
    }
    $part = "$Dest.part"
    if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
    Invoke-Checked 'curl.exe' @('-qfsSL', '--retry', '3', $Url, '-o', $part)
    $actual = Get-Sha256 $part
    if ($actual -ne $ExpectedHash) {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        throw "SHA-256 mismatch for $Url (expected $ExpectedHash, got $actual)"
    }
    Move-Item -LiteralPath $part -Destination $Dest -Force
}

function Find-FirstFile([string]$Dir, [string[]]$Names) {
    foreach ($name in $Names) {
        $direct = Join-Path $Dir $name
        if (Test-Path -LiteralPath $direct) { return $direct }
    }
    foreach ($name in $Names) {
        $hit = Get-ChildItem -LiteralPath $Dir -Recurse -Filter $name -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    throw "Missing expected file ($($Names -join ', ')) under $Dir"
}

function Escape-NinjaPath([string]$Path) {
    return $Path.Replace('$', '$$').Replace(':', '$:').Replace(' ', '$ ')
}

function Write-TarHeader([System.IO.Stream]$Stream, [string]$RelPath, [bool]$IsDir, [long]$Size) {
    $hdr = New-Object byte[] 512
    $name = $RelPath
    $prefix = ''
    $nameBytes = [System.Text.Encoding]::UTF8.GetBytes($name)
    if ($nameBytes.Length -gt 100) {
        $idx = $RelPath.LastIndexOf('/')
        while ($idx -gt 0) {
            $p = $RelPath.Substring(0, $idx)
            $n = $RelPath.Substring($idx + 1)
            if ([System.Text.Encoding]::UTF8.GetByteCount($p) -le 155 -and
                [System.Text.Encoding]::UTF8.GetByteCount($n) -le 100) {
                $prefix = $p
                $name = $n
                break
            }
            $idx = $RelPath.LastIndexOf('/', $idx - 1)
        }
        if ($prefix -eq '') { throw "Archive entry path too long for ustar: $RelPath" }
        $nameBytes = [System.Text.Encoding]::UTF8.GetBytes($name)
    }
    [Array]::Copy($nameBytes, 0, $hdr, 0, $nameBytes.Length)
    $mode = if ($IsDir) { '0000755' } else { '0000644' }
    $putAscii = {
        param([int]$Offset, [string]$Text)
        $b = [System.Text.Encoding]::ASCII.GetBytes($Text)
        [Array]::Copy($b, 0, $hdr, $Offset, $b.Length)
    }
    & $putAscii 100 $mode
    & $putAscii 108 '0000000'
    & $putAscii 116 '0000000'
    $octSize = [Convert]::ToString($Size, 8).PadLeft(11, '0')
    if ($octSize.Length -gt 11) { throw "Archive entry too large: $RelPath" }
    & $putAscii 124 $octSize
    & $putAscii 136 '00000000000'
    for ($i = 148; $i -lt 156; $i++) { $hdr[$i] = 32 }
    $hdr[156] = if ($IsDir) { [byte][char]'5' } else { [byte][char]'0' }
    & $putAscii 257 'ustar'
    $hdr[262] = 0
    & $putAscii 263 '00'
    & $putAscii 329 '0000000'
    & $putAscii 337 '0000000'
    if ($prefix -ne '') {
        $pb = [System.Text.Encoding]::UTF8.GetBytes($prefix)
        [Array]::Copy($pb, 0, $hdr, 345, $pb.Length)
    }
    $sum = 0
    for ($i = 0; $i -lt 512; $i++) { $sum += $hdr[$i] }
    $chk = [Convert]::ToString($sum, 8).PadLeft(6, '0')
    & $putAscii 148 $chk
    $hdr[154] = 0
    $hdr[155] = 32
    $Stream.Write($hdr, 0, 512)
}

# Produce a reproducible tar.gz with "./" prefixes, sorted ordinal entries,
# zeroed uid/gid/mtime, and a normalized gzip header without needing Python.
function Write-DeterministicTgz([string]$StageDir, [string]$OutPath) {
    $root = (Resolve-Path -LiteralPath $StageDir).Path.TrimEnd('\', '/')
    $entries = New-Object System.Collections.Generic.List[object]
    $entries.Add([pscustomobject]@{ Rel = '.'; Full = $root; IsDir = $true; Size = 0L })
    $items = Get-ChildItem -LiteralPath $root -Recurse -Force
    $sorted = New-Object System.Collections.Generic.List[object]
    foreach ($item in $items) {
        $rel = './' + $item.FullName.Substring($root.Length + 1).Replace('\', '/')
        $isDir = $item.PSIsContainer
        $size = if ($isDir) { 0L } else { [long]$item.Length }
        $sorted.Add([pscustomobject]@{ Rel = $rel; Full = $item.FullName; IsDir = $isDir; Size = $size })
    }
    $arr = $sorted.ToArray()
    [Array]::Sort($arr, [System.Comparison[object]]{ param($a, $b) [StringComparer]::Ordinal.Compare($a.Rel, $b.Rel) })
    foreach ($e in $arr) { $entries.Add($e) }

    $mem = New-Object System.IO.MemoryStream
    try {
        $gz = New-Object System.IO.Compression.GZipStream($mem, [System.IO.Compression.CompressionLevel]::Optimal, $true)
        try {
            $zeros = New-Object byte[] 1024
            $buf = New-Object byte[] 65536
            foreach ($e in $entries) {
                Write-TarHeader $gz $e.Rel $e.IsDir $e.Size
                if (-not $e.IsDir -and $e.Size -gt 0) {
                    $fs = [System.IO.File]::OpenRead($e.Full)
                    try {
                        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
                            $gz.Write($buf, 0, $n)
                        }
                    } finally {
                        $fs.Dispose()
                    }
                    $rem = [int]($e.Size % 512)
                    if ($rem -ne 0) { $gz.Write($zeros, 0, 512 - $rem) }
                }
            }
            $gz.Write($zeros, 0, 1024)
        } finally {
            $gz.Dispose()
        }
        $bytes = $mem.ToArray()
        # Normalize mtime (bytes 4..7) and OS byte (byte 9) for determinism.
        if ($bytes.Length -ge 10) {
            $bytes[4] = 0; $bytes[5] = 0; $bytes[6] = 0; $bytes[7] = 0; $bytes[9] = 255
        }
        [System.IO.File]::WriteAllBytes($OutPath, $bytes)
    } finally {
        $mem.Dispose()
    }
}

function Get-CoffImports([string]$ReadObj, [string]$ExePath) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & $ReadObj --coff-imports $ExePath 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) { throw "llvm-readobj failed on $ExePath ($code)" }
    $dlls = @()
    foreach ($line in $lines) {
        if ($line -match '^\s*Name:\s*(\S+)\s*$') {
            $dlls += $Matches[1]
        }
    }
    return $dlls
}

function Test-SystemDll([string]$Name) {
    $lower = $Name.ToLowerInvariant()
    if ($lower -like 'api-ms-win-core-*' -or $lower -like 'api-ms-win-security-*') {
        return $true
    }
    $allowed = @(
        'kernel32.dll', 'kernelbase.dll', 'ntdll.dll', 'advapi32.dll',
        'bcrypt.dll', 'crypt32.dll', 'iphlpapi.dll', 'normaliz.dll',
        'ole32.dll', 'rpcrt4.dll', 'secur32.dll', 'shell32.dll',
        'synchronization.dll', 'user32.dll', 'userenv.dll', 'winhttp.dll',
        'ws2_32.dll', 'wldap32.dll', 'ncrypt.dll', 'shlwapi.dll', 'xmllite.dll'
    )
    return $allowed -contains $lower
}

function Test-BinaryContainsAscii([string]$Path, [string]$Needle) {
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $text = $latin1.GetString([System.IO.File]::ReadAllBytes($Path))
    return $text.IndexOf($Needle, [StringComparison]::Ordinal) -ge 0
}

function Stage-GitArchive([string]$Name, [string]$Pin, [string]$LocalRepo, [string]$SubPath, [string]$DestDir, [string]$CacheRoot, [string]$TarExe) {
    $repoDir = $LocalRepo
    $hasLocal = $false
    if ($repoDir -and (Test-Path -LiteralPath $repoDir)) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & git -C $repoDir cat-file -e "$Pin^{commit}" 2>$null
            $hasLocal = ($LASTEXITCODE -eq 0)
        } finally { $ErrorActionPreference = $prev }
    }
    if (-not $hasLocal) {
        $repoDir = Join-Path $CacheRoot "$Name.git"
        if (-not (Test-Path -LiteralPath $repoDir)) {
            Invoke-Checked 'git' @('init', '-q', '--bare', $repoDir)
        }
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & git -C $repoDir cat-file -e "$Pin^{commit}" 2>$null
            $cached = ($LASTEXITCODE -eq 0)
        } finally { $ErrorActionPreference = $prev }
        if (-not $cached) {
            Invoke-Checked 'git' @('-C', $repoDir, 'fetch', '-q', '--depth=1', "https://github.com/anomalyco/$Name.git", $Pin)
        }
    }
    $archive = Join-Path $CacheRoot "$Name-$Pin.tar"
    Invoke-Checked 'git' @('-C', $repoDir, 'archive', '-o', $archive, $Pin, $SubPath)
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    Invoke-Checked $TarExe @('-xf', $archive, '-C', $DestDir, '--strip-components=1')
    Remove-Item -LiteralPath $archive -Force
}

function Get-LockedBloodVersion([string]$LockPath) {
    $lock = Get-Content -LiteralPath $LockPath -Raw | ConvertFrom-Json
    foreach ($prop in $lock.packages.PSObject.Properties) {
        if ($prop.Name -match '^root:blood(-bin)?(@|$)') {
            return [string]$prop.Value.version
        }
    }
    throw "No Blood release locked in $LockPath"
}

$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
Push-Location -LiteralPath $repoRoot
try {
    if (-not $env:LIB -or -not $env:INCLUDE) {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (Test-Path -LiteralPath $vswhere) {
            $vs = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1)
            if ($vs) {
                $devShell = Join-Path $vs 'Common7\Tools\Microsoft.VisualStudio.DevShell.dll'
                if (Test-Path -LiteralPath $devShell) {
                    Import-Module $devShell
                    Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments '-arch=amd64 -host_arch=amd64' | Out-Null
                }
            }
        }
        if (-not $env:LIB -or -not $env:INCLUDE) {
            throw 'Run from an x64 Visual Studio Developer PowerShell (MSVC LIB/INCLUDE not set)'
        }
    }

    $extraDirs = @('C:\Program Files\LLVM\bin')
    if ($env:VSINSTALLDIR) {
        $extraDirs += (Join-Path $env:VSINSTALLDIR 'VC\Tools\Llvm\x64\bin')
        $extraDirs += (Join-Path $env:VSINSTALLDIR 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja')
        $extraDirs += (Join-Path $env:VSINSTALLDIR 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin')
    }
    $clang = Find-Tool 'clang.exe' $extraDirs
    $clangCl = Find-Tool 'clang-cl.exe' $extraDirs
    $lldLink = Find-Tool 'lld-link.exe' $extraDirs
    $llvmLib = Find-Tool 'llvm-lib.exe' $extraDirs
    $llvmReadObj = Find-Tool 'llvm-readobj.exe' $extraDirs
    $cmake = Find-Tool 'cmake.exe' $extraDirs
    $ninja = Find-Tool 'ninja.exe' $extraDirs
    $null = Find-Tool 'git.exe' @()
    $null = Find-Tool 'curl.exe' @()
    # Prefer Windows' built-in bsdtar (libarchive) for .deb and .tar.xz support.
    $sysTar = Join-Path $env:SystemRoot 'System32\tar.exe'
    $tarExe = if (Test-Path -LiteralPath $sysTar) { $sysTar } else { Find-Tool 'tar.exe' @() }

    if ([string]::IsNullOrWhiteSpace($CacheDir)) {
        $cache = Join-Path $repoRoot '.cache'
    } else {
        $cache = [System.IO.Path]::GetFullPath($CacheDir)
    }
    $binDir = Join-Path $repoRoot 'bin'
    New-Item -ItemType Directory -Force -Path $cache | Out-Null
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null

    if ([string]::IsNullOrWhiteSpace($Registry)) {
        $Registry = Join-Path (Split-Path -Parent $repoRoot) 'thorn-packages'
    }
    $Registry = [System.IO.Path]::GetFullPath($Registry)
    $nodeIndex = Join-Path (Join-Path $Registry '.index') 'node.json'
    if (-not (Test-Path -LiteralPath $nodeIndex) -or (Get-Item -LiteralPath $nodeIndex).Length -eq 0) {
        throw "run ./registry index in thorn-packages first (missing $nodeIndex)"
    }

    if ([string]::IsNullOrWhiteSpace($Version)) {
        $Version = (Get-Content -LiteralPath (Join-Path $repoRoot 'VERSION') -Raw).Trim()
    }

    $tempIr = $null
    if ($IrDirectory) {
        $irDir = (Resolve-Path -LiteralPath $IrDirectory).Path
        $commit = (Get-Content -LiteralPath (Join-Path $irDir 'THORN_COMMIT') -Raw).Trim()
        $bloodVersion = 'imported ' + (Get-Content -LiteralPath (Join-Path $irDir 'BLOOD_VERSION') -Raw).Trim()
    } else {
        $expectedBlood = Get-LockedBloodVersion (Join-Path $repoRoot 'thorn.lock')
        $bloodExe = Find-Tool $Blood @()
        $bloodVersion = (& $bloodExe --version | Select-Object -First 1).Trim()
        if ($bloodVersion -notlike "blood $expectedBlood *") {
            throw "expected Blood $expectedBlood, got '$bloodVersion' from $bloodExe (use -IrDirectory with ./build.sh --emit-windows-ir for cross-emitted IR)"
        }
        $commit = (& git rev-parse HEAD).Trim()
        $dirty = (& git status --porcelain)
        if ($dirty) { $commit += '-dirty' }
        # Stage the same pinned dependencies as build.sh.
        $buildSh = Get-Content -LiteralPath (Join-Path $repoRoot 'build.sh') -Raw
        if ($buildSh -notmatch 'checkout psychoscript ([0-9a-f]{40})') { throw 'cannot read psychoscript pin from build.sh' }
        $psPin = $Matches[1]
        if ($buildSh -notmatch 'checkout casket ([0-9a-f]{40})') { throw 'cannot read casket pin from build.sh' }
        $casketPin = $Matches[1]
        $psLocal = if ($env:PSYCHOSCRIPT_REPO) { $env:PSYCHOSCRIPT_REPO } else { Join-Path (Split-Path -Parent $repoRoot) 'psychoscript' }
        Stage-GitArchive 'psychoscript' $psPin $psLocal 'blood/psychoscript' $repoRoot $cache $tarExe
        $gitExe = Find-Tool 'git.exe' @()
        $gitRoot = Split-Path -Parent (Split-Path -Parent $gitExe)
        $gitBash = $null
        foreach ($cand in @((Join-Path $gitRoot 'bin\bash.exe'), 'C:\Program Files\Git\bin\bash.exe')) {
            if (Test-Path -LiteralPath $cand) { $gitBash = $cand; break }
        }
        if (-not $gitBash) { throw 'Git Bash (bin\bash.exe) is required to run psychoscript/deps.sh' }
        Invoke-Checked $gitBash @('./psychoscript/deps.sh')
        Stage-GitArchive 'casket' $casketPin (Join-Path (Split-Path -Parent $repoRoot) 'casket') 'lib' (Join-Path $repoRoot 'pkg\casket') $cache $tarExe
        $tempIr = Join-Path $cache ("win-ir-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $irDir = $tempIr
        Invoke-Checked $bloodExe @('load', '.')
        Invoke-Checked $bloodExe @('build', 'thorn_cli.main', '--target', 'x86_64-pc-windows-msvc', '--emit-ir', '-o', $irDir)
    }

    # Verify IR manifest (entry, target, and shard lengths; Blood records BLAKE3
    # digests in MANIFEST.txt, and CI checks the SHA-256 of win-ir.tar.gz).
    $manifestPath = Join-Path $irDir 'MANIFEST.txt'
    if (-not (Test-Path -LiteralPath $manifestPath)) { throw "Missing MANIFEST.txt in $irDir" }
    $manifest = Get-Content -LiteralPath $manifestPath
    if (-not ($manifest -contains 'entry: thorn_cli.main')) { throw "Unexpected IR entry in $manifestPath" }
    if (-not ($manifest -contains 'target: x86_64-pc-windows-msvc')) { throw "Unexpected IR target in $manifestPath" }
    $shards = @()
    foreach ($line in $manifest) {
        if ($line -match '^([0-9]{4}-[^ ]+\.ll) ([0-9]+) ([0-9a-f]{64})$') {
            $sName = $Matches[1]
            $sSize = [long]$Matches[2]
            $sPath = Join-Path $irDir $sName
            if (-not (Test-Path -LiteralPath $sPath)) { throw "Missing IR shard: $sPath" }
            if ((Get-Item -LiteralPath $sPath).Length -ne $sSize) { throw "IR shard size mismatch: $sName" }
            $shards += $sName
        }
    }
    if ($shards.Count -eq 0) { throw "No Windows LLVM shards found in $irDir" }

    # Build pinned static native libraries (/MT so thorn.exe stays standalone for Casket's LPAC helper).
    $lockFile = Join-Path $repoRoot 'scripts\native-windows.lock'
    $stampInput = [System.IO.File]::ReadAllText($lockFile, $utf8NoBom) + "`n" +
                  "native-win-v1|clang-cl|MT|schannel|winhttp|bcrypt"
    $stamp = Get-TextSha256 ($utf8NoBom.GetBytes($stampInput))
    $dlDir = Join-Path $cache 'dl'
    $nativeRoot = Join-Path $cache 'native-win'
    $prefix = Join-Path $nativeRoot 'prefix'
    $incDir = Join-Path $prefix 'include'
    $libDir = Join-Path $prefix 'lib'
    $licDir = Join-Path $nativeRoot 'licenses'
    $readyFile = Join-Path $nativeRoot 'ready'
    New-Item -ItemType Directory -Force -Path $dlDir | Out-Null

    $currentStamp = if (Test-Path -LiteralPath $readyFile) { (Get-Content -LiteralPath $readyFile -Raw).Trim() } else { '' }
    if ($currentStamp -ne $stamp) {
        Write-Host 'Building pinned Windows static libraries...'
        $pins = @{}
        foreach ($line in (Get-Content -LiteralPath $lockFile)) {
            $t = $line.Trim()
            if ($t -eq '' -or $t.StartsWith('#')) { continue }
            $parts = $t -split '\s+'
            if ($parts.Count -ne 3) { throw "Invalid line in $lockFile`: $line" }
            $fileName = if ($parts[0] -eq 'ca-certificates') { 'ca-certificates.deb' } else { $parts[0] }
            $dest = Join-Path $dlDir $fileName
            Fetch-Pinned $dest $parts[1] $parts[2]
            $pins[$parts[0]] = $dest
        }

        if (Test-Path -LiteralPath $nativeRoot) { Remove-Item -LiteralPath $nativeRoot -Recurse -Force }
        $srcRoot = Join-Path $nativeRoot 'src'
        New-Item -ItemType Directory -Force -Path $srcRoot | Out-Null
        New-Item -ItemType Directory -Force -Path $incDir | Out-Null
        New-Item -ItemType Directory -Force -Path $libDir | Out-Null
        New-Item -ItemType Directory -Force -Path $licDir | Out-Null

        # Extract Mozilla CA bundle and copyright from the pinned Debian package.
        $caWork = Join-Path $nativeRoot 'ca-deb'
        $caOut = Join-Path $nativeRoot 'ca'
        New-Item -ItemType Directory -Force -Path $caWork | Out-Null
        New-Item -ItemType Directory -Force -Path $caOut | Out-Null
        Invoke-Checked $tarExe @('-xf', $pins['ca-certificates'], '-C', $caWork, 'data.tar.*')
        $dataTar = Get-ChildItem -LiteralPath $caWork -Filter 'data.tar.*' -File | Select-Object -First 1
        if (-not $dataTar) { throw 'ca-certificates.deb missing data.tar.*' }
        Invoke-Checked $tarExe @('-xf', $dataTar.FullName, '-C', $caOut)
        Remove-Item -LiteralPath $caWork -Recurse -Force
        Copy-Item -LiteralPath (Join-Path $caOut 'usr\share\doc\ca-certificates\copyright') -Destination (Join-Path $licDir 'ca-certificates')

        $baseCFlags = '/nologo /Os /MT /Gy /Gw /D_CRT_SECURE_NO_WARNINGS'
        $cmakeCommon = @(
            '-G', 'Ninja',
            "-DCMAKE_MAKE_PROGRAM=$($ninja.Replace('\', '/'))",
            "-DCMAKE_C_COMPILER=$($clangCl.Replace('\', '/'))",
            "-DCMAKE_CXX_COMPILER=$($clangCl.Replace('\', '/'))",
            "-DCMAKE_AR=$($llvmLib.Replace('\', '/'))",
            '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_POLICY_VERSION_MINIMUM=3.5',
            '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded',
            "-DCMAKE_INSTALL_PREFIX=$($prefix.Replace('\', '/'))",
            "-DCMAKE_PREFIX_PATH=$($prefix.Replace('\', '/'))",
            '-DBUILD_SHARED_LIBS=OFF',
            '-DBUILD_TESTING=OFF'
        )
        $jobs = [Math]::Max(1, [Math]::Min(8, [Environment]::ProcessorCount))

        $buildCmake = {
            param([string]$Name, [string]$SourceDir, [string]$BuildDir, [bool]$Install, [string[]]$Extra)
            $log = Join-Path $nativeRoot "$Name.log"
            Write-Host "  [$Name]"
            $cfgArgs = @('-S', $SourceDir, '-B', $BuildDir) + $cmakeCommon + $Extra
            Invoke-Logged $log $false $cmake $cfgArgs
            Invoke-Logged $log $true $cmake @('--build', $BuildDir, '-j', "$jobs")
            if ($Install) {
                Invoke-Logged $log $true $cmake @('--install', $BuildDir)
            }
        }

        # 1. zlib
        Invoke-Checked $tarExe @('-xf', $pins['zlib-1.3.2.tar.gz'], '-C', $srcRoot)
        $zlibSrc = Join-Path $srcRoot 'zlib-1.3.2'
        & $buildCmake 'zlib' $zlibSrc (Join-Path $zlibSrc 'out') $true @(
            "-DCMAKE_C_FLAGS=$baseCFlags",
            '-DZLIB_BUILD_TESTING=OFF', '-DZLIB_BUILD_SHARED=OFF',
            '-DZLIB_BUILD_STATIC=ON', '-DZLIB_BUILD_EXAMPLES=OFF'
        )
        $zlibLib = Find-FirstFile $libDir @('zs.lib', 'zlibstatic.lib', 'zlib.lib')
        Copy-Item -LiteralPath (Join-Path $zlibSrc 'LICENSE') -Destination (Join-Path $licDir 'zlib')

        # 2. bzip2 (7 C files, no upstream CMakeLists.txt)
        Write-Host '  [bzip2]'
        Invoke-Checked $tarExe @('-xf', $pins['bzip2-1.0.8.tar.gz'], '-C', $srcRoot)
        $bzSrc = Join-Path $srcRoot 'bzip2-1.0.8'
        $bzObjs = @()
        foreach ($unit in @('blocksort', 'huffman', 'crctable', 'randtable', 'compress', 'decompress', 'bzlib')) {
            $obj = Join-Path $bzSrc "$unit.obj"
            Invoke-Checked $clangCl @('/nologo', '/Os', '/MT', '/Gy', '/Gw', '/D_CRT_SECURE_NO_WARNINGS', '/D_CRT_NONSTDC_NO_WARNINGS', '/c', (Join-Path $bzSrc "$unit.c"), "/Fo$obj")
            $bzObjs += $obj
        }
        $bzLib = Join-Path $libDir 'bz2.lib'
        Invoke-Checked $llvmLib (@('/nologo', "/out:$bzLib") + $bzObjs)
        Copy-Item -LiteralPath (Join-Path $bzSrc 'bzlib.h') -Destination (Join-Path $incDir 'bzlib.h')
        Copy-Item -LiteralPath (Join-Path $bzSrc 'LICENSE') -Destination (Join-Path $licDir 'bzip2')

        # 3. xz (liblzma)
        Invoke-Checked $tarExe @('-xf', $pins['xz-5.8.4.tar.xz'], '-C', $srcRoot)
        $xzSrc = Join-Path $srcRoot 'xz-5.8.4'
        & $buildCmake 'xz' $xzSrc (Join-Path $xzSrc 'out') $true @(
            "-DCMAKE_C_FLAGS=$baseCFlags",
            '-DXZ_TOOL_XZ=OFF', '-DXZ_TOOL_XZDEC=OFF', '-DXZ_TOOL_LZMADEC=OFF',
            '-DXZ_TOOL_LZMAINFO=OFF', '-DXZ_DOC=OFF', '-DXZ_NLS=OFF', '-DXZ_DOXYGEN=OFF'
        )
        $lzmaLib = Find-FirstFile $libDir @('liblzma.lib', 'lzma.lib')
        Copy-Item -LiteralPath (Join-Path $xzSrc 'COPYING') -Destination (Join-Path $licDir 'xz')

        # 4. zstd
        Invoke-Checked $tarExe @('-xf', $pins['zstd-1.5.7.tar.gz'], '-C', $srcRoot)
        $zstdSrc = Join-Path $srcRoot 'zstd-1.5.7'
        & $buildCmake 'zstd' (Join-Path $zstdSrc 'build\cmake') (Join-Path $zstdSrc 'out') $true @(
            "-DCMAKE_C_FLAGS=$baseCFlags",
            '-DZSTD_BUILD_SHARED=OFF', '-DZSTD_BUILD_STATIC=ON',
            '-DZSTD_BUILD_PROGRAMS=OFF', '-DZSTD_BUILD_TESTS=OFF',
            '-DZSTD_BUILD_CONTRIB=OFF', '-DZSTD_USE_STATIC_RUNTIME=ON'
        )
        $zstdLib = Find-FirstFile $libDir @('zstd_static.lib', 'libzstd_static.lib', 'zstd.lib')
        Copy-Item -LiteralPath (Join-Path $zstdSrc 'LICENSE') -Destination (Join-Path $licDir 'zstd')

        $incFwd = $incDir.Replace('\', '/')
        $zlibFwd = $zlibLib.Replace('\', '/')
        $bzFwd = $bzLib.Replace('\', '/')
        $lzmaFwd = $lzmaLib.Replace('\', '/')
        $zstdFwd = $zstdLib.Replace('\', '/')

        # 5. libarchive
        Invoke-Checked $tarExe @('-xf', $pins['libarchive-3.8.2.tar.xz'], '-C', $srcRoot)
        $laSrc = Join-Path $srcRoot 'libarchive-3.8.2'
        $laOut = Join-Path $laSrc 'out'
        & $buildCmake 'libarchive' $laSrc $laOut $true @(
            "-DCMAKE_C_FLAGS=$baseCFlags /DLZMA_API_STATIC",
            "-DZLIB_INCLUDE_DIR=$incFwd", "-DZLIB_LIBRARY=$zlibFwd",
            "-DBZIP2_INCLUDE_DIR=$incFwd", "-DBZIP2_LIBRARIES=$bzFwd",
            "-DLIBLZMA_INCLUDE_DIR=$incFwd", "-DLIBLZMA_LIBRARY=$lzmaFwd",
            "-DZSTD_INCLUDE_DIR=$incFwd", "-DZSTD_LIBRARY=$zstdFwd",
            '-DENABLE_MBEDTLS=OFF', '-DENABLE_NETTLE=OFF', '-DENABLE_OPENSSL=OFF',
            '-DENABLE_CNG=OFF', '-DENABLE_LIBB2=OFF', '-DENABLE_LZ4=OFF',
            '-DENABLE_LIBXML2=OFF', '-DENABLE_EXPAT=OFF', '-DENABLE_PCREPOSIX=OFF',
            '-DENABLE_PCRE2POSIX=OFF', '-DENABLE_TAR=OFF', '-DENABLE_CPIO=OFF',
            '-DENABLE_CAT=OFF', '-DENABLE_UNZIP=OFF', '-DENABLE_TEST=OFF',
            '-DENABLE_ACL=OFF', '-DENABLE_XATTR=OFF', '-DENABLE_ICONV=OFF',
            '-DENABLE_WERROR=OFF'
        )
        $laCfg = Get-Content -LiteralPath (Join-Path $laOut 'config.h')
        foreach ($codec in @('LIBZ', 'LIBBZ2', 'LIBLZMA', 'LIBZSTD')) {
            if (-not ($laCfg -contains "#define HAVE_$codec 1")) {
                throw "libarchive missing $codec"
            }
        }
        Copy-Item -LiteralPath (Join-Path $laSrc 'COPYING') -Destination (Join-Path $licDir 'libarchive')

        # 6. curl (Schannel TLS; callers pass the embedded CA bundle)
        Invoke-Checked $tarExe @('-xf', $pins['curl-8.17.0.tar.xz'], '-C', $srcRoot)
        $curlSrc = Join-Path $srcRoot 'curl-8.17.0'
        & $buildCmake 'curl' $curlSrc (Join-Path $curlSrc 'out') $true @(
            "-DCMAKE_C_FLAGS=$baseCFlags",
            "-DZLIB_INCLUDE_DIR=$incFwd", "-DZLIB_LIBRARY=$zlibFwd",
            '-DBUILD_CURL_EXE=OFF', '-DBUILD_EXAMPLES=OFF',
            '-DBUILD_LIBCURL_DOCS=OFF', '-DBUILD_MISC_DOCS=OFF', '-DENABLE_CURL_MANUAL=OFF',
            '-DHTTP_ONLY=ON', '-DCURL_USE_SCHANNEL=ON', '-DCURL_USE_OPENSSL=OFF',
            '-DCURL_USE_LIBPSL=OFF', '-DCURL_USE_LIBSSH2=OFF', '-DCURL_USE_LIBSSH=OFF',
            '-DCURL_USE_PKGCONFIG=OFF', '-DUSE_NGHTTP2=OFF', '-DUSE_LIBIDN2=OFF',
            '-DUSE_WIN32_IDN=ON', '-DUSE_WIN32_LDAP=OFF', '-DCURL_BROTLI=OFF',
            '-DCURL_ZSTD=OFF', '-DCURL_DISABLE_LDAP=ON', '-DCURL_STATIC_CRT=ON',
            '-DCURL_CA_BUNDLE=none', '-DCURL_CA_PATH=none'
        )
        Copy-Item -LiteralPath (Join-Path $curlSrc 'COPYING') -Destination (Join-Path $licDir 'curl')

        # 7. libgit2 (WinHTTP TLS, built-in SHA-1/regex, Win32 SHA-256)
        Invoke-Checked $tarExe @('-xf', $pins['libgit2-1.9.2.tar.gz'], '-C', $srcRoot)
        $gitSrc = Join-Path $srcRoot 'libgit2-1.9.2'
        & $buildCmake 'libgit2' $gitSrc (Join-Path $gitSrc 'out') $true @(
            "-DCMAKE_C_FLAGS=$baseCFlags",
            "-DZLIB_INCLUDE_DIR=$incFwd", "-DZLIB_LIBRARY=$zlibFwd",
            '-DBUILD_CLI=OFF', '-DBUILD_TESTS=OFF', '-DBUILD_EXAMPLES=OFF',
            '-DSTATIC_CRT=ON', '-DUSE_HTTPS=WinHTTP', '-DUSE_SSH=OFF',
            '-DUSE_NTLMCLIENT=OFF', '-DUSE_SHA1=CollisionDetection',
            '-DUSE_SHA256=Win32', '-DREGEX_BACKEND=builtin', '-DUSE_BUNDLED_ZLIB=OFF'
        )
        Copy-Item -LiteralPath (Join-Path $gitSrc 'COPYING') -Destination (Join-Path $licDir 'libgit2')

        # Drop unpacked source/build trees after installing headers, libs and licenses.
        Remove-Item -LiteralPath $srcRoot -Recurse -Force
        [System.IO.File]::WriteAllText($readyFile, "$stamp`n", $utf8NoBom)
    }

    $zlibLib = Find-FirstFile $libDir @('zs.lib', 'zlibstatic.lib', 'zlib.lib')
    $bzLib = Find-FirstFile $libDir @('bz2.lib')
    $lzmaLib = Find-FirstFile $libDir @('liblzma.lib', 'lzma.lib')
    $zstdLib = Find-FirstFile $libDir @('zstd_static.lib', 'libzstd_static.lib', 'zstd.lib')
    $archiveLib = Find-FirstFile $libDir @('archive_static.lib', 'archive.lib', 'libarchive.lib')
    $curlLib = Find-FirstFile $libDir @('libcurl.lib', 'libcurl_a.lib', 'curl.lib')
    $git2Lib = Find-FirstFile $libDir @('git2.lib', 'libgit2.lib')

    # Stage immutable embedded runtime data (never registry-side discovery scripts).
    $stage = Join-Path $cache ("embedded-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $runtimeTgz = Join-Path $cache 'runtime.tgz'
    try {
        $stageReg = Join-Path $stage 'registry'
        $stageBin = Join-Path $stage 'bin'
        $stageLic = Join-Path $stage 'licenses'
        New-Item -ItemType Directory -Force -Path $stageReg | Out-Null
        New-Item -ItemType Directory -Force -Path $stageBin | Out-Null
        New-Item -ItemType Directory -Force -Path $stageLic | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'src\prelude.js') -Destination (Join-Path $stage 'prelude.js')
        Copy-Item -Path (Join-Path $licDir '*') -Destination $stageLic -Force

        $registryRevision = 'dirty'
        if (Test-Path -LiteralPath (Join-Path $Registry '.git')) {
            $regStatus = (& git -C $Registry status --porcelain)
            if (-not $regStatus) {
                $registryRevision = (& git -C $Registry rev-parse HEAD).Trim()
                $regTime = (& git -C $Registry show -s --format=%ct HEAD).Trim()
                [System.IO.File]::WriteAllText((Join-Path $stageReg '.revision'), "$registryRevision`n", $utf8NoBom)
                [System.IO.File]::WriteAllText((Join-Path $stageReg '.revision-time'), "$regTime`n", $utf8NoBom)
            }
        }
        foreach ($dir in (Get-ChildItem -LiteralPath $Registry -Directory -Force)) {
            if ($dir.Name -eq '.git') { continue }
            if ($dir.Name -eq '.index') {
                $destIdx = Join-Path $stageReg '.index'
                New-Item -ItemType Directory -Force -Path $destIdx | Out-Null
                foreach ($f in (Get-ChildItem -LiteralPath $dir.FullName -Filter '*.json' -File)) {
                    Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $destIdx $f.Name)
                }
                continue
            }
            if ($dir.Name.StartsWith('.')) { continue }
            $files = @(Get-ChildItem -LiteralPath $dir.FullName -File | Where-Object {
                ($_.Name -eq 'package.json') -or ($_.Extension -eq '.js' -and $_.Name -ne 'resolve.js')
            })
            if ($files.Count -eq 0) { continue }
            $destPkg = Join-Path $stageReg $dir.Name
            New-Item -ItemType Directory -Force -Path $destPkg | Out-Null
            foreach ($f in $files) {
                Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $destPkg $f.Name)
            }
        }

        $caDir = Join-Path $nativeRoot 'ca\usr\share\ca-certificates\mozilla'
        $certs = @(Get-ChildItem -LiteralPath $caDir -Filter '*.crt' -File | Sort-Object Name)
        if ($certs.Count -eq 0) { throw "No CA certificates found in $caDir" }
        $caStream = [System.IO.File]::Create((Join-Path $stage 'ca.pem'))
        try {
            foreach ($crt in $certs) {
                $b = [System.IO.File]::ReadAllBytes($crt.FullName)
                $caStream.Write($b, 0, $b.Length)
            }
        } finally {
            $caStream.Dispose()
        }

        Write-DeterministicTgz $stage $runtimeTgz
    } finally {
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    }
    $assetsHash = Get-Sha256 $runtimeTgz

    # Build the CRT-free command shim embedded into thorn.exe for profile installs.
    $shimObj = Join-Path $cache 'shim.obj'
    $shimExe = Join-Path $cache 'shim.exe'
    Invoke-Checked $clang @(
        '--target=x86_64-pc-windows-msvc', '-std=c11', '-Os',
        '-fno-builtin', '-fno-stack-protector',
        '-Wall', '-Wextra', '-Werror',
        '-c', (Join-Path $repoRoot 'native\shim_win.c'), '-o', $shimObj
    )
    Invoke-Checked $lldLink @(
        '/nologo', "/out:$shimExe", '/machine:x64', '/subsystem:console',
        '/entry:shim_main', '/nodefaultlib', '/opt:ref', '/opt:icf', '/Brepro',
        $shimObj, 'kernel32.lib'
    )
    $shimDlls = @(Get-CoffImports $llvmReadObj $shimExe)
    foreach ($dll in $shimDlls) {
        if ($dll.ToLowerInvariant() -ne 'kernel32.dll') {
            throw "Unexpected shim dependency: $dll"
        }
    }

    # Compile native host and embedded assets.
    $hostObj = Join-Path $cache 'host.obj'
    $assetsObj = Join-Path $cache 'assets.obj'
    $defsHeader = Join-Path $cache 'thorn_defs.h'
    $runtimeFwd = $runtimeTgz.Replace('\', '/')
    $shimFwd = $shimExe.Replace('\', '/')
    $defsText = @(
        "#define THORN_VERSION `"$Version`"",
        "#define THORN_COMMIT `"$commit`"",
        "#define THORN_ASSETS `"$assetsHash`"",
        "#define THORN_RUNTIME_TGZ `"$runtimeFwd`"",
        "#define THORN_SHIM_EXE `"$shimFwd`""
    ) -join "`n"
    [System.IO.File]::WriteAllText($defsHeader, "$defsText`n", $utf8NoBom)

    Invoke-Checked $clang @(
        '--target=x86_64-pc-windows-msvc', '-std=gnu11', '-Os',
        '-fms-runtime-lib=static', '-ffunction-sections', '-fdata-sections',
        '-Wall', '-Wextra', '-Werror',
        '-DCURL_STATICLIB', '-DLIBARCHIVE_STATIC', '-DTHORN_CLI',
        '-include', $defsHeader,
        '-isystem', $incDir,
        '-c', (Join-Path $repoRoot 'native\host.c'), '-o', $hostObj
    )
    Invoke-Checked $clang @(
        '--target=x86_64-pc-windows-msvc',
        '-include', $defsHeader,
        '-c', (Join-Path $repoRoot 'native\assets.S'), '-o', $assetsObj
    )

    # Compile LLVM IR shards in parallel via Ninja.
    $objDir = Join-Path $cache 'win-obj'
    if (Test-Path -LiteralPath $objDir) { Remove-Item -LiteralPath $objDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $objDir | Out-Null
    $ninjaLines = New-Object System.Collections.Generic.List[string]
    $clangEsc = '"' + $clang.Replace('\', '/') + '"'
    $ninjaLines.Add('rule llc')
    $ninjaLines.Add("  command = $clangEsc --target=x86_64-pc-windows-msvc -O2 -march=x86-64-v3 -ffp-contract=off -Wno-override-module -ffunction-sections -fdata-sections -faddrsig -c `$in -o `$out")
    $ninjaLines.Add('  description = LLC $out')
    $objects = New-Object System.Collections.Generic.List[string]
    foreach ($s in $shards) {
        $inPath = Join-Path $irDir $s
        $outPath = Join-Path $objDir "$s.obj"
        $ninjaLines.Add("build $(Escape-NinjaPath $outPath): llc $(Escape-NinjaPath $inPath)")
        $objects.Add($outPath)
    }
    $ninjaFile = Join-Path $objDir 'build.ninja'
    [System.IO.File]::WriteAllText($ninjaFile, (($ninjaLines -join "`n") + "`n"), $utf8NoBom)
    Write-Host "Compiling $($shards.Count) Windows LLVM IR shards..."
    Invoke-Logged (Join-Path $cache 'win-ir-compile.log') $false $ninja @('-C', $objDir)

    # Link standalone thorn.exe with static CRT (/MT) and Windows system libraries only.
    $outExe = Join-Path $binDir 'thorn.exe'
    $rspPath = Join-Path $objDir 'link.rsp'
    $rspItems = New-Object System.Collections.Generic.List[string]
    foreach ($o in $objects) { $rspItems.Add('"' + $o.Replace('\', '/') + '"') }
    foreach ($extra in @($hostObj, $assetsObj, $git2Lib, $curlLib, $archiveLib, $zlibLib, $bzLib, $lzmaLib, $zstdLib)) {
        $rspItems.Add('"' + $extra.Replace('\', '/') + '"')
    }
    $sysLibs = @(
        'kernel32.lib', 'synchronization.lib', 'bcrypt.lib', 'ws2_32.lib',
        'advapi32.lib', 'userenv.lib', 'crypt32.lib', 'secur32.lib',
        'winhttp.lib', 'rpcrt4.lib', 'ole32.lib', 'iphlpapi.lib',
        'normaliz.lib', 'ntdll.lib', 'xmllite.lib', 'legacy_stdio_definitions.lib',
        'libcmt.lib', 'libucrt.lib', 'libvcruntime.lib'
    )
    foreach ($sl in $sysLibs) { $rspItems.Add($sl) }
    [System.IO.File]::WriteAllText($rspPath, (($rspItems -join "`n") + "`n"), $utf8NoBom)

    Invoke-Checked $lldLink @(
        '/nologo', "/out:$outExe", '/machine:x64', '/subsystem:console',
        '/stack:8388608', '/opt:ref', '/opt:safeicf', '/Brepro',
        '/nodefaultlib:msvcrt', '/nodefaultlib:msvcrtd', '/nodefaultlib:libcmtd',
        "@$rspPath"
    )

    $imports = @(Get-CoffImports $llvmReadObj $outExe)
    Write-Host "Imports: $($imports -join ', ')"
    foreach ($dll in $imports) {
        if (-not (Test-SystemDll $dll)) {
            throw "Unexpected non-system DLL dependency: $dll"
        }
    }
    if (-not (Test-BinaryContainsAscii $outExe "thorn-commit:$commit")) {
        throw "Missing embedded thorn-commit:$commit marker in $outExe"
    }

    $exeHash = Get-Sha256 $outExe
    $record = @(
        "sha256 $exeHash",
        "thorn $commit",
        "registry $registryRevision",
        "blood $bloodVersion",
        "native $stamp"
    ) -join "`n"
    [System.IO.File]::WriteAllText((Join-Path $binDir 'thorn.build'), "$record`n", $utf8NoBom)

    Invoke-Checked $outExe @('--version')

    if ($Test) {
        $fixObj = Join-Path $cache 'win-fixture.obj'
        $fixExe = Join-Path $cache 'win-fixture.exe'
        Invoke-Checked $clangCl @(
            '/nologo', '/MT', '/W4', '/WX', '/O2', '/D_CRT_SECURE_NO_WARNINGS',
            "/Fo$fixObj", "/Fe$fixExe",
            (Join-Path $repoRoot 'tests\windows.c'),
            '/link', '/nologo', 'ws2_32.lib'
        )
        & (Join-Path $repoRoot 'tests\windows.ps1') -Thorn $outExe -Fixture $fixExe
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            throw "tests/windows.ps1 exited $LASTEXITCODE"
        }
    }
} finally {
    if ($tempIr -and (Test-Path -LiteralPath $tempIr)) {
        Remove-Item -LiteralPath $tempIr -Recurse -Force -ErrorAction SilentlyContinue
    }
    Pop-Location
}
