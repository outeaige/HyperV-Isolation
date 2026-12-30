#requires -Version 5.1
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Cache,[Parameter(Mandatory)][string]$Work)
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
. "$root\lib\Media.ps1"
$Cache=Resolve-IsolationMediaPath $Cache
$Work=Resolve-IsolationMediaPath $Work
if (($Work+'\').StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase)) { throw '请在源码目录外选择测试目录。' }
if (-not [IO.Directory]::Exists($Work)) { [void][IO.Directory]::CreateDirectory($Work) }
$runs=Join-Path $Work ('offline-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $runs
$oldTemp=$env:TEMP
$oldTmp=$env:TMP
try {
    $env:TMP=$env:TEMP=$runs
    $files=@(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -Recurse -File)
    foreach ($file in $files) {
        $errors=$null
        $null=[Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$null,[ref]$errors)
        if ($errors.Count) {throw "PowerShell syntax: $($file.Name)"}
        $raw=[IO.File]::ReadAllBytes($file.FullName)
        if ($raw[0] -ne 239 -or $raw[1] -ne 187 -or $raw[2] -ne 191) { throw "Missing UTF-8 BOM: $($file.Name)" }
    }
    Write-Output "PASS PowerShell parser and encoding ($($files.Count) files)"
    Get-IsolationDependencies -SourceRoot $root -Cache $Cache
    Write-Output 'PASS locked dependencies (size, SHA-256, source rules)'
    & "$PSScriptRoot\Test-Guide.ps1"
    & "$PSScriptRoot\Test-State.ps1" -Work $runs
    & "$PSScriptRoot\Test-WindowsMedia.ps1"
    & "$PSScriptRoot\Test-Automation.ps1" -Work $runs -Cache $Cache
    & "$PSScriptRoot\Test-Prepare.ps1" -Work $runs
    & "$PSScriptRoot\Test-Flow.ps1" -Work $runs
    & "$PSScriptRoot\Test-Machines.ps1" -Work $runs
    & "$PSScriptRoot\Test-Gpu.ps1" -Work $runs
    & "$PSScriptRoot\Test-Guest.ps1"
    & "$PSScriptRoot\Test-Media.ps1" -Cache $Cache -Work $runs
    $entry=Read-IsolationLock $root | Where-Object { $_.role -eq 'python' }
    $runtime=Join-Path $runs 'python'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive=Join-Path $Cache $entry.name
    Assert-IsolationFile $archive $entry
    [IO.Compression.ZipFile]::ExtractToDirectory($archive,$runtime)
    & (Join-Path $runtime 'python.exe') -I -B "$PSScriptRoot\test_gateway.py" --cache $Cache --work $runs
    if ($LASTEXITCODE -ne 0) { throw 'Gateway offline suite failed.' }
    Write-Output 'PASS offline only. No VM boot, live network, Windows Setup, GPU or Hyper-V test.'
} finally {
    $env:TMP=$oldTmp
    $env:TEMP=$oldTemp
}
