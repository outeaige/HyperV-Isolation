#requires -Version 5.1
# Validate the guide as data only. No browser, device queries, installer or network.
[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root=Split-Path -Parent $PSScriptRoot
. "$root\lib\State.ps1"
. "$root\lib\Host.ps1"
$script:checks=0
function Assert-GuideCase([bool]$Valid,[string]$Name) {
    if (-not $Valid) { throw "Guide verification failed: $Name" }
    $script:checks++
}
function Read-GuideText([string]$Relative) {
    $utf8=[Text.UTF8Encoding]::new($false,$true)
    [IO.File]::ReadAllText((Join-Path $root $Relative),$utf8).Replace([string][char]13,'')
}
$version=(Get-IsolationPlan).Version
$guide=Read-GuideText '先看这里.html'
$readme=Read-GuideText 'README.md'
$pack=Read-GuideText 'tools/Pack.ps1'
$ignore=Read-GuideText '.gitignore'
Assert-GuideCase ($guide.Contains($version)) 'guide version'
Assert-GuideCase ($readme.Contains("releases/download/v$version/HyperV-Isolation-Guide-$version.html")) 'guide download'
Assert-GuideCase ($readme.Contains("releases/download/v$version/HyperV-Isolation-$version.zip")) 'release download'
Assert-GuideCase ($pack.Contains("HyperV-Isolation-$version.zip")) 'archive version'
foreach ($file in 'AGENT.md','docs/验收.md','docs/发布与教程.md','docs/操作手册.md') {
    Assert-GuideCase ((Read-GuideText $file).Contains($version)) "document version $file"
}
foreach ($file in '先看这里.html','tests/Test-Guide.ps1','docs/images/network.svg','docs/images/network-mobile.svg','docs/images/hardware.svg','docs/images/hardware-mobile.svg') {
    Assert-GuideCase ([IO.File]::Exists((Join-Path $root $file))) "file $file"
    Assert-GuideCase ($pack.Contains("'$file'") -and ($ignore.Split([char]10) -ccontains "!/$file")) "allowlists $file"
    if ($file.EndsWith('.svg')) {
        $image=Read-GuideText $file
        Assert-GuideCase ($readme.Contains($file) -and $image.Contains('<title ') -and $image.Contains('<desc ')) "diagram $file"
        Assert-GuideCase ($image -notmatch '(?i)<script|<!DOCTYPE|<foreignObject|\b(?:href|on[a-z]+)\s*=|url\((?!#)') "static SVG $file"
    }
}
$policy=[regex]::Match($guide,'<meta http-equiv="Content-Security-Policy" content="([^"]+)">').Groups[1].Value
Assert-GuideCase ($policy.Contains("default-src 'none'") -and $policy.Contains("connect-src 'none'") -and $policy.Contains("form-action 'none'")) 'local page policy'
Assert-GuideCase ($guide -notmatch '(?i)<(?:iframe|form|object|embed|link|base)\b|\s(?:src|srcset|action|on[a-z]+)=|\shref="(?!#)|url\((?!#)|@import\b') 'no linked resources'
Assert-GuideCase ($guide -notmatch '(?:\bfetch\s*\(|XMLHttpRequest|sendBeacon|new WebSocket|localStorage|sessionStorage|document\.cookie|\binnerHTML\s*=)') 'no network or persistent page state'
foreach ($tag in 'script','style') {
    $parts=[regex]::Matches($guide,"(?s)<$tag>(.*?)</$tag>")
    Assert-GuideCase ($parts.Count -eq 1) "one $tag element"
    $sha=[Security.Cryptography.SHA256]::Create()
    try {
        $payload=[Text.Encoding]::UTF8.GetBytes($parts[0].Groups[1].Value)
        $hash=[Convert]::ToBase64String($sha.ComputeHash($payload))
    } finally { $sha.Dispose() }
    Assert-GuideCase ($policy.Contains("$tag-src 'sha256-$hash'")) "content hash $tag"
}
$ids=@([regex]::Matches($guide,'\sid="([^"]+)"') | ForEach-Object {$_.Groups[1].Value})
Assert-GuideCase ($ids.Count -eq @($ids | Sort-Object -Unique).Count) 'unique IDs'
foreach ($ref in [regex]::Matches($guide,'(?:\b(?:aria-controls|aria-labelledby|for)="|href="#|url\(#)([\w-]+)')) {
    Assert-GuideCase ($ids -ccontains $ref.Groups[1].Value) ('reference '+$ref.Groups[1].Value)
}
foreach ($mode in 'up','down','back') {
    Assert-GuideCase ($guide.Contains(('data-stage="{0}"' -f $mode))) "node state $mode"
}
$example=Get-IsolationSizing -Threads 16 -FreeGiB 12 -TotalGiB 32 -FreeBytes 240GB -IsoBytes 9GB
Assert-GuideCase ($guide.Contains(('id="vcpus">{0} vCPU' -f $example.Cpu))) 'initial CPU'
Assert-GuideCase ($guide.Contains(('id="range">4–{0} GiB' -f $example.MemoryGB))) 'initial memory range'
Assert-GuideCase ($guide.Contains(('id="startup">启动用 {0} GiB' -f $example.StartupGB))) 'initial startup'
Assert-GuideCase ($guide.Contains(('<strong>{0} GiB</strong>' -f $example.DiskGB))) 'initial disk'
Write-Output "PASS offline guide, documents and diagrams ($script:checks assertions)"
