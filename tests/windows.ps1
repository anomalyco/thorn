# Offline end-to-end Windows x64 test suite for Thorn.
# Uses an isolated temporary directory and never mutates the user's profile,
# registry, or global PATH. Compatible with PowerShell 5.1 and PowerShell 7+.
param(
    [Parameter(Mandatory = $true)][string]$Thorn,
    [Parameter(Mandatory = $true)][string]$Fixture
)
$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)

$Thorn = (Resolve-Path -LiteralPath $Thorn).Path
$Fixture = (Resolve-Path -LiteralPath $Fixture).Path

function Check([bool]$Ok, [string]$Why) {
    if (-not $Ok) { throw "FAIL: $Why" }
}

function Write-Utf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}

# Run a process with an explicit isolated environment, capturing stdout/stderr.
function Invoke-Proc([string]$Exe, [string[]]$ArgList, [string]$WorkDir, [hashtable]$EnvMap, [string]$StdinText = $null) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $quoted = @()
    foreach ($a in $ArgList) {
        if ($a.Length -eq 0 -or $a -match '[\s"]') {
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.Append('"')
            $slashes = 0
            foreach ($ch in $a.ToCharArray()) {
                if ($ch -eq '\') { $slashes++; continue }
                if ($ch -eq '"') {
                    [void]$sb.Append('\', $slashes * 2 + 1)
                    [void]$sb.Append('"')
                    $slashes = 0
                    continue
                }
                if ($slashes -gt 0) { [void]$sb.Append('\', $slashes); $slashes = 0 }
                [void]$sb.Append($ch)
            }
            if ($slashes -gt 0) { [void]$sb.Append('\', $slashes * 2) }
            [void]$sb.Append('"')
            $quoted += $sb.ToString()
        } else {
            $quoted += $a
        }
    }
    $psi.Arguments = ($quoted -join ' ')
    $psi.WorkingDirectory = $WorkDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = ($null -ne $StdinText)
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables.Clear()
    foreach ($k in $EnvMap.Keys) {
        if ($null -ne $EnvMap[$k]) {
            $psi.EnvironmentVariables[$k] = [string]$EnvMap[$k]
        }
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($null -ne $StdinText) {
        $p.StandardInput.Write($StdinText)
        $p.StandardInput.Close()
    }
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(60000)) {
        try { $p.Kill() } catch {}
        throw "Process timed out: $Exe $($psi.Arguments)"
    }
    return [pscustomobject]@{
        Code = $p.ExitCode
        Out  = $outTask.Result.Replace("`r`n", "`n")
        Err  = $errTask.Result.Replace("`r`n", "`n")
    }
}

$base = Join-Path $env:TEMP ("thorn win " + [guid]::NewGuid().ToString('N').Substring(0, 8))
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port

try {
    New-Item -ItemType Directory -Force -Path $base | Out-Null
    $homeDir = Join-Path $base 'home'
    $userBin = Join-Path $homeDir '.local\bin'
    $store = Join-Path $base 'data'
    $emptyPath = Join-Path $base 'empty'
    $work = Join-Path $base 'work'
    $hidden = Join-Path $base 'secret.txt'
    foreach ($d in @($homeDir, $userBin, $store, $emptyPath, $work)) {
        New-Item -ItemType Directory -Force -Path $d | Out-Null
    }
    Write-Utf8 $hidden 'do-not-read'

    # Copy thorn.exe alone into the temp dir to prove it has no sibling DLL dependency.
    $cli = Join-Path $base 'thorn.exe'
    Copy-Item -LiteralPath $Thorn -Destination $cli

    $makeEnv = {
        param([string]$StorePath, [string]$RegPath = $null, [string]$PathVal = $emptyPath)
        $m = @{
            'SystemRoot'      = $env:SystemRoot
            'USERPROFILE'     = $homeDir
            'LOCALAPPDATA'    = (Join-Path $homeDir 'AppData\Local')
            'TEMP'            = (Join-Path $base 'tmp')
            'TMP'             = (Join-Path $base 'tmp')
            'PATH'            = $PathVal
            'THORN_HOME'      = $StorePath
            'THORN_OFFLINE'   = '1'
            'THORN_HOST_LEAK' = 'must-not-leak'
            'NO_COLOR'        = '1'
        }
        if ($RegPath) { $m['THORN_REGISTRY'] = $RegPath }
        return $m
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $base 'tmp') | Out-Null

    # 1. Version, help, and embedded registry snapshot.
    $r = Invoke-Proc $cli @('--version') $work (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -match '^thorn \S+$') "version failed: $($r.Code) $($r.Out) $($r.Err)"
    $r = Invoke-Proc $cli @('--help') $work (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out -match 'install' -and $r.Out -match 'build') "help failed: $($r.Code)"
    $r = Invoke-Proc $cli @('versions', 'node') $work (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim().Length -gt 0) "embedded registry versions node failed: $($r.Err)"
    $r = Invoke-Proc $cli @('search', 'ripgrep') $work (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out -match 'ripgrep') "embedded registry search failed: $($r.Err)"
    $r = Invoke-Proc $cli @('info', 'node', '--json') $work (& $makeEnv $store)
    Check ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json).name -eq 'node') "info --json failed: $($r.Err)"
    Write-Output 'PASS: version, help and embedded registry'

    # 2. Seed a pinned offline archive holding the standalone fixture tool (tests thorn.unpack + zip/tar + links).
    $toolStage = Join-Path $base 'tool-stage\tool-1.0\bin'
    New-Item -ItemType Directory -Force -Path $toolStage | Out-Null
    Copy-Item -LiteralPath $Fixture -Destination (Join-Path $toolStage 'gen.exe')
    $toolZip = Join-Path $base 'tool.zip'
    $sysTar = Join-Path $env:SystemRoot 'System32\tar.exe'
    & $sysTar -a -cf $toolZip -C (Join-Path $base 'tool-stage') 'tool-1.0'
    Check ($LASTEXITCODE -eq 0) 'creating tool.zip'
    $toolSha = (Get-FileHash -LiteralPath $toolZip -Algorithm SHA256).Hash.ToLowerInvariant()
    $toolUrl = 'https://example.invalid/tool-1.0.zip'
    $seedSource = {
        param([string]$StorePath)
        $srcDir = Join-Path $StorePath 'sources'
        New-Item -ItemType Directory -Force -Path $srcDir | Out-Null
        Copy-Item -LiteralPath $toolZip -Destination (Join-Path $srcDir $toolSha) -Force
    }
    & $seedSource $store

    # 3. Sandboxed build (Casket LPAC), source copy, requires/$deps, multi-output, compose, and log capture.
    $proj = Join-Path $work 'proj'
    Write-Utf8 (Join-Path $proj 'src\hello.txt') 'from-src'
    $hiddenJson = $hidden.Replace('\', '\\')
    Write-Utf8 (Join-Path $proj 'tool.js') @"
export default thorn.unpack({
  name: "gen",
  version: "1.0.0",
  platform: "windows-amd64",
  archives: [{ url: "$toolUrl", sha256: "$toolSha" }],
  links: { "bin/gen-alias.exe": "gen.exe" },
})
"@
    Write-Utf8 (Join-Path $proj 'lib.js') @"
const gen = thorn.import("./tool.js")
export default thorn.build({
  name: "greeting",
  outputs: ["out", "dev"],
  tools: [gen],
  run: [gen.path("bin/gen-alias.exe"), "--emit", "greeting", "hi"],
})
"@
    Write-Utf8 (Join-Path $proj 'thorn.js') @"
const gen = thorn.import("./tool.js")
const greeting = thorn.import("./lib.js")
export default thorn.build({
  name: "probe",
  source: "./src",
  tools: [gen],
  requires: [greeting],
  env: {
    READ_SRC: "hello.txt",
    READ_DEP: "bin/greeting.txt",
    CHECK_PORT: "$port",
    CHECK_HIDDEN: "$hiddenJson",
    BATCH_CMD: "wrap",
    temp: "ignored-case-check",
  },
  run: [gen.path("bin/gen.exe"), "--emit", "probe", thorn.platform],
})
"@
    $r = Invoke-Proc $cli @('plan', 'thorn.js') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out -match 'probe' -and $r.Out -match 'greeting') "plan failed: $($r.Err)"
    $r = Invoke-Proc $cli @('why', 'greeting', 'thorn.js') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out -match 'probe -> greeting') "why failed: $($r.Out) $($r.Err)"

    # Build must print ONLY the output path on stdout (no build-stdout-noise leak).
    $r = Invoke-Proc $cli @('build', 'thorn.js') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0) "build failed ($($r.Code)): $($r.Err)"
    $outPath = $r.Out.Trim()
    Check ($outPath -notmatch 'build-stdout-noise' -and (Test-Path -LiteralPath (Join-Path $outPath 'bin\probe.exe'))) "unexpected build stdout: $outPath"
    Check (-not $listener.Pending()) 'sandbox reached host loopback listener'

    # Re-building is a cache hit returning the exact same path.
    $r2 = Invoke-Proc $cli @('build', 'thorn.js') $proj (& $makeEnv $store)
    Check ($r2.Code -eq 0 -and $r2.Out.Trim() -eq $outPath -and $r2.Err -match 'reuse') "cache reuse failed: $($r2.Out) $($r2.Err)"

    # Create a decoy probe.exe in cwd to verify thorn run searches package PATH before cwd.
    Write-Utf8 (Join-Path $proj 'probe.exe') 'not-a-real-exe'
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'probe') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'windows-amd64:from-src:hi') "run probe failed: $($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'probe', '--echo-args', 'a b', '', 'q"x', 'end\') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq "[a b]`n[]`n[q`"x]`n[end\]") "arg quoting failed: [$($r.Out)] err=[$($r.Err)]"
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'probe', '--exit', '42') $proj (& $makeEnv $store)
    Check ($r.Code -eq 42) "exit code forwarding failed: got $($r.Code)"
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'wrap', 'arg1') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'batch:windows-amd64:from-src:hi:arg1') "run .cmd failed: $($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    # Batch quoting must keep cmd.exe metacharacters literal and fail closed on ", %, CR, and LF.
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'wrap', 'a&echo.INJECTED') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'batch:windows-amd64:from-src:hi:"a&echo.INJECTED"') "batch metachar quoting failed: $($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'wrap', 'a^|b(c);d,e=f') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'batch:windows-amd64:from-src:hi:"a^|b(c);d,e=f"') "batch caret/pipe quoting failed: $($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    foreach ($bad in @('a"&echo INJECTED&"', 'x %OS%', "a`necho INJECTED", "a`recho INJECTED")) {
        $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'wrap', $bad) $proj (& $makeEnv $store)
        Check ($r.Code -ne 0 -and $r.Out -notmatch 'INJECTED' -and $r.Out -notmatch 'Windows_NT' -and $r.Err -match 'cannot safely pass argument') "batch arg should be rejected: code=$($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    }
    # Backslash recipe path works.
    $r = Invoke-Proc $cli @('run', 'proj\thorn.js', '--', 'probe') $work (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'windows-amd64:from-src:hi') "backslash recipe path failed: $($r.Err)"
    # thorn shell launches cmd.exe with package bin on PATH.
    $r = Invoke-Proc $cli @('shell', 'proj\thorn.js') $work (& $makeEnv $store) "probe`r`nexit`r`n"
    Check ($r.Code -eq 0 -and $r.Out -match 'windows-amd64:from-src:hi') "shell failed: $($r.Code) out=[$($r.Out)] err=[$($r.Err)]"
    Write-Output 'PASS: unpack, sandboxed build, isolation, deps, run, quoting, .cmd and shell'

    # 4. Compose, failure build-log capture, output-path leak rejection, and unsupported script/network rejection.
    Write-Utf8 (Join-Path $proj 'compose.js') @"
const probe = thorn.import("./thorn.js")
export default thorn.compose({
  "bin/composed.exe": probe.path("bin/probe.exe"),
  "bin/composed.txt": probe.path("bin/probe.txt"),
})
"@
    $r = Invoke-Proc $cli @('run', 'compose.js', '--', 'composed') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'windows-amd64:from-src:hi') "compose failed: $($r.Err)"

    Write-Utf8 (Join-Path $proj 'fail.js') @"
const gen = thorn.import("./tool.js")
export default thorn.build({ name: "boom", run: [gen.path("bin/gen.exe"), "--fail"] })
"@
    $r = Invoke-Proc $cli @('build', 'fail.js') $proj (& $makeEnv $store)
    Check ($r.Code -eq 3 -and $r.Err -match 'fixture-diagnostic-marker') "build failure log capture failed: code=$($r.Code) err=[$($r.Err)]"

    Write-Utf8 (Join-Path $proj 'leak.js') @"
const gen = thorn.import("./tool.js")
export default thorn.build({ name: "leaky", run: [gen.path("bin/gen.exe"), "--leak-out"] })
"@
    $r = Invoke-Proc $cli @('build', 'leak.js') $proj (& $makeEnv $store)
    Check ($r.Code -ne 0 -and $r.Err -match 'temporary output path') "leak check failed: code=$($r.Code) err=[$($r.Err)]"

    Write-Utf8 (Join-Path $proj 'cmd.js') 'export default thorn.build({ name: "cmdok", run: ["cmd.exe", "/d", "/c", "echo ok>%out%\\hi.txt"] })'
    $r = Invoke-Proc $cli @('build', 'cmd.js') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0) "cmd.exe build failed: code=$($r.Code) err=[$($r.Err)]"
    $cmdOut = (Get-Content -Raw (Join-Path $r.Out.Trim() 'hi.txt')).Trim()
    Check ($cmdOut -eq 'ok') "cmd.exe output mismatch: [$cmdOut]"

    Write-Utf8 (Join-Path $proj 'script.js') 'export default thorn.build({ name: "sh", script: "echo hi" })'
    $r = Invoke-Proc $cli @('build', 'script.js') $proj (& $makeEnv $store)
    Check ($r.Code -ne 0 -and $r.Err -match 'script steps are not supported on windows-amd64') "script rejection failed: $($r.Err)"

    Write-Utf8 (Join-Path $proj 'net.js') @"
const gen = thorn.import("./tool.js")
export default thorn.build({ name: "net", network: true, run: [gen.path("bin/gen.exe"), "--emit", "net", "x"] })
"@
    $netEnv = & $makeEnv $store
    $netEnv.Remove('THORN_OFFLINE')
    $netEnv['THORN_CACHE'] = '0'
    $r = Invoke-Proc $cli @('build', 'net.js') $proj $netEnv
    Check ($r.Code -ne 0 -and $r.Err -match 'network steps are not supported on windows-amd64') "network step rejection failed: $($r.Err)"
    Write-Output 'PASS: compose, build log capture, leak rejection and policy errors'

    # 5. Cache pack and restore into a fresh store (with backslash cache path).
    $cacheDir = Join-Path $base 'exported-cache'
    $r = Invoke-Proc $cli @('pack', $cacheDir, 'thorn.js') $proj (& $makeEnv $store)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -match '^[0-9a-f]{64}$') "pack failed: $($r.Out) $($r.Err)"
    $digest = $r.Out.Trim()
    $restored = Join-Path $base 'restored'
    $r = Invoke-Proc $cli @('restore', $cacheDir, $digest) $proj (& $makeEnv $restored)
    Check ($r.Code -eq 0) "restore failed: $($r.Err)"
    $r = Invoke-Proc $cli @('run', 'thorn.js', '--', 'probe') $proj (& $makeEnv $restored)
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'windows-amd64:from-src:hi' -and $r.Err.Trim() -eq '') "restored run failed: out=[$($r.Out)] err=[$($r.Err)]"
    Write-Output 'PASS: cache pack and offline restore'

    # 6. Local registry: direct run + warm launch cache, install/switch/conflict/uninstall/rollback/sync/gc
    #    using NTFS junctions and standalone shims (no Developer Mode or admin required).
    $reg = Join-Path $base 'registry'
    Write-Utf8 (Join-Path $reg '.revision') "0123456789abcdef0123456789abcdef01234567`n"
    Write-Utf8 (Join-Path $reg '.index\gen.json') '{"versions":["1.0.0"]}'
    Write-Utf8 (Join-Path $reg '.index\probe.json') '{"versions":["1.0.0","2.0.0"]}'
    Write-Utf8 (Join-Path $reg '.index\other.json') '{"versions":["2.0.0"]}'
    Write-Utf8 (Join-Path $reg 'gen\default.js') @"
export default thorn.unpack({
  name: "gen",
  version: "1.0.0",
  platform: "windows-amd64",
  archives: [{ url: "$toolUrl", sha256: "$toolSha" }],
})
"@
    Write-Utf8 (Join-Path $reg 'probe\default.js') @"
const gen = thorn.import("gen@1.0.0")
const env = thorn.version === "1.0.0" ? { EXTRA_CMD: "old", BATCH_CMD: "pbat" } : {}
export default thorn.build({
  name: "probe",
  version: thorn.version,
  env,
  run: [gen.path("bin/gen.exe"), "--emit", "probe", thorn.version],
})
"@
    Write-Utf8 (Join-Path $reg 'other\default.js') @"
const gen = thorn.import("gen@1.0.0")
export default thorn.build({
  name: "other",
  version: thorn.version,
  run: [gen.path("bin/gen.exe"), "--emit", "other", thorn.version],
})
"@
    $pStore = Join-Path $base 'pstore'
    & $seedSource $pStore
    $pEnv = & $makeEnv $pStore $reg $userBin
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'

    # Direct `thorn run probe@1` picks probe.exe even though old.exe and pbat.cmd also exist.
    $r = Invoke-Proc $cli @('run', 'probe@1') $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq '1.0.0') "direct run probe@1 failed: out=[$($r.Out)] err=[$($r.Err)]"
    $launchFiles = @(Get-ChildItem -LiteralPath (Join-Path $pStore 'launch') -Filter '*.json' -File)
    Check ($launchFiles.Count -eq 1) "expected 1 launch cache file, got $($launchFiles.Count)"
    $r = Invoke-Proc $cli @('run', 'probe@1') $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq '1.0.0' -and $r.Err.Trim() -eq '') "warm launch failed: err=[$($r.Err)]"

    # Rollback with no history fails.
    $r = Invoke-Proc $cli @('rollback') $work $pEnv
    Check ($r.Code -ne 0) 'rollback without previous profile should fail'

    # Install probe@1 (with userBin already on PATH using backslashes: should not warn to add to PATH).
    $r = Invoke-Proc $cli @('install', 'probe@1') $work $pEnv
    Check ($r.Code -eq 0 -and $r.Err -notmatch 'add .* to PATH') "install probe@1 failed: $($r.Err)"
    # Verify output link is a junction and bin/probe.exe is a regular shim (not a symlink).
    $outItem = Get-Item -LiteralPath (Join-Path $pStore 'profile\outputs\probe') -Force
    Check ($outItem.LinkType -eq 'Junction') "expected Junction for profile/outputs/probe, got $($outItem.LinkType)"
    $shimItem = Get-Item -LiteralPath (Join-Path $userBin 'probe.exe') -Force
    Check (($shimItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) 'expected non-symlink shim for probe.exe'

    $r = Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq '1.0.0') "shim probe.exe failed: $($r.Out) $($r.Err)"
    $r = Invoke-Proc (Join-Path $userBin 'probe.exe') @('--echo-args', 'hello world', 'x"y', '') $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq "[hello world]`n[x`"y]`n[]") "shim arg quoting failed: [$($r.Out)]"
    $r = Invoke-Proc (Join-Path $userBin 'probe.exe') @('--exit', '7') $work $pEnv
    Check ($r.Code -eq 7) "shim exit code failed: $($r.Code)"
    $r = Invoke-Proc (Join-Path $userBin 'old.exe') @() $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq '1.0.0') "shim old.exe failed: $($r.Out) $($r.Err)"
    $r = Invoke-Proc $cmdExe @('/d', '/c', (Join-Path $userBin 'pbat.cmd'), 'ok') $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'batch:1.0.0:ok') "batch shim failed: $($r.Out) $($r.Err)"
    $r = Invoke-Proc $cli @('list') $work $pEnv
    Check ($r.Code -eq 0 -and $r.Out.Trim() -eq 'probe@1.0.0') "list failed: [$($r.Out)]"

    # Conflict with an unrelated user file must leave the current profile untouched.
    $otherShim = Join-Path $userBin 'other.exe'
    Write-Utf8 $otherShim 'mine'
    $r = Invoke-Proc $cli @('install', 'probe@2', 'other@2.0.0') $work $pEnv
    Check ($r.Code -ne 0) 'conflicting install should fail'
    Check ((Get-Content -LiteralPath $otherShim -Raw) -eq 'mine') 'user file was overwritten'
    $r = Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv
    Check ($r.Out.Trim() -eq '1.0.0') 'profile changed after failed install'
    Remove-Item -LiteralPath $otherShim -Force

    # Switch probe to 2.0.0 and install other@2.0.0; old.exe and pbat.cmd are removed.
    $r = Invoke-Proc $cli @('install', 'probe', 'other@2.0.0') $work $pEnv
    Check ($r.Code -eq 0) "switch install failed: $($r.Err)"
    Check ((Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv).Out.Trim() -eq '2.0.0') 'probe did not switch to 2.0.0'
    Check ((Invoke-Proc $otherShim @() $work $pEnv).Out.Trim() -eq '2.0.0') 'other@2.0.0 failed'
    Check (-not (Test-Path -LiteralPath (Join-Path $userBin 'old.exe'))) 'old.exe not removed'
    Check (-not (Test-Path -LiteralPath (Join-Path $userBin 'pbat.cmd'))) 'pbat.cmd not removed'

    # Rollback swaps back to probe@1.0.0, and rollback again returns to probe@2.0.0 + other@2.0.0.
    $r = Invoke-Proc $cli @('rollback') $work $pEnv
    Check ($r.Code -eq 0) "rollback failed: $($r.Err)"
    Check ((Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv).Out.Trim() -eq '1.0.0') 'rollback did not restore 1.0.0'
    Check (-not (Test-Path -LiteralPath $otherShim)) 'rollback left other.exe'
    $r = Invoke-Proc $cli @('rollback') $work $pEnv
    Check ($r.Code -eq 0) "second rollback failed: $($r.Err)"
    Check ((Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv).Out.Trim() -eq '2.0.0') 'second rollback failed'

    # Uninstall removes owned shim, preserves user-replaced file.
    $r = Invoke-Proc $cli @('uninstall', 'probe') $work $pEnv
    Check ($r.Code -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $userBin 'probe.exe'))) "uninstall probe failed: $($r.Err)"
    Remove-Item -LiteralPath $otherShim -Force
    Write-Utf8 $otherShim 'replaced'
    $r = Invoke-Proc $cli @('uninstall', 'other') $work $pEnv
    Check ($r.Code -eq 0 -and (Get-Content -LiteralPath $otherShim -Raw) -eq 'replaced') 'uninstall removed user replacement'
    Check ((Invoke-Proc $cli @('list') $work $pEnv).Out.Trim() -eq '') 'list not empty after uninstall'
    Remove-Item -LiteralPath $otherShim -Force

    # Lock + sync a project profile, then gc preview and apply.
    $syncDir = Join-Path $work 'sync'
    Write-Utf8 (Join-Path $syncDir 'profile.js') "export default [thorn.import('probe@2')]"
    $r = Invoke-Proc $cli @('lock', 'profile.js') $syncDir $pEnv
    Check ($r.Code -eq 0 -and (Test-Path -LiteralPath (Join-Path $syncDir 'thorn.lock'))) "lock failed: $($r.Err)"
    $r = Invoke-Proc $cli @('sync', 'profile.js') $syncDir $pEnv
    Check ($r.Code -eq 0) "sync failed: $($r.Err)"
    Check ((Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv).Out.Trim() -eq '2.0.0') 'synced probe failed'
    $r = Invoke-Proc $cli @('gc') $work $pEnv
    Check ($r.Code -eq 0) "gc preview failed: $($r.Err)"
    $r = Invoke-Proc $cli @('gc', '--apply') $work $pEnv
    Check ($r.Code -eq 0) "gc apply failed: $($r.Err)"
    Check ((Invoke-Proc (Join-Path $userBin 'probe.exe') @() $work $pEnv).Out.Trim() -eq '2.0.0') 'gc broke active profile'
    Write-Output 'PASS: launch cache, install, junctions, shims, conflict, rollback, uninstall, lock, sync and gc'

    # 7. Local Git registry update via libgit2 (file:// and file:///C:/... + backslash path).
    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($gitCmd) {
        $gitReg = Join-Path $base 'git-reg'
        Copy-Item -LiteralPath $reg -Destination $gitReg -Recurse
        Remove-Item -LiteralPath (Join-Path $gitReg '.revision') -Force
        & git -C $gitReg -c core.autocrlf=false init -q
        & git -C $gitReg -c core.autocrlf=false add -A
        & git -C $gitReg -c core.autocrlf=false -c user.name=Test -c user.email=test@example.invalid commit -q -m init
        $rev = (& git -C $gitReg rev-parse HEAD).Trim()
        $gStore = Join-Path $base 'gstore'
        $gEnv = & $makeEnv $gStore $null $emptyPath
        $gEnv['THORN_REGISTRY_URL'] = $gitReg
        $gEnv.Remove('THORN_OFFLINE')
        $r = Invoke-Proc $cli @('registry', 'update', '--json') $work $gEnv
        Check ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json).revision -eq $rev) "registry update (path) failed: $($r.Out) $($r.Err)"
        $gEnv['THORN_REGISTRY_URL'] = 'file:///' + $gitReg.Replace('\', '/')
        $r = Invoke-Proc $cli @('registry', 'update', '--json') $work $gEnv
        Check ($r.Code -eq 0 -and ($r.Out | ConvertFrom-Json).revision -eq $rev) "registry update (file:///) failed: $($r.Out) $($r.Err)"
        Write-Output 'PASS: local git registry update (libgit2)'
    }

    # 8. Archive codecs (gzip, bzip2, xz, zstd), default LOCALAPPDATA store, and upgrade receipt lock.
    $tarVer = (& $sysTar --version | Out-String)
    foreach ($ext in @('tar.gz', 'tar.bz2', 'tar.xz', 'tar.zst')) {
        if ($ext -eq 'tar.zst' -and $tarVer -notmatch 'libzstd') { continue }
        $arc = Join-Path $base "tool.$ext"
        & $sysTar -a -cf $arc -C (Join-Path $base 'tool-stage') 'tool-1.0'
        Check ($LASTEXITCODE -eq 0) "creating tool.$ext"
        $arcSha = (Get-FileHash -LiteralPath $arc -Algorithm SHA256).Hash.ToLowerInvariant()
        Copy-Item -LiteralPath $arc -Destination (Join-Path (Join-Path $store 'sources') $arcSha) -Force
        $tag = $ext.Replace('.', '-')
        $rec = Join-Path $proj "codec-$tag.js"
        Write-Utf8 $rec "export default thorn.unpack({ name: 'c-$tag', platform: 'windows-amd64', archives: [{ url: 'https://example.invalid/tool.$ext', sha256: '$arcSha' }] })"
        $r = Invoke-Proc $cli @('build', $rec) $proj (& $makeEnv $store)
        Check ($r.Code -eq 0 -and (Test-Path -LiteralPath (Join-Path $r.Out.Trim() 'bin\gen.exe'))) "unpack $ext failed: $($r.Err)"
    }
    $defEnv = & $makeEnv $store
    $defEnv.Remove('THORN_HOME')
    $r = Invoke-Proc $cli @('list') $work $defEnv
    Check ($r.Code -eq 0 -and (Test-Path -LiteralPath (Join-Path $homeDir 'AppData\Local\thorn\store'))) "default LOCALAPPDATA store failed: $($r.Err)"

    $upgDir = Join-Path $base 'upg'
    New-Item -ItemType Directory -Force -Path $upgDir | Out-Null
    Copy-Item -LiteralPath $cli -Destination (Join-Path $upgDir 'thorn.exe')
    Write-Utf8 (Join-Path $upgDir 'install.json') '{"app":"wrong"}'
    $upgEnv = & $makeEnv $store
    $upgEnv.Remove('THORN_OFFLINE')
    $r = Invoke-Proc (Join-Path $upgDir 'thorn.exe') @('upgrade') $upgDir $upgEnv
    Check ($r.Code -ne 0 -and $r.Err -match 'invalid Thorn install receipt') "upgrade lock blocked reading install.json: $($r.Err)"
    Write-Output 'PASS: archive codecs (gz/bz2/xz/zst), default LOCALAPPDATA and upgrade lock'

    Write-Output 'Windows x64 passed'
} finally {
    $listener.Stop()
    if (Test-Path -LiteralPath $base) {
        Get-ChildItem -LiteralPath $base -Recurse -Force -Directory -ErrorAction SilentlyContinue |
            Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 } |
            ForEach-Object { try { [IO.Directory]::Delete($_.FullName) } catch {} }
        Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    }
}
