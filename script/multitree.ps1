[CmdletBinding()]
param(
    [ValidateSet('Update', 'Try', 'Accept', 'Rollback', 'Launch', 'Status')]
    [string]$Action = 'Update',
    [string]$Project
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$build = Join-Path (Split-Path $repo -Parent) '.build'
$statePath = Join-Path $build 'multitree.json'
$base = '53049128656d3c46bf910399794d78b2ae83c10e'
$upstream = 'https://github.com/zed-industries/zed.git'
function Run-Git([string]$Dir, [string[]]$GitArgs) {
    & git -C $Dir @GitArgs
    if ($LASTEXITCODE) { throw "Git failed in $Dir ($($GitArgs[0]))."}
}
function Save-State {
    $tmp = "$statePath.tmp"
    [IO.File]::WriteAllText($tmp, ($state | ConvertTo-Json))
    [IO.File]::Move($tmp, $statePath, $true)
}
function Start-Build([string]$Source, [string]$Profile) {
    if (!$Source) { throw 'No build selected.' }
    $exe = Join-Path $Source 'target/debug/zed.exe'
    if (!(Test-Path -LiteralPath $exe)) { throw "Missing $exe" }
    $projectPath = if ($Project) { (Resolve-Path -LiteralPath $Project).Path } else { (Get-Location).Path }
    $env:ZED_RELEASE_CHANNEL = 'dev'
    Start-Process -FilePath $exe -WorkingDirectory $Source -ArgumentList ('--user-data-dir "{0}" "{1}"' -f (Join-Path $build $Profile), $projectPath)
}
New-Item -Type Directory -Path $build -Force | Out-Null
$guard = [IO.File]::Open((Join-Path $build 'multitree.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    $state = if (Test-Path $statePath) { Get-Content $statePath -Raw | ConvertFrom-Json } else {
        [pscustomobject]@{ active=$repo; previous=$null; candidate=$null; activeTag='v1.32.0'; previousTag=$null; candidateTag=$null }
    }
    foreach ($key in 'activePatch','candidatePatch','previousPatch') {
        if (!$state.PSObject.Properties[$key]) {
            $value = if ($key -eq 'activePatch' -and $state.active -eq $repo) { '72a18d0a0682affd1adfa9a9cf69e0fce8dc8839' }
            $state | Add-Member -NotePropertyName $key -NotePropertyValue $value
        }
    }
    switch ($Action) {
        Status { $state; return }
        Launch { Start-Build $state.active 'demo-data'; return }
        Try { Start-Build $state.candidate 'trial-data'; return }
        Accept {
            if (!$state.candidate -or !(Test-Path "$($state.candidate)/target/debug/zed.exe")) { throw 'No built candidate.' }
            $state.previous, $state.previousTag = $state.active, $state.activeTag
            $state.active, $state.activeTag = $state.candidate, $state.candidateTag
            $state.previousPatch, $state.activePatch = $state.activePatch, $state.candidatePatch
            $state.candidate = $state.candidateTag = $state.candidatePatch = $null
            Save-State
            $state
            return
        }
        Rollback {
            if (!$state.previous -or !(Test-Path "$($state.previous)/target/debug/zed.exe")) { throw 'No previous build.' }
            $state.active, $state.previous = $state.previous, $state.active
            $state.activeTag, $state.previousTag = $state.previousTag, $state.activeTag
            $state.activePatch, $state.previousPatch = $state.previousPatch, $state.activePatch
            Save-State
            $state
            return
        }
    }
    $release = Invoke-RestMethod 'https://api.github.com/repos/zed-industries/zed/releases/latest'
    $tag = $release.tag_name
    if ($release.prerelease -or $tag -notmatch '^v\d+\.\d+\.\d+$') { throw "Unexpected release: $tag" }
    $paths = @('.', ':(exclude)README.md', ':(exclude)script/multitree.ps1', ':(exclude)script/multitree-cli/**')
    $patchRevision = Run-Git $repo (@('log','-1','--format=%H',"$base..HEAD",'--') + $paths)
    if (!$patchRevision) { throw 'Missing multiTree feature commits. Clone the full customZed repository.' }
    if ($state.activePatch -eq $patchRevision -and $state.activeTag -eq $tag -and (Test-Path "$($state.active)/target/debug/zed.exe")) { "Active build uses the latest stable base: $tag"; return }
    if ($state.candidatePatch -eq $patchRevision -and $state.candidateTag -eq $tag -and (Test-Path "$($state.candidate)/target/debug/zed.exe")) { "Candidate ready: $tag. Use -Action Try."; return }
    $id = [guid]::NewGuid().ToString('N').Substring(0,8)
    $candidate = Join-Path $build "updates/$tag-$id"
    $patches = Join-Path $candidate 'patches'
    $src = Join-Path $candidate 'zed'
    New-Item -ItemType Directory -Path $patches -Force | Out-Null
    $files = @(Run-Git $repo (@('format-patch','--binary','-o',$patches,"$base..HEAD",'--') + $paths))
    if (!$files.Count) { throw 'No multiTree patches found.' }
    Run-Git $candidate @('clone','--depth','1','--branch',$tag,$upstream,$src)
    foreach ($file in $files) { Run-Git $src @('-c','user.name=multiTree updater','-c','user.email=multitree@localhost','am',$file) }
    if ((Get-Content "$src/crates/zed/RELEASE_CHANNEL" -Raw).Trim() -ne 'stable') { throw 'Expected the stable channel.' }
    $channel = Select-String -Path "$src/rust-toolchain.toml" -Pattern '^channel\s*=\s*"([^"]+)"'
    $env:RUSTUP_TOOLCHAIN = $channel.Matches[0].Groups[1].Value
    $localRustup = Join-Path $build 'cargo/bin/rustup.exe'
    if (Test-Path $localRustup) {
        $env:CARGO_HOME = Join-Path $build cargo
        $env:RUSTUP_HOME = Join-Path $build rustup
        $env:PATH = "$env:CARGO_HOME\bin;$env:PATH"
    }
    $env:CARGO_INCREMENTAL = '0'
    $env:CARGO_PROFILE_DEV_DEBUG = '0'
    & rustup.exe toolchain install $env:RUSTUP_TOOLCHAIN --profile minimal
    if ($LASTEXITCODE) { throw 'Rust toolchain installation failed.' }
    $finder = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $finder -latest -products '*' -requires 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' -property installationPath
    if (!$vs) {
        $vs = & $finder -products '*' -property installationPath | Where-Object {
            Test-Path "$_\VC\Tools\MSVC\*\bin\Hostx64\x64\cl.exe"
        } | Select-Object -First 1
    }
    if (!$vs) { throw 'Visual Studio C++ tools not found.' }
    $env:MULTITREE_VSDEV = Join-Path $vs 'Common7/Tools/VsDevCmd.bat'
    Push-Location $src
    try {
        cmd.exe /d /c 'call "%MULTITREE_VSDEV%" -arch=x64 -host_arch=x64 && cargo build -j 1 --locked -p zed --bin zed'
        if ($LASTEXITCODE) { throw "Build failed in $src" }
        if (!(Test-Path 'target/debug/conpty.dll') -or !(Test-Path 'target/debug/OpenConsole.exe')) {
            $pkg = Get-ChildItem target/debug/build -Filter conpty.nupkg.zip -Recurse | Select-Object -First 1
            if (!$pkg) { throw 'Missing ConPTY package.' }
            $zip = [IO.Compression.ZipFile]::OpenRead($pkg.FullName)
            try {
                foreach ($member in 'runtimes/win-x64/native/conpty.dll','build/native/runtimes/x64/OpenConsole.exe') {
                    $entry = $zip.GetEntry($member)
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path "$src/target/debug" $entry.Name), $true)
                }
            } finally { $zip.Dispose() }
        }
    } finally { Pop-Location }
    $state.candidatePatch = $patchRevision
    $state.candidate, $state.candidateTag = $src, $tag
    Save-State
    "Candidate ready: $tag. Use -Action Try, then -Action Accept after checking Git and terminal switching."
} finally { $guard.Dispose() }
