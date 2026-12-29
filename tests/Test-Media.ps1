# No Hyper-V module, network access or real credentials needed.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Cache,
    [Parameter(Mandatory)][string]$Work
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\Media.ps1')

$Cache = Resolve-IsolationMediaPath $Cache
$Work = Resolve-IsolationMediaPath $Work
if (($Work + '\').StartsWith(($root + '\'), [StringComparison]::OrdinalIgnoreCase)) {
    throw '测试工作目录必须在源码目录之外。'
}
$case = Join-Path $Work ('media test 空格 ' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $case -Force
$script:checks = 0
function Assert-MediaTest([bool]$Pass, [string]$Label) {
    if (-not $Pass) { throw "FAIL $Label" }
    $script:checks++
}
function Assert-MediaFailure([scriptblock]$Action, [string]$Pattern, [string]$Label) {
    $caught = ''
    try { & $Action | Out-Null } catch { $caught = $_.Exception.Message }
    Assert-MediaTest ($caught -match $Pattern) $Label
}
# Block the downloader even if someone later changes an offline default.
function Save-IsolationDependency { throw 'Downloader called in offline tests' }

$result = @(Get-IsolationDependencies -SourceRoot $root -Cache $Cache)
Assert-MediaTest ($result.Count -eq 0) 'cache verification'
$missing = Join-Path $case 'empty'
Assert-MediaFailure { Get-IsolationDependencies $root $missing } '离线缓存不完整' 'no implicit download'
Assert-MediaTest (-not [IO.Directory]::Exists($missing)) 'offline verification does not create a cache'

$validLock = [IO.File]::ReadAllText((Join-Path $root 'dependencies.lock.json'))
$copyPath = Join-Path $case 'dependencies.lock.json'
foreach ($change in @('path','host','scheme','duplicate','digest','size','role','userinfo')) {
    $copy = $validLock | ConvertFrom-Json
    switch ($change) {
        'path'      { $copy[0].name = '../test.apk' }
        'host'      { $copy[0].url = $copy[0].url.Replace('dl-cdn.alpinelinux.org', 'dl-cdn.alpinelinux.org.invalid') }
        'scheme'    { $copy[0].url = $copy[0].url.Replace('https:', 'http:') }
        'duplicate' { $copy[1] = $copy[0] }
        'digest'    { $copy[0].sha256 = 'bad' }
        'size'      { $copy[0].size = 0 }
        'role'      { $copy[0].role = 'unknown' }
        'userinfo'  { $copy[0].url = $copy[0].url.Replace('https://', 'https://test@') }
    }
    [IO.File]::WriteAllText($copyPath, ($copy | ConvertTo-Json -Depth 4))
    Assert-MediaFailure { Get-IsolationDependencies $case $Cache } '依赖清单' "manifest $change"
}

$first = ($validLock | ConvertFrom-Json)[0]
$bad = Join-Path $case $first.name
[IO.File]::WriteAllBytes($bad, [byte[]]::new($first.size))
$before = (Get-FileHash -LiteralPath $bad).Hash
Assert-MediaFailure { Get-IsolationDependencies $root $case } '缓存校验失败' 'same size, wrong digest'
Assert-MediaTest ((Get-FileHash -LiteralPath $bad).Hash -eq $before) 'corrupt file not modified'

$demo = Join-Path $case 'demo.iso'
$digest = @(New-IsolationImage -SourceRoot $root -Cache $Cache -Work $case -OutFile $demo -Demo)
Assert-MediaTest ($digest.Count -eq 1 -and $digest[0] -cmatch '^[0-9a-f]{64}$') 'only digest returned'
Assert-MediaTest ($digest[0] -eq (Get-FileHash -LiteralPath $demo).Hash) 'demo SHA-256'
Assert-MediaFailure { New-IsolationImage -SourceRoot $root -Cache $Cache -Work $case -OutFile $demo -Demo } '输出已存在' 'no overwrite'
Assert-MediaTest ($digest[0] -eq (Get-FileHash -LiteralPath $demo).Hash) 'existing ISO preserved'
Assert-MediaFailure { New-IsolationImage -SourceRoot $root -Cache $Cache -Work $case -OutFile (Join-Path $root 'blocked.iso') -Demo } '源码目录外' 'source output blocked'

# Inspect the root Joliet directory directly. No ISO mounts or second Python install.
function Read-TestDvd([string]$Iso) {
    $bytes = [IO.File]::ReadAllBytes($Iso)
    $ascii = [Text.Encoding]::ASCII
    $sector = 2048
    $descriptor = 16 * $sector
    while ($descriptor + $sector -le $bytes.Length) {
        if ($ascii.GetString($bytes,$descriptor+1,5) -cne 'CD001' -or $bytes[$descriptor] -eq 255) {
            throw 'Missing Joliet volume'
        }
        if ($bytes[$descriptor] -eq 2 -and $ascii.GetString($bytes,$descriptor+88,3) -ceq '%/E') { break }
        $descriptor += $sector
    }
    $rootRecord = $descriptor + 156
    $entry = [BitConverter]::ToUInt32($bytes,$rootRecord+2) * $sector
    $end = $entry + [BitConverter]::ToUInt32($bytes,$rootRecord+10)
    $files = @{}
    while ($entry -lt $end) {
        $size = $bytes[$entry]
        if (-not $size) { $entry += $sector - ($entry % $sector); continue }
        $chars = $bytes[$entry+32]
        if ($chars -gt 1) {
            $name = [Text.Encoding]::BigEndianUnicode.GetString($bytes,$entry+33,$chars) -replace ';1$',''
            $offset = [BitConverter]::ToUInt32($bytes,$entry+2) * $sector
            $length = [BitConverter]::ToUInt32($bytes,$entry+10)
            if ($length -gt $bytes.Length -or $offset + $length -gt $bytes.Length) { throw 'Invalid file extent' }
            $content = [byte[]]::new($length)
            [Array]::Copy($bytes, $offset, $content, 0, $length)
            $files.Add($name, $content)
        }
        $entry += $size
    }
    return $files
}

$original = [IO.File]::ReadAllBytes((Join-Path $root 'guest\Verify-Network.ps1'))
foreach ($index in 0,2) {
    $target = Join-Path $case "tools-$index.iso"
    $hash = @(New-IsolationToolsImage -SourceRoot $root -Cache $Cache -Work $case -OutFile $target -ImageIndex $index)
    Assert-MediaTest ($hash.Count -eq 1 -and $hash[0] -eq (Get-FileHash -LiteralPath $target).Hash) "tools $index SHA-256"
    $dvd = Read-TestDvd $target
    Assert-MediaTest ($dvd.ContainsKey('Verify-Network.ps1') -and
        [Convert]::ToBase64String($dvd['Verify-Network.ps1']) -ceq [Convert]::ToBase64String($original)) "tools $index guest script"
    foreach ($name in 'Compute.cmd','Verify-Compute.ps1','GpuProbe.cs') {
        $expected=[IO.File]::ReadAllBytes((Join-Path $root ('guest\'+$name)))
        Assert-MediaTest ($dvd.ContainsKey($name) -and [Convert]::ToBase64String($dvd[$name]) -ceq [Convert]::ToBase64String($expected)) "GPU tool $name"
    }
    if ($index -eq 0) {
        Assert-MediaTest ($dvd.Count -eq 4 -and -not $dvd.ContainsKey('Autounattend.xml')) 'default tools DVD has no answer file'
        continue
    }
    Assert-MediaTest ($dvd.Count -eq 5 -and $dvd.ContainsKey('Autounattend.xml')) 'setup DVD root contents'
    $text = [Text.Encoding]::UTF8.GetString($dvd['Autounattend.xml'])
    $xml = [xml]$text
    $ns = [Xml.XmlNamespaceManager]::new($xml.NameTable)
    $ns.AddNamespace('w','urn:schemas-microsoft-com:unattend')
    $component = $xml.SelectSingleNode('/w:unattend/w:settings[@pass="windowsPE"]/w:component[@name="Microsoft-Windows-Setup"]', $ns)
    $selection = $component.SelectSingleNode('w:ImageInstall/w:OSImage/w:InstallFrom/w:MetaData', $ns)
    Assert-MediaTest ($selection.Key -ceq '/IMAGE/INDEX' -and $selection.Value -ceq '2') 'image selection'
    $disk = $component.SelectSingleNode('w:DiskConfiguration/w:Disk', $ns)
    Assert-MediaTest ($disk.DiskID -ceq '0' -and $disk.WillWipeDisk -ceq 'false') 'do not wipe disk'
    $destination = $component.SelectSingleNode('w:ImageInstall/w:OSImage/w:InstallTo', $ns)
    Assert-MediaTest ($destination.DiskID -ceq '0' -and $destination.PartitionID -ceq '3') 'target partition'
    Assert-MediaTest ($text -notmatch 'Password|ProductKey|UserAccounts|AutoLogon|AcceptEula') 'no credentials, product keys or EULA acceptance'
}

# Exercise the anonymous pipe with a deliberately invalid synthetic value.
$marker = 'invalid-example-离线-' + [guid]::NewGuid().ToString('N')
$secret = ConvertTo-SecureString $marker -AsPlainText -Force
$sample = [IO.MemoryStream]::new()
try {
    Write-IsolationNodeInput -Stream $sample -NodeUri $secret -Network @{subnet='10.61.92.0/24'}
    $received = [Text.Encoding]::UTF8.GetString($sample.ToArray()) | ConvertFrom-Json
    Assert-MediaTest ($received.uri -ceq $marker -and $received.subnet -eq '10.61.92.0/24') 'UTF-8 pipe'
    $reject = Join-Path $case 'rejected.iso'
    $msg = ''
    try {
        New-IsolationImage -SourceRoot $root -Cache $Cache -Work $case -OutFile $reject -NodeUri $secret -Wan 'test' -Lan 'test' -Client 'test' -Subnet 'test' | Out-Null
    } catch { $msg = $_.Exception.Message }
    Assert-MediaTest ($msg -match '网关构建失败' -and -not $msg.Contains($marker)) 'redacted child failure'
    Assert-MediaTest (-not [IO.File]::Exists($reject)) 'no failed ISO published'
} finally {
    $sample.Dispose()
    $secret.Dispose()
}
Assert-MediaTest (@(Get-ChildItem -LiteralPath $case -Directory -Force).Count -eq 0) 'private stages cleaned'
# Inert metadata and fabricated text files only. Never enumerate or export a real driver.
$stage=Join-Path $case ('gpu-source-'+[guid]::NewGuid().ToString('N'))
$driver=Join-Path $stage 'package\sample.inf_amd64_mock'
[void][IO.Directory]::CreateDirectory($driver)
$profile=@{ Schema=1; VendorId='10DE'; DeviceId='0FFF'; Model='示例卡'; Driver='32.5.3.1'; Package=$false }
$gpuSource=Join-Path $stage 'profile.json'
$inf=Join-Path $driver 'sample.inf'
$catalog=Join-Path $driver 'sample.cat'
function New-TestDisplayDvd([string]$Name) {
    [IO.File]::WriteAllText($gpuSource, ($profile | ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
    $image=Join-Path $case ($Name+'.iso')
    $sha=Invoke-IsolationImageBuild -SourceRoot $root -Cache $Cache -Work $case -OutFile $image -Mode Gpu -GpuSource $stage
    Assert-MediaTest ($sha -eq (Get-FileHash -LiteralPath $image).Hash) "GPU media hash $Name"
    Read-TestDvd $image
}
$d=New-TestDisplayDvd 'pair'
$pair=[Text.Encoding]::UTF8.GetString($d['GPU.json']) | ConvertFrom-Json
Assert-MediaTest ($d.Count -eq 1 -and -not $pair.Package -and $pair.Inf -ceq '' -and $pair.Model -ceq $profile.Model) 'no opt-in no package'
$profile.Package=$true
$lines=@('[Version]','DriverVer = 01/02/2026,32.5.3.1','[Samples]','name=fixture, PCI\VEN_10DE&DEV_0FFF&SUBSYS_00000000')
[IO.File]::WriteAllLines($inf,$lines,[Text.Encoding]::Unicode)
Assert-MediaFailure { New-TestDisplayDvd 'no-cat' } '构建失败' 'require catalog'
[IO.File]::WriteAllText($catalog,'placeholder, not a driver')
$profile.Driver='32.5.4.1'
Assert-MediaFailure { New-TestDisplayDvd 'version' } '构建失败' 'reject other driver version'
$profile.Driver='32.5.3.1'
$profile.DeviceId='0FF0'
Assert-MediaFailure { New-TestDisplayDvd 'device' } '构建失败' 'reject another device'
$profile.DeviceId='0FFF'
$d=New-TestDisplayDvd 'paired-driver'
$pair=[Text.Encoding]::UTF8.GetString($d['GPU.json']) | ConvertFrom-Json
Assert-MediaTest ($d.Count -eq 2 -and $d.ContainsKey('DRV') -and $pair.Package -and $pair.Inf -ceq 'sample.inf' -and $pair.Driver -ceq $profile.Driver) 'paired DVD with test metadata'
[IO.File]::WriteAllText((Join-Path $driver 'other.inf'),'other')
Assert-MediaFailure { New-TestDisplayDvd 'two-inf' } '构建失败' 'ambiguous package rejected'
$profile['Unknown']='skip'
Assert-MediaFailure { New-TestDisplayDvd 'extra' } '构建失败' 'unknown profile fields rejected'
"PASS media ($script:checks offline checks)"
