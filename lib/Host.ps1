# Kept separate from Plan / offline tests. Windows PowerShell 5.1 only.
function Get-IsolationHost {
    if ($PSVersionTable.PSEdition -ne 'Desktop' -or -not [Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
        throw '请在 x64 Windows PowerShell 5.1 中执行。'
    }
    $user = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '该操作需要管理员权限。' }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    if ($os.ProductType -ne 1 -or [int]$os.BuildNumber -lt 22000) { throw '此预览版面向 Windows 11 x64 客户端。' }
    $feature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All
    if (-not $feature -or $feature.State -notin 'Disabled','Enabled','EnablePending','DisabledWithPayloadRemoved') {
        throw '请确认系统版本支持完整的 Hyper-V 功能，并先完成挂起的系统更新。'
    }
    $machine = Get-CimInstance -ClassName Win32_ComputerSystem
    $hardware = [bool]$machine.HypervisorPresent
    if (-not $hardware) {
        $processors = @(Get-CimInstance -ClassName Win32_Processor)
        $hardware = $processors.Count -gt 0 -and @($processors | Where-Object {
            -not $_.VirtualizationFirmwareEnabled -or -not $_.SecondLevelAddressTranslationExtensions -or -not $_.VMMonitorModeExtensions
        }).Count -eq 0
    }
    $vmms = if ($feature.State -eq 'Enabled') { Get-Service -Name vmms -ErrorAction SilentlyContinue }
    $available = $feature.State -eq 'Enabled' -and $machine.HypervisorPresent -and $vmms -and $vmms.Status -eq 'Running'
    if ($available) {
        Import-Module Hyper-V -ErrorAction Stop
        $null = Get-VMHost -ErrorAction Stop
    }
    $free = [math]::Floor([double]$os.FreePhysicalMemory / 1MB)
    $space = [math]::Floor([IO.DriveInfo]::new([IO.Path]::GetPathRoot((Get-IsolationHome))).AvailableFreeSpace/1GB)
    [pscustomobject]@{
        Feature=[string]$feature.State; Hardware=$hardware; Ready=[bool]$available
        Threads=[int]$machine.NumberOfLogicalProcessors
        TotalGiB=[int][math]::Round([double]$machine.TotalPhysicalMemory / 1GB)
        FreeGiB=$free; SystemDataFreeGiB=$space
        MeetsMinimumBeforeISO=($machine.NumberOfLogicalProcessors -ge 2 -and $free -ge 8 -and $space -ge (68+[Math]::Min(8.0,$free-4)))
        EgressVerified=$false
    }
}

function Enable-IsolationFeature($Info) {
    if (-not $Info.Hardware) { throw '请先核对处理器支持、固件虚拟化与 SLAT。' }
    if ($Info.Ready) { return 'Hyper-V 已可用。' }
    if ($Info.Feature -eq 'Enabled') { throw 'Hyper-V 功能已启用但不可用。若刚启用，请先重启。否则检查虚拟化、引导配置和 VMMS 服务。' }
    if ($Info.Feature -eq 'DisabledWithPayloadRemoved') { throw '系统已移除 Hyper-V 组件源。请由管理员使用匹配的 Windows 组件源恢复后再运行。' }
    if ($Info.Feature -eq 'Disabled') {
        $null = Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart -LimitAccess
    }
    '请保存工作、手动重启后重新运行。若仍未就绪，请检查系统组件、固件和 VMMS。'
}

function Get-IsolationUplinks {
    @(Get-VMSwitch | Where-Object {
        $_.SwitchType -eq 'External' -or
        ($_.SwitchType -eq 'Internal' -and $_.Name -in 'Default Switch','默认交换机')
    })
}

function Select-IsolationUplink([string]$UplinkName,[switch]$Automatic) {
    $options = @(Get-IsolationUplinks)
    if (-not $options.Count) { throw '未发现可选的默认交换机或外部交换机。不会创建外部网络。' }
    if ($UplinkName) {
        $matched = @($options | Where-Object { $_.Name -eq $UplinkName })
        if ($matched.Count -ne 1) { throw '上联名称无效或不唯一。' }
        return $matched[0]
    }
    if ($Automatic) {
        $default = @($options | Where-Object { $_.SwitchType -eq 'Internal' })
        if ($default.Count -eq 1) {
            Write-Host '上联使用已有默认交换机。'
            return $default[0]
        }
    }
    for ($i = 0; $i -lt $options.Count; $i++) {
        Write-Host ('[{0}] {1} ({2})' -f ($i+1),$options[$i].Name,$options[$i].SwitchType)
    }
    $choice = Read-Host '仅供网关使用。请选择一条有 DHCP 的上联，输入编号'
    if ($choice -notmatch '^[1-9][0-9]{0,3}$' -or [int]$choice -gt $options.Count) { throw '未选择上联。' }
    $options[([int]$choice-1)]
}

function Test-IsolationOverlap([string]$Subnet,[string[]]$Prefixes) {
    $net = [Net.IPAddress]::Parse($Subnet.Split('/')[0]).GetAddressBytes()
    foreach ($prefix in $Prefixes) {
        $ip,$bits = $prefix.Split('/')
        if ([int]$bits -eq 0) { continue }
        $bytes = [Net.IPAddress]::Parse($ip).GetAddressBytes()
        $same = $true
        for ($i=0; $i -lt [math]::Min(24,[int]$bits); $i++) {
            $b = [int][math]::Floor($i/8)
            if (($net[$b] -bxor $bytes[$b]) -band (128 -shr ($i%8))) { $same=$false; break }
        }
        if ($same) { return $true }
    }
    $false
}

function Select-IsolationSubnet {
    $routes = @(Get-NetRoute -AddressFamily IPv4 | Select-Object -ExpandProperty DestinationPrefix)
    for ($i=0; $i -lt 64; $i++) {
        $lan = '10.{0}.{1}.0/24' -f (Get-Random -Minimum 1 -Maximum 255),(Get-Random -Minimum 1 -Maximum 255)
        if (-not (Test-IsolationOverlap $lan $routes)) { return $lan }
    }
    throw '找不到无路由冲突的私网段。请检查 VPN 和宿主机路由，本工具不会更改它们。'
}

# Counts bound concurrency. Hyper-V schedules runnable work on shared processors.
# A vCPU count is not a dedicated reservation or a live hot-add policy.
function Get-IsolationSizing {
    param([int]$Threads,[int]$FreeGiB,[long]$FreeBytes,[long]$IsoBytes,[int]$TotalGiB,
          [int]$Cpu=0,[int]$MemoryGB=0,[int]$DiskGB=120)
    if ($Threads -lt 2 -or $FreeGiB -lt 8 -or $TotalGiB -lt $FreeGiB) {
        throw '请确认至少有 2 个逻辑处理器、8 GiB 当前可用内存，并能读取物理内存容量。'
    }
    if (-not $Cpu) { $Cpu=[int][math]::Max(2.0,[math]::Min(32.0,2*[math]::Floor($Threads*3.0/8.0))) }
    if ($Cpu -lt 2 -or $Cpu -gt $Threads -or $Cpu -gt 64) { throw '虚拟处理器数量超出范围。' }
    $ceiling=[math]::Max(4,($TotalGiB-6))
    if (-not $MemoryGB) {
        $MemoryGB=[int][math]::Min([double][math]::Min(64,$ceiling),[math]::Floor($TotalGiB*0.75))
    }
    if ($MemoryGB -lt 4 -or $MemoryGB -gt 512 -or $MemoryGB -gt $ceiling) {
        throw '动态内存上限过大，应给宿主机和网关留出内存。'
    }
    if ($DiskGB -lt 64 -or $DiskGB -gt 2048) { throw '请指定 64 至 2048 GiB 的虚拟磁盘上限。' }
    $startup=[math]::Min([math]::Min(8,($FreeGiB-4)),$MemoryGB)
    if ($FreeBytes -lt ($IsoBytes+(64+$startup+4)*1GB)) {
        throw '数据盘空间不足。请为 Windows、启动内存、构建周转和 ISO 副本留出空间。'
    }
    [pscustomobject]@{
        Cpu=$Cpu; StartupGB=$startup; MemoryGB=$MemoryGB; DiskGB=$DiskGB
        FullGrowthFits=($FreeBytes -ge ($IsoBytes+($DiskGB+$MemoryGB+4)*1GB))
    }
}

function Select-IsolationEdition($Editions) {
    foreach ($item in $Editions) { Write-Host ('[{0}] {1}  {2}' -f $item.Index,$item.Name,$item.Version) }
    $inputIndex = Read-Host '输入有授权的版本编号，同意在全新来宾虚拟盘上自动分区。回车进入 Windows 安装界面手动选择'
    if (-not $inputIndex) { return 0 }
    if ($inputIndex -notmatch '^[1-9][0-9]{0,2}$' -or [int]$inputIndex -notin @($Editions.Index)) { throw '未找到该版本编号。' }
    [int]$inputIndex
}

function Test-IsolationCommands {
    foreach ($command in 'Get-DiskImage','Mount-DiskImage','Dismount-DiskImage','Get-Volume','Get-WindowsImage',
        'New-VM','New-VMSwitch','Get-VHD','New-VHD','Set-VMComPort','Get-VMComPort','Get-VMSecurity',
        'Enable-VMTPM','Set-VMKeyProtector','Set-VMFirmware','Set-VMBios','Get-NetRoute') {
        if (-not (Get-Command -Name $command -CommandType Cmdlet,Function -ErrorAction SilentlyContinue)) {
            throw "缺少所需的 Windows 管理命令 $command。请检查 Hyper-V 管理工具及系统组件。"
        }
    }
}

function Get-IsolationIsoSource([string]$Path) {
    Assert-LocalPath $Path
    $media=[IO.FileInfo]::new($Path)
    if (-not $media.Exists -or $media.Extension -ine '.iso' -or $media.Length -lt 1GB) {
        throw '需要用户自备的本地 Windows 11 安装 ISO。'
    }
    $media
}

function Get-IsolationSpace([string]$HomeDir) {
    [IO.DriveInfo]::new([IO.Path]::GetPathRoot($HomeDir)).AvailableFreeSpace
}

function New-IsolationRun {
    param($Info,[string]$SourceRoot,[string]$HomeDir,[string]$WindowsIso,[string]$UplinkName,
          [int]$Cpu,[int]$MemoryGB,[int]$DiskGB,[int]$ImageIndex,[switch]$Download,[switch]$Automatic,[string]$IsoSha256)
    $script:HviPhase = 'Preflight'
    Assert-IsolationNames
    Test-IsolationCommands
    $WindowsIso=Resolve-IsolationWindowsIso $SourceRoot $WindowsIso -Automatic:$Automatic
    $media=Get-IsolationIsoSource $WindowsIso
    $size=Get-IsolationSizing $Info.Threads $Info.FreeGiB (Get-IsolationSpace $HomeDir) $media.Length $Info.TotalGiB $Cpu $MemoryGB $DiskGB
    Write-Host ("来宾并发 {0} vCPU，共享处理时间。动态内存最低 4 GiB，启动 {1} GiB，上限 {2} GiB。动态盘上限 {3} GiB。" -f $size.Cpu,$size.StartupGB,$size.MemoryGB,$size.DiskGB)
    if (-not $size.FullGrowthFits) {
        Write-Warning '当前可完成基础安装，但剩余空间不足以让虚拟盘和内存都长到上限。请监测宿主机剩余空间，写入大量数据前先腾出空间。'
    }
    $uplink = Select-IsolationUplink $UplinkName -Automatic:$Automatic
    $record = New-IsolationIdentity ([string]$uplink.Id) $size.Cpu $size.MemoryGB $size.DiskGB $ImageIndex (Select-IsolationSubnet) $size.StartupGB
    $paths = Get-IsolationPaths $HomeDir $record
    $cache = Join-Path $HomeDir 'cache'
    $script:HviPhase = 'Dependencies'
    Write-Host '正在校验依赖。下载仅在明确允许时进行。'
    Get-IsolationDependencies -SourceRoot $SourceRoot -Cache $cache -AllowDownload:$Download
    $pending = Join-Path $HomeDir 'pending.txt'
    Assert-LocalPath $pending
    if (Test-Path -LiteralPath $pending) { throw '有中断的介质准备记录 pending.txt。请按手册复核受限目录后再试。' }
    $null = New-Item -ItemType Directory -Path $paths.Dir -ErrorAction Stop
    [IO.File]::WriteAllText($pending,$record.Run,[Text.Encoding]::ASCII)
    try {
        $script:HviPhase = 'WindowsMedia'
        Write-Host '正在复制和校验 Windows ISO，随后只读检查副本中的安装版本。大镜像需要几分钟。'
        [IO.File]::Copy($media.FullName,$paths.Windows,$false)
        $record.WindowsHash = (Get-FileHash -LiteralPath $paths.Windows -Algorithm SHA256).Hash
        if ($record.WindowsHash -ne (Get-FileHash -LiteralPath $media.FullName -Algorithm SHA256).Hash) { throw 'Windows 介质复制校验失败。' }
        if ($IsoSha256 -and $record.WindowsHash -ine $IsoSha256) { throw 'ISO 摘要与指定的 SHA-256 不符。请从微软重新下载并核对。' }
        Write-Host ('Windows ISO SHA-256  '+$record.WindowsHash)
        $editions = @(Get-IsolationWindowsMedia -Path $paths.Windows -ImageIndex $ImageIndex -Work $HomeDir)
        if (-not $editions.Count) { throw '未找到可用版本。' }
        if ($Automatic -and -not $ImageIndex) { $ImageIndex = Select-IsolationEdition $editions; $record.ImageIndex = $ImageIndex }
        $script:HviPhase = 'ToolsMedia'
        $build = @{ SourceRoot=$SourceRoot; Cache=$cache; Work=$paths.Dir }
        $record.ToolsHash = New-IsolationToolsImage @build -OutFile $paths.Tools
        $record.AnswerHash = $record.ToolsHash
        if ($ImageIndex -gt 0) {
            $record.AnswerHash = New-IsolationToolsImage @build -OutFile $paths.Answer -ImageIndex $ImageIndex
        }
        $script:HviPhase = 'GatewayMedia'
        Write-Host '网关 ISO 将含节点明文。仅在本机输入，不要发给 Agent，不要分享数据目录。'
        $secret = Read-Host '粘贴本人获授权使用的 VLESS REALITY Vision 链接' -AsSecureString
        try {
            $record.GatewayHash = New-IsolationImage @build -OutFile $paths.Gateway -NodeUri $secret -Wan $record.Wan -Lan $record.Lan -Client $record.Client -Subnet $record.Subnet
        } finally { if ($secret) { $secret.Dispose() } }
        Save-IsolationState $HomeDir $record
        [IO.File]::Delete($pending)
    } catch {
        # Only this run's freshly created files, and only before publishing its state.
        if (-not [IO.File]::Exists((Join-Path $HomeDir 'active.json'))) {
            foreach ($file in @($paths.Tools,$paths.Answer,$paths.Gateway,$paths.Windows)) {
                if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
            }
            if (-not [IO.Directory]::GetFileSystemEntries($paths.Dir).Length) {
                [IO.Directory]::Delete($paths.Dir,$false)
                [IO.File]::Delete($pending)
            }
        }
        throw
    }
    $record
}
