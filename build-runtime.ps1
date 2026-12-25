param(
    # 4diac FORTE Build Environment (https://github.com/eclipse-4diac/4diac-fbe); its
    # toolchain builds open62541, libmodbus etc. and links everything statically.
    # On Linux (PowerShell 7): ~/4diac/4diac-fbe, a clone of the FBE's tag of the FORTE release.
    [string]$Fbe = $(if ($env:FORDIAC_FBE) { $env:FORDIAC_FBE } elseif ($IsLinux) { Join-Path $HOME '4diac/4diac-fbe' } else { 'C:\4diac-fbe' }),
    # Config name (fbe/configurations/<name>.txt) or path below it (e.g. pi/modules-pi).
    [string]$Config = $(if ($IsLinux) { 'modules-linux' } else { 'modules-win' }),
    # 4diac FORTE release built against; must match the IDE that exports the types.
    [string]$ForteTag = '3.3.0',
    # Only fetch and patch the FORTE source (build-project.ps1 compares exports against it).
    [switch]$FetchOnly
)
# Builds FORTE only, from the exports build-modules.ps1 validated and wrote.
$ErrorActionPreference = 'Stop'
# Windows allows 260 characters per path, and the build's deepest files are 174 below this folder.
$depth = $PSScriptRoot.TrimEnd('\').Length + 1
if (-not $IsLinux -and $depth -gt 80) {
    throw "This folder's path is too long for the build ($depth characters; Windows allows 260 per file and the build needs about 175 more): $PSScriptRoot. Move the kit to C:\forte-kit and run it from there."
}
$root = Join-Path $PSScriptRoot 'fbe'
# The FBE builds $root/4diac-forte when it exists (instead of its own bundled FORTE).
$forte = Join-Path $root '4diac-forte'
if (-not (Test-Path (Join-Path $forte 'CMakeLists.txt'))) {
    # git reports progress on stderr, which Windows PowerShell 5.1 turns into errors under 'Stop'.
    $ErrorActionPreference = 'Continue'
    & git -c advice.detachedHead=false -c core.longpaths=true clone -q --depth 1 --branch $ForteTag https://github.com/eclipse-4diac/4diac-forte.git $forte
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE -ne 0) { throw "Could not fetch 4diac FORTE $ForteTag" }
}
$have = (& git -C $forte describe --tags --exact-match 2>$null)
if ($have -ne $ForteTag) { throw "fbe/4diac-forte is at '$have', expected $ForteTag; delete it to re-fetch" }
# Fixes to the FORTE release (forte-patches/*.patch), applied in name order as a stack: a later
# patch may change what an earlier one added, so only the newest applied one still reverses
# cleanly. Found from the top down; the patches after it are applied.
$ErrorActionPreference = 'Continue'
$patches = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'forte-patches') -Filter '*.patch' | Sort-Object Name)
$applied = -1
for ($i = $patches.Count - 1; $i -ge 0; $i--) {
    & git -C $forte apply --reverse --check $patches[$i].FullName 2>$null
    if ($LASTEXITCODE -eq 0) { $applied = $i; break }
}
foreach ($patch in $patches[($applied + 1)..($patches.Count - 1)]) {
    if ($applied + 1 -ge $patches.Count) { break }
    & git -C $forte apply $patch.FullName
    if ($LASTEXITCODE -ne 0) { throw "Could not apply $($patch.Name) to fbe/4diac-forte" }
    "Applied $($patch.Name)"
}
$ErrorActionPreference = 'Stop'
if ($FetchOnly) { return }
Push-Location $root
try {
    # Out-of-tree FBE build: configurations/ and build/ live in $root. Call the shell script
    # directly; compile.cmd pauses on errors and then exits with 0.
    if ($IsLinux) {
        if (-not (Test-Path "$Fbe/toolchains/bin/sh")) { & sh "$Fbe/toolchains/etc/install.sh" }
    } elseif (-not (Test-Path "$Fbe\toolchains\bin\sh.exe")) { & cmd.exe /c "`"$Fbe\toolchains\etc\install.cmd`"" }
    # The FBE hands its configuration's settings to CMake only when a build is configured from
    # scratch, and its own clean misses this out-of-tree build: a changed configuration starts
    # with a fresh CMake cache.
    $cache = Join-Path $root "build/$(Split-Path -Leaf $Config)/forte/build/CMakeCache.txt"
    $file = Join-Path $root "configurations/$Config.txt"
    if ((Test-Path $cache) -and (Get-Item $file).LastWriteTime -gt (Get-Item $cache).LastWriteTime) {
        Remove-Item $cache
        "Configuration $Config changed: CMake configures afresh"
    }
    # cget keeps a dependency it has installed, built with the old settings. Without its async operations
    # (UA_MULTITHREADING, forte-patches/0011) FORTE closes at its first method call, so what open62541 was
    # built with is compared with the configuration at every build, and it is built again when they differ.
    $prefix = Join-Path $root "build/$(Split-Path -Leaf $Config)"
    $header = Join-Path $prefix 'include/open62541/config.h'
    $wanted = if ((Get-Content -Raw $file) -match '(?m)^UA_MULTITHREADING:STRING=(\d+)') { $Matches[1] } else { '0' }
    function Get-BuiltThreading {
        if ((Test-Path $header) -and (Get-Content -Raw $header) -match '(?m)^#define UA_MULTITHREADING (\d+)') { $Matches[1] }
    }
    $before = Get-BuiltThreading
    if ($before -and $before -ne $wanted) {
        "open62541 has UA_MULTITHREADING $before, the configuration $($wanted): it is built again"
        # cget is a shell script: Windows runs it with the toolchain's sh.
        $sh = if ($IsLinux) { 'sh' } else { "$Fbe\toolchains\bin\sh.exe" }
        $ErrorActionPreference = 'Continue'
        & $sh "$Fbe/toolchains/bin/cget" -p $prefix remove -y open62541 | Out-Null
        $removed = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($removed -ne 0 -or (Test-Path (Join-Path $prefix 'cget/pkg/open62541'))) { throw "cget could not remove open62541 from $prefix" }
        if (Test-Path $cache) { Remove-Item $cache }
    }
    # See validate.ps1: native stderr must not abort Windows PowerShell 5.1.
    $ErrorActionPreference = 'Continue'
    if ($IsLinux) { & sh "$Fbe/scripts/compile.sh" $Config }
    else { & "$Fbe\toolchains\bin\sh.exe" "$Fbe\scripts\compile.sh" $Config }
    $built = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($built -ne 0) { throw "FBE build failed; see $root/build/<config>/forte.log" }
    $after = Get-BuiltThreading
    if ($after -ne $wanted) { throw "open62541 was built with UA_MULTITHREADING '$after', the configuration has $wanted" }
}
finally { Pop-Location }
Get-ChildItem -Path (Join-Path $root 'build') -Recurse -Include 'forte.exe', 'forte' -File |
    Where-Object { $_.DirectoryName -like '*output*bin*' } | ForEach-Object { "Runtime: $($_.FullName)" }
