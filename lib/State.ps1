# Windows PowerShell 5.1. No probes on import.
function Get-IsolationPlan {
    [pscustomobject][ordered]@{
        Mode='OfflinePlan'; Version='0.3.0-preview.1'
        Changes=$false; HostChecked=$false; EgressVerified=$false
        Gateway='Gen1 / 2 vCPU / 1536 MiB / private LAN + selected uplink'
        Guest='Gen2 / Secure Boot / vTPM / one private NIC / new dynamic VHDX'
        DefaultResources='Hyper-V scheduled vCPU (2-32 auto), dynamic RAM (4 GiB minimum), 120 GiB growing VHDX'
        CPU='Shared scheduling, fixed vCPU count while running, no host pinning'
        GPU='Local model and driver matching. Optional experimental GPU-P, verification runs in guest'
        WindowsMedia='Bring a licensed x64 ISO or get one from https://www.microsoft.com/zh-cn/software-download/windows11'
        Next='一键部署.cmd or Start.cmd or Deploy.ps1 -Action Check'
    }
}

function Get-IsolationHome {
    Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'HyperV-Isolation'
}

function Assert-LocalPath([string]$Path) {
    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path.Substring(2).Contains(':') -or $Path -match '[\*\?\[\]]') {
        throw '仅支持无通配符的本地绝对路径。'
    }
    $p = [IO.Path]::GetFullPath($Path)
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($p))
    if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -ne 'NTFS') { throw '请使用本机 NTFS 固定磁盘。' }
    while ($p) {
        if ((Test-Path -LiteralPath $p) -and ((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '为保护本地数据，拒绝链接、联接或重解析路径。'
        }
        $p = [IO.Path]::GetDirectoryName($p)
    }
}

function Open-IsolationStore([string]$HomeDir) {
    Assert-LocalPath $HomeDir
    if (-not [IO.Directory]::Exists($HomeDir)) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
        [void][IO.Directory]::CreateDirectory($HomeDir,$acl)
    }
    $actual = Get-Acl -LiteralPath $HomeDir
    $trusted = @('S-1-5-18','S-1-5-32-544')
    if (-not $actual.AreAccessRulesProtected -or $actual.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) {
        throw '数据目录所有者或继承权限异常，请检查后重试。'
    }
    $rules = @($actual.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]))
    if ($rules.Count -ne 2) { throw '数据目录访问规则异常。' }
    foreach ($sid in $trusted) {
        if (@($rules | Where-Object {
            $_.IdentityReference.Value -eq $sid -and $_.AccessControlType -eq 'Allow' -and
            $_.FileSystemRights -eq 'FullControl' -and [int]$_.InheritanceFlags -eq 3 -and [int]$_.PropagationFlags -eq 0
        }).Count -ne 1) { throw '数据目录访问权限不符合要求。' }
    }
    $lockFile = Join-Path $HomeDir 'session.lock'
    Assert-LocalPath $lockFile
    [IO.File]::Open($lockFile,'OpenOrCreate','ReadWrite','None')
}

function New-IsolationIdentity([string]$UplinkId,[int]$Cpu,[int]$MemoryGB,[int]$DiskGB,[int]$ImageIndex,[string]$Subnet,[int]$StartupGB=0) {
    if (-not $StartupGB) { $StartupGB=[Math]::Min(8,$MemoryGB) }
    $id = [guid]::NewGuid().ToString('N')
    $macs = @()
    do {
        $m = '02' + [guid]::NewGuid().ToString('N').Substring(0,10).ToUpperInvariant()
        if ($m -notin $macs) { $macs += $m }
    } until ($macs.Count -eq 3)
    [pscustomobject][ordered]@{
        Version=3; Run=$id; Stage='Prepared'; UplinkId=$UplinkId; Subnet=$Subnet
        SwitchId=''; GatewayId=''; GuestId=''; GpuId=''; DiskId=''
        Wan=$macs[0]; Lan=$macs[1]; Client=$macs[2]
        GpuStage='None'; GpuKey=''; GpuDisc=''; GpuHash=''
        Cpu=$Cpu; StartupGB=$StartupGB; MemoryGB=$MemoryGB; DiskGB=$DiskGB; ImageIndex=$ImageIndex
        GatewayHash=''; WindowsHash=''; ToolsHash=''; AnswerHash=''
    }
}

function Assert-IsolationState($Record) {
    if ($Record.Version -notin 2,3 -or $Record.Run -cnotmatch '^[a-f0-9]{32}$' -or
        $Record.Stage -notin 'Prepared','Wired','Ready','Finishing','Installed','Removing' -or
        $Record.Subnet -notmatch '^10\.(?:[1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-4])\.(?:[1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-4])\.0/24$') {
        throw '状态记录格式无效。'
    }
    $ids = @($Record.SwitchId,$Record.GatewayId,$Record.GuestId,$Record.UplinkId) | Where-Object { $_ }
    foreach ($id in $ids) {
        if ([guid]::ParseExact($id,'D') -eq [guid]::Empty) { throw '资源身份无效。' }
    }
    if (-not $Record.UplinkId -or @($ids | Select-Object -Unique).Count -ne @($ids).Count) { throw '资源身份重复或缺失。' }
    if ($Record.Stage -in 'Wired','Ready','Finishing','Installed' -and @($ids).Count -ne 4) { throw '记录不完整。' }
    if ($Record.DiskId) {
        if ([guid]::ParseExact($Record.DiskId,'D') -eq [guid]::Empty -or $Record.DiskId -in $ids) { throw '磁盘身份无效。' }
    } elseif ($Record.Stage -notin 'Prepared','Removing') { throw '缺少已登记的虚拟磁盘身份。' }
    $macs = @($Record.Wan,$Record.Lan,$Record.Client)
    if (@($macs | Select-Object -Unique).Count -ne 3 -or @($macs | Where-Object { $_ -notmatch '^02[0-9A-F]{10}$' }).Count) {
        throw '虚拟网卡标识无效。'
    }
    if ($Record.Cpu -notin (2..64) -or $Record.MemoryGB -notin (4..512) -or $Record.DiskGB -notin (64..2048) -or $Record.ImageIndex -notin (0..999)) {
        throw '来宾资源参数无效。'
    }
    if ($Record.Version -eq 3) {
        if ($Record.StartupGB -notin (4..8) -or $Record.StartupGB -gt $Record.MemoryGB) { throw '动态内存启动值无效。' }
        if ($Record.GpuStage -cnotin 'None','Preparing','Attached','Detaching') { throw 'GPU 阶段无效。' }
        if ($Record.GpuStage -ceq 'None') {
            if ($Record.GpuKey -or $Record.GpuDisc -or $Record.GpuHash -or $Record.GpuId) { throw '存在未完成的 GPU 记录。' }
        } elseif ($Record.Stage -ne 'Installed' -or $Record.GpuKey -cnotmatch '\A[0-9a-f]{64}\z' -or
            $Record.GpuDisc -cnotmatch '\A[0-9a-f]{32}\z' -or $Record.GpuHash -notmatch '\A[0-9a-f]{64}\z' -or
            ($Record.GpuStage -ceq 'Attached' -and -not $Record.GpuId)) { throw 'GPU 关联信息不完整。' }
    }
    foreach ($hash in @($Record.GatewayHash,$Record.WindowsHash,$Record.ToolsHash,$Record.AnswerHash)) {
        if ($hash -notmatch '^[a-f0-9]{64}$') { throw '介质校验信息缺失。' }
    }
}

function Read-IsolationState([string]$HomeDir) {
    $file = Join-Path $HomeDir 'active.json'
    if ([IO.File]::Exists($file)) {
        Assert-LocalPath $file
        $record = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        Assert-IsolationState $record
        Assert-LocalPath (Join-Path $HomeDir $record.Run)
        return $record
    }
}

function Save-IsolationState([string]$HomeDir,$Record) {
    Assert-IsolationState $Record
    $file = Join-Path $HomeDir 'active.json'
    $tmp = Join-Path $HomeDir ([guid]::NewGuid().ToString('N') + '.tmp')
    $replace=[IO.File]::Exists($file)
    if ($replace) {
        $previous = Read-IsolationState $HomeDir
        if ($previous.Run -ne $Record.Run) { throw '检测到其他部署，停止写入。' }
    }
    try {
        [IO.File]::WriteAllText($tmp,($Record | ConvertTo-Json -Depth 4),[Text.UTF8Encoding]::new($false))
        if ($replace) {
            [IO.File]::Replace($tmp,$file,($tmp+'.bak'))
            [IO.File]::Delete($tmp+'.bak')
        } else {
            [IO.File]::Move($tmp,$file)
        }
    } finally {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
}

function Get-IsolationPaths([string]$HomeDir,$Record) {
    $dir = Join-Path $HomeDir $Record.Run
    [pscustomobject]@{
        Dir=$dir; Disk=(Join-Path $dir 'Windows.vhdx')
        Gateway=(Join-Path $dir 'Gateway.iso'); Windows=(Join-Path $dir 'Windows.iso')
        Tools=(Join-Path $dir 'Tools.iso'); Answer=(Join-Path $dir 'Setup.iso')
    }
}

function Get-IsolationGpuDisc($Record,$Paths) {
    if ($Record.Version -ne 3 -or $Record.GpuDisc -cnotmatch '\A[0-9a-f]{32}\z') { throw '没有可识别的 GPU 介质。' }
    Join-Path $Paths.Dir ('GPU-'+$Record.GpuDisc+'.iso')
}

function Test-IsolationMedia($Record,$Paths) {
    if ($Record.Version -eq 3 -and $Record.GpuStage -ne 'None') {
        if ($Record.GpuStage -ne 'Attached') { throw 'GPU 操作未完成。请先使用菜单 8 恢复。' }
        $gpuPath=Get-IsolationGpuDisc $Record $Paths
        Assert-LocalPath $gpuPath
        if (-not [IO.File]::Exists($gpuPath) -or (Get-FileHash -LiteralPath $gpuPath -Algorithm SHA256).Hash -ne $Record.GpuHash) {
            throw 'GPU 光盘缺失或校验失败，请关机后用菜单 8 恢复。'
        }
    }
    $checks = @('Gateway','Tools')
    if ($Record.Stage -ne 'Installed') {
        $checks += 'Windows'
        if ($Record.ImageIndex) { $checks += 'Answer' }
    }
    foreach ($key in $checks) {
        $path = $Paths.$key
        $field = $key + 'Hash'
        Assert-LocalPath $path
        if (-not [IO.File]::Exists($path) -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $Record.$field) {
            throw "介质 $key 缺失或校验失败，已阻止启动。"
        }
    }
}
