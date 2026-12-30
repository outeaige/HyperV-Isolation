#requires -Version 5.1
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutDir)
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
. "$root\lib\Media.ps1"
$OutDir=Resolve-IsolationMediaPath $OutDir
if (($OutDir+'\').StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase)) { throw '请在源码目录外打包。' }
$null=Read-IsolationLock $root
$items=@(
    '先看这里.html','tests/Test-Guide.ps1',
    'docs/images/network.svg','docs/images/network-mobile.svg','docs/images/hardware.svg','docs/images/hardware-mobile.svg',
    'lib/Gpu.ps1','guest/Compute.cmd','guest/GpuProbe.cs','guest/Verify-Compute.ps1',
    'tests/Test-Gpu.ps1','tests/Test-Prepare.ps1','ISO/README.md','docs/算力共享.md','.github/ISSUE_TEMPLATE/installation.md',
    'LICENSE','一键部署.cmd','lib/WindowsMedia.ps1','lib/Readiness.ps1','lib/Diagnostics.ps1','tests/Test-Flow.ps1','tests/Test-Automation.ps1','tests/Test-WindowsMedia.ps1',
    '.gitignore','.gitattributes','README.md','AGENT.md','Start.cmd','Start.ps1','Deploy.ps1','dependencies.lock.json',
    'gateway/boot.sh','gateway/init.sh','gateway/lease.sh','gateway/build.py','gateway/tools_iso.py','gateway/firewall.nft',
    'guest/Verify-Network.ps1','lib/State.ps1','lib/Host.ps1','lib/Media.ps1','lib/Machines.ps1','lib/Lifecycle.ps1',
    'tests/Test-Guest.ps1','tests/Test-Machines.ps1','tests/Test-Media.ps1','tests/Test-State.ps1','tests/test_gateway.py',
    'tests/Run-Offline.ps1','tools/Pack.ps1','docs/操作手册.md','docs/验收.md','docs/发布与教程.md'
)
$deny=@(
    '(?i)(?<![a-z0-9])[a-z]:[\\][a-z0-9]',
    '(?i)(?:vless|ss|vmess|trojan)://[^''"\s+]{6,}@',
    '(?i)[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}',
    '(?i)(?<![0-9a-f])(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?![0-9a-f])',
    '(?i)-----BEGIN [A-Z ]*PRIVATE KEY-----|gh[pousr]_[a-z0-9]{20,}|github_pat_[a-z0-9_]{20,}',
    '(?i)(?<![\w])(?:password|bearer|token|secret|api_key)\s*[:=]\s*["''][^"'']{10,}["'']'
)
$bytes=@{}
$utf8=[Text.UTF8Encoding]::new($false,$true)
foreach ($rel in $items) {
    $path=Resolve-IsolationMediaPath (Join-Path $root $rel)
    if (-not [IO.File]::Exists($path)) { throw "Missing: $rel" }
    $bytes[$rel]=[IO.File]::ReadAllBytes($path)
    $body=$utf8.GetString($bytes[$rel])
    if ($body.Contains([char]0)) { throw "Binary: $rel" }
    foreach ($pattern in $deny) {
        if ($body -match $pattern) { throw "Privacy review required: $rel" }
    }
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.IO.Compression
[void][IO.Directory]::CreateDirectory($OutDir)
$name='HyperV-Isolation-0.3.0-preview.2.zip'
$target=Join-Path $OutDir $name
$checksum=$target+'.sha256'
if ([IO.File]::Exists($target) -or [IO.File]::Exists($checksum)) { throw '输出已存在。请选择新的输出目录。' }
$stage=$target+'.'+[guid]::NewGuid().ToString('N')+'.part'
$stream=[IO.File]::Open($stage,'CreateNew','Write','None')
try {
    $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Create,$false,[Text.Encoding]::UTF8)
    try {
        foreach ($rel in $items) {
            $entry=$zip.CreateEntry(('HyperV-Isolation/'+$rel),[IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime=[DateTimeOffset]::new(2000,1,1,0,0,0,[TimeSpan]::Zero)
            $data=$entry.Open()
            try { $data.Write($bytes[$rel],0,$bytes[$rel].Length) } finally { $data.Dispose() }
        }
    } finally { $zip.Dispose() }
} finally { $stream.Dispose() }

# Reopen and compare every byte to the reviewed text held in memory.
$check=[IO.Compression.ZipFile]::OpenRead($stage)
try {
    if ($check.Entries.Count -ne $items.Count) { throw 'Unexpected entry count' }
    foreach ($rel in $items) {
        $entry=$check.GetEntry('HyperV-Isolation/'+$rel)
        if (-not $entry) { throw "Missing ZIP member: $rel" }
        $content=$entry.Open()
        $mem=[IO.MemoryStream]::new()
        try {
            $content.CopyTo($mem)
            if ([Convert]::ToBase64String($mem.ToArray()) -cne [Convert]::ToBase64String($bytes[$rel])) { throw 'ZIP verification failed.' }
        } finally { $mem.Dispose(); $content.Dispose() }
    }
} finally { $check.Dispose() }
[IO.File]::Move($stage,$target)
$digest=(Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText($checksum,($digest+'  '+$name+[Environment]::NewLine),[Text.Encoding]::ASCII)
[pscustomobject]@{Files=$items.Count;File=$name;SHA256=$digest}
