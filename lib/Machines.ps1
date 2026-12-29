# Fixed public names, random per-run ownership. Never adopt by name.
function Assert-IsolationNames {
    if (@(Get-VM | Where-Object { $_.Name -in 'HVI-Gateway','HVI-Guest' }).Count -or
        @(Get-VMSwitch | Where-Object { $_.Name -eq 'HVI-Private' }).Count) {
        throw '名称已占用。不会接管或修改已有的同名虚拟机、交换机。'
    }
}

function Get-IsolationResource($Record,[ValidateSet('Switch','Gateway','Guest')]$Role,[switch]$AllowAbsent) {
    $field = $Role + 'Id'
    $id = $Record.$field
    $name = 'HVI-' + $Role
    if ($Role -eq 'Switch') { $name = 'HVI-Private'; $all = @(Get-VMSwitch) }
    else { $all = @(Get-VM) }
    $matchesFound = @($all | Where-Object { $_.Name -eq $name -or [string]$_.Id -eq $id })
    if (-not $matchesFound.Count -and (-not $id -or $AllowAbsent)) { return }
    if (-not $id -or $matchesFound.Count -ne 1 -or [string]$matchesFound[0].Id -ne $id -or $matchesFound[0].Name -ne $name -or
        $matchesFound[0].Notes -cne ('HVI/' + $Record.Run + '/' + $Role)) {
        throw "资源 $Role 身份缺失或发生变化。请手动复核，不会接管。"
    }
    if ($Role -eq 'Switch' -and $matchesFound[0].SwitchType -ne 'Private') { throw '交换机不是私有类型。' }
    if ($Role -ne 'Switch' -and $matchesFound[0].Generation -ne @{ Gateway=1; Guest=2 }[$Role]) { throw '虚拟机代数异常。' }
    $matchesFound[0]
}

function Get-IsolationWan($Record) {
    $wan = @(Get-IsolationUplinks | Where-Object { [string]$_.Id -eq $Record.UplinkId })
    if ($wan.Count -ne 1 -or @((Get-VMSwitch) | Where-Object { $_.Name -eq $wan[0].Name }).Count -ne 1) { throw '原上联不可用或名称不唯一。' }
    $wan[0]
}

function Assert-IsolationMembers($Record) {
    if (-not $Record.SwitchId) { return }
    foreach ($adapter in @(Get-VMNetworkAdapter -All)) {
        if ([string]$adapter.SwitchId -ne $Record.SwitchId) { continue }
        if ($adapter.IsManagementOs -or -not $adapter.VMId -or [string]$adapter.VMId -notin @($Record.GatewayId,$Record.GuestId)) {
            throw '私有交换机出现外部成员，拒绝继续。'
        }
    }
}

function Get-IsolationLinks($Record,[string]$Role) {
    if ($Role -eq 'Gateway') {
        [pscustomobject]@{ Name='HVI-WAN'; Mac=$Record.Wan; SwitchId=$Record.UplinkId }
        [pscustomobject]@{ Name='HVI-LAN'; Mac=$Record.Lan; SwitchId=$Record.SwitchId }
    } else {
        [pscustomobject]@{ Name='HVI-Client'; Mac=$Record.Client; SwitchId=$Record.SwitchId }
    }
}

function Assert-IsolationAdapter($Nic,$Link) {
    if (-not $Nic -or $Nic.Name -ne $Link.Name -or [string]$Nic.SwitchId -ne $Link.SwitchId -or
        $Nic.MacAddress -ne $Link.Mac -or $Nic.DynamicMacAddressEnabled -or $Nic.IsLegacy -or
        [string]$Nic.MacAddressSpoofing -ne 'Off') { throw '网卡连接、静态地址或防伪设置异常。' }
}

function Set-IsolationLinks($Record,$VM,[string]$Role,[bool]$Fresh) {
    $wanted = @(Get-IsolationLinks $Record $Role)
    $existing = @(Get-VMNetworkAdapter -VM $VM)
    if ($Fresh -and $existing.Count -eq 1 -and -not $existing[0].SwitchName -and $existing[0].Name -notin $wanted.Name) {
        # Only the single disconnected factory adapter of a newly created VM.
        Remove-VMNetworkAdapter -VMNetworkAdapter $existing[0] -Confirm:$false
        $existing = @()
    }
    foreach ($nic in $existing) {
        $match = @($wanted | Where-Object { $_.Name -eq $nic.Name })
        if ($match.Count -ne 1) { throw '检测到未预期的网卡。' }
        Assert-IsolationAdapter $nic $match[0]
    }
    foreach ($link in $wanted) {
        if (@($existing | Where-Object { $_.Name -eq $link.Name }).Count) { continue }
        $switch = if ($link.SwitchId -eq $Record.UplinkId) { Get-IsolationWan $Record } else { Get-IsolationResource $Record Switch }
        Add-VMNetworkAdapter -VM $VM -Name $link.Name -StaticMacAddress $link.Mac -SwitchName $switch.Name
    }
}

function Grant-IsolationDvd([string]$Path,$VM) {
    # Grant read only on the specific copy, never on a user's original ISO.
    $account = [Security.Principal.NTAccount]::new('NT VIRTUAL MACHINE',([guid]$VM.Id).ToString())
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($account,'Read','Allow')
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Set-IsolationDvd($VM,[string]$Path) {
    $dvds = @(Get-VMDvdDrive -VM $VM)
    if (@($dvds | Where-Object { $_.Path -eq $Path }).Count -eq 1) { return }
    Grant-IsolationDvd $Path $VM
    $empty = @($dvds | Where-Object { -not $_.Path })
    if ($empty.Count) { Set-VMDvdDrive -VMDvdDrive $empty[0] -Path $Path }
    else { Add-VMDvdDrive -VM $VM -Path $Path }
}

function Get-IsolationDiskId($Disk,$Record,$Paths) {
    $id = [guid]::Empty
    if (-not $Disk -or $Disk.Path -ne $Paths.Disk -or $Disk.VhdFormat -ne 'VHDX' -or
        $Disk.VhdType -ne 'Dynamic' -or $Disk.ParentPath -or $Disk.Size -ne ($Record.DiskGB * 1GB) -or
        -not [guid]::TryParse([string]$Disk.DiskIdentifier,[ref]$id) -or $id -eq [guid]::Empty) {
        throw '来宾磁盘格式、容量或身份异常。仅接受本次创建的动态 VHDX。'
    }
    $id.ToString('D')
}

function Save-IsolationStage($Record,[string]$HomeDir,[string]$Stage) {
    $previous = $Record.Stage
    $Record.Stage = $Stage
    try { Save-IsolationState $HomeDir $Record } catch { $Record.Stage = $previous; throw }
}

function Get-IsolationDisk($Record,$Paths) {
    Assert-LocalPath $Paths.Disk
    if (-not $Record.DiskId -or -not (Test-Path -LiteralPath $Paths.Disk -PathType Leaf)) {
        throw '来宾磁盘缺失或没有登记身份。不会创建替代盘。'
    }
    $vhd = Get-VHD -Path $Paths.Disk
    if ((Get-IsolationDiskId $vhd $Record $Paths) -ne $Record.DiskId) {
        throw '来宾磁盘身份不符。即使路径相同也不会使用替换盘。'
    }
    $vhd
}

function Assert-IsolationDrive($VM,$Record,$Paths,[switch]$AllowIncomplete) {
    $drives = @(Get-VMHardDiskDrive -VM $VM)
    if ($drives.Count -gt 1 -or ($drives.Count -and $drives[0].Path -ne $Paths.Disk)) {
        throw '来宾磁盘异常，存在额外磁盘或路径不符。'
    }
    if (-not $drives.Count) {
        if (-not $AllowIncomplete) { throw '来宾磁盘没有挂接。' }
        if (-not $Record.DiskId) { return }
    }
    $null = Get-IsolationDisk $Record $Paths
}

function Set-IsolationDrive($VM,$Record,$Paths,[string]$HomeDir) {
    Assert-LocalPath $Paths.Disk
    $drives = @(Get-VMHardDiskDrive -VM $VM)
    if (-not $drives.Count) {
        if (-not $Record.DiskId) {
            if (Test-Path -LiteralPath $Paths.Disk) { throw '已有未登记的虚拟磁盘。不会覆盖或挂接。' }
            $disk = New-VHD -Path $Paths.Disk -SizeBytes ($Record.DiskGB * 1GB) -Dynamic
            # Persist the identity returned by New-VHD before attachment, then re-read the file.
            $Record.DiskId = Get-IsolationDiskId $disk $Record $Paths
            try { Save-IsolationState $HomeDir $Record } catch { $Record.DiskId = ''; throw }
        }
        $vhd = Get-IsolationDisk $Record $Paths
        if ($vhd.Attached) { throw '来宾磁盘已在其他位置挂接，停止配置。' }
        Add-VMHardDiskDrive -VM $VM -Path $Paths.Disk
    }
    Assert-IsolationDrive $VM $Record $Paths
}

function Assert-IsolationComPort($VM,$Record,[switch]$Configure) {
    $pipe = Get-IsolationPipePath $Record
    $ports = @(Get-VMComPort -VM $VM -Number 1)
    if ($ports.Count -ne 1) { throw '网关 COM1 不可用。' }
    if ($Configure -and -not $ports[0].Path) {
        Set-VMComPort -VM $VM -Number 1 -Path $pipe
        $ports = @(Get-VMComPort -VM $VM -Number 1)
    }
    if ($ports.Count -ne 1 -or $ports[0].Path -ne $pipe) { throw '网关 COM1 命名管道与本次部署不符。' }
}

function Get-IsolationMachine($Record,$Paths,[string]$HomeDir,[string]$Role) {
    $vm = Get-IsolationResource $Record $Role
    $fresh = -not $vm
    $gateway = $Role -eq 'Gateway'
    $generation = if ($gateway) { 1 } else { 2 }
    $dynamic = -not $gateway -and $Record.Version -eq 3
    $memory = if ($gateway) { 1536MB } elseif ($dynamic) { $Record.StartupGB * 1GB } else { $Record.MemoryGB * 1GB }
    $count = if ($gateway) { 2 } else { $Record.Cpu }
    if (-not $vm) {
        $vm = New-VM -Name ('HVI-'+$Role) -Generation $generation -NoVHD -MemoryStartupBytes $memory -Path $Paths.Dir
        Set-VM -VM $vm -Notes ('HVI/'+$Record.Run+'/'+$Role) -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing -AutomaticStopAction ShutDown
        $field = $Role+'Id'
        $Record.$field = [string]$vm.Id
        Save-IsolationState $HomeDir $Record
        $vm = Get-IsolationResource $Record $Role
    }
    if ($vm.State -ne 'Off' -or @(Get-VMSnapshot -VM $vm).Count) { throw '配置中的虚拟机必须关机且没有检查点。' }
    Set-VMProcessor -VM $vm -Count $count
    if ($dynamic) {
        Set-VMMemory -VM $vm -DynamicMemoryEnabled $true -MinimumBytes 4GB -StartupBytes $memory -MaximumBytes ($Record.MemoryGB * 1GB) -Buffer 20
    } else {
        Set-VMMemory -VM $vm -DynamicMemoryEnabled $false -StartupBytes $memory
    }
    Set-IsolationLinks $Record $vm $Role $fresh
    if ($gateway) {
        Assert-IsolationComPort $vm $Record -Configure
        Set-IsolationDvd $vm $Paths.Gateway
        Set-VMBios -VM $vm -StartupOrder @('CD','IDE','LegacyNetworkAdapter','Floppy')
    } else {
        Set-IsolationDrive $vm $Record $Paths $HomeDir
        $disks = @(Get-VMHardDiskDrive -VM $vm)
        if (-not (Get-VMSecurity -VM $vm).TpmEnabled) {
            Set-VMKeyProtector -VM $vm -NewLocalKeyProtector
            Enable-VMTPM -VM $vm
        }
        Set-IsolationDvd $vm $Paths.Windows
        $aux = if ($Record.ImageIndex) { $Paths.Answer } else { $Paths.Tools }
        Set-IsolationDvd $vm $aux
        $setup = Get-VMDvdDrive -VM $vm | Where-Object { $_.Path -eq $Paths.Windows }
        # Boot from the disk once it is bootable. A blank disk falls through to Setup.
        Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows -BootOrder @($disks[0],$setup)
    }
    $vm
}

function Initialize-IsolationMachines($Record,$Paths,[string]$HomeDir) {
    if ($Record.Stage -ne 'Prepared') { throw '仅允许准备阶段创建资源。' }
    Test-IsolationMedia $Record $Paths
    $null = Get-IsolationWan $Record
    $gw = Get-IsolationResource $Record Gateway
    $guest = Get-IsolationResource $Record Guest
    foreach ($existing in @($gw,$guest)) {
        if ($existing -and ($existing.State -ne 'Off' -or @(Get-VMSnapshot -VM $existing).Count)) {
            throw '续跑前请先关闭本次虚拟机并检查检查点。'
        }
    }
    if ($gw -and @(Get-VMHardDiskDrive -VM $gw).Count) { throw '网关应当无硬盘。' }
    if ($guest) { Assert-IsolationDrive $guest $Record $Paths -AllowIncomplete }
    $lan = Get-IsolationResource $Record Switch
    if (-not $lan) {
        $lan = New-VMSwitch -Name HVI-Private -SwitchType Private -Notes ('HVI/'+$Record.Run+'/Switch')
        $Record.SwitchId = [string]$lan.Id
        Save-IsolationState $HomeDir $Record
    }
    Assert-IsolationMembers $Record
    $null = Get-IsolationMachine $Record $Paths $HomeDir Gateway
    $null = Get-IsolationMachine $Record $Paths $HomeDir Guest
    Assert-IsolationConfiguration $Record $Paths
    Save-IsolationStage $Record $HomeDir Wired
}

function Assert-IsolationTopology($Record,$Paths) {
    if ($Record.Stage -notin 'Wired','Ready','Installed') { throw '尚未进入可启动阶段。' }
    Test-IsolationMedia $Record $Paths
    Assert-IsolationConfiguration $Record $Paths
}

function Assert-IsolationConfiguration($Record,$Paths) {
    $null = Get-IsolationResource $Record Switch
    $null = Get-IsolationWan $Record
    Assert-IsolationMembers $Record
    foreach ($role in 'Gateway','Guest') {
        $vm = Get-IsolationResource $Record $role
        $dynamic = $role -eq 'Guest' -and $Record.Version -eq 3
        $memory = if ($role -eq 'Gateway') { 1536MB } elseif ($dynamic) { $Record.StartupGB * 1GB } else { $Record.MemoryGB * 1GB }
        $count = if ($role -eq 'Gateway') { 2 } else { $Record.Cpu }
        if ($vm.ProcessorCount -ne $count -or $vm.MemoryStartup -ne $memory -or $vm.DynamicMemoryEnabled -ne $dynamic) {
            throw "虚拟机 $role 的处理器数量或内存设置与记录不符。"
        }
        if ($dynamic -and ($vm.MemoryMinimum -ne 4GB -or $vm.MemoryMaximum -ne ($Record.MemoryGB * 1GB))) {
            throw '来宾动态内存范围与部署记录不符。'
        }
        $links = @(Get-IsolationLinks $Record $role)
        $nics = @(Get-VMNetworkAdapter -VM $vm)
        if ($nics.Count -ne $links.Count) { throw '网卡数量不符合拓扑。' }
        foreach ($link in $links) {
            $matched = @($nics | Where-Object { $_.Name -eq $link.Name })
            if ($matched.Count -ne 1) { throw '网卡角色缺失或重复。' }
            Assert-IsolationAdapter $matched[0] $link
        }
        if ($vm.AutomaticCheckpointsEnabled -or $vm.AutomaticStartAction -ne 'Nothing' -or
            $vm.AutomaticStopAction -ne 'ShutDown' -or @(Get-VMSnapshot -VM $vm).Count) {
            throw '检查点或自动启停配置已更改。'
        }
        $dvds = @(Get-VMDvdDrive -VM $vm)
        if ($role -eq 'Gateway') {
            if (@(Get-VMHardDiskDrive -VM $vm).Count) { throw '网关应当无硬盘。' }
            Assert-IsolationComPort $vm $Record
            $expected = @($Paths.Gateway)
        } else {
            Assert-IsolationDrive $vm $Record $Paths
            Assert-IsolationGpuBinding $Record $vm
            $firmware = Get-VMFirmware -VM $vm
            if (-not (Get-VMSecurity -VM $vm).TpmEnabled -or $firmware.SecureBoot -ne 'On' -or
                ($firmware.SecureBootTemplate -replace '\s','') -ne 'MicrosoftWindows') {
                throw '来宾安全启动、Windows 模板或 vTPM 异常。'
            }
            if ($Record.Stage -eq 'Finishing') {
                # A retry may have already detached one or both installer drives.
                $allowed = @($Paths.Windows,$Paths.Tools)
                if ($Record.ImageIndex) { $allowed += $Paths.Answer }
                $seen = @()
                foreach ($drive in $dvds) {
                    if ($drive.Path -notin $allowed -or $drive.Path -in $seen) { throw '收尾期间发现异常光驱介质。' }
                    $seen += $drive.Path
                }
                if ($dvds.Count -gt 2 -or ($Record.ImageIndex -and $Paths.Tools -in $seen -and $dvds.Count -gt 1)) {
                    throw '收尾期间光驱数量或组合异常。'
                }
                continue
            }
            $expected = @($Paths.Tools)
            if ($Record.Version -eq 3 -and $Record.GpuStage -eq 'Attached') { $expected += Get-IsolationGpuDisc $Record $Paths }
            if ($Record.Stage -ne 'Installed') {
                if ($Record.ImageIndex) { $expected = @($Paths.Answer) }
                $expected += $Paths.Windows
            }
        }
        if ($dvds.Count -ne $expected.Count) { throw '光驱数量异常。' }
        foreach ($file in $expected) {
            if (@($dvds | Where-Object { $_.Path -eq $file }).Count -ne 1) { throw '光驱介质异常。' }
        }
    }
}
