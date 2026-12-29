function Start-IsolationPair($Record,$Paths,[string]$HomeDir) {
    Assert-IsolationTopology $Record $Paths
    $gateway = Get-IsolationResource $Record Gateway
    $guest = Get-IsolationResource $Record Guest
    if ($guest.State -notin 'Off','Running' -or $gateway.State -notin 'Off','Running') { throw '请先处理保存、暂停或过渡中的虚拟机。' }
    if ($gateway.State -eq 'Off') { $null = Start-VM -VM $gateway }
    if ((Get-IsolationResource $Record Gateway).State -ne 'Running') { throw '网关未进入运行状态，停止启动来宾。' }
    Wait-IsolationGateway $Record
    # The guest, disk and switch may have changed while the gateway booted.
    Assert-IsolationConfiguration $Record $Paths
    if ((Get-IsolationResource $Record Gateway).State -ne 'Running') { throw '网关已停止，取消启动来宾。' }
    $guest = Get-IsolationResource $Record Guest
    if ($guest.State -notin 'Off','Running') { throw '来宾状态已变化，取消启动。' }
    if ($guest.State -eq 'Off') { $null = Start-VM -VM $guest }
    if ((Get-IsolationResource $Record Guest).State -ne 'Running') { throw '来宾未进入运行状态。' }
    if ((Get-IsolationResource $Record Gateway).State -ne 'Running') { throw '来宾启动期间网关已停止，请检查。' }
    if ($Record.Stage -eq 'Wired') { Save-IsolationStage $Record $HomeDir Ready }
    Write-Host '已收到网关就绪信号，两台虚拟机均已运行。尚未验证 Windows 安装、实际出口或断链保护。'
    if ($Record.Stage -eq 'Ready') {
        Write-Host '请打开 HVI-Guest 控制台，按安装介质提示操作。安装完成后正常关机，再执行 Finish。'
    }
}

function Stop-IsolationPair($Record) {
    $guest = Get-IsolationResource $Record Guest
    $gateway = Get-IsolationResource $Record Gateway
    if ($guest -and $guest.State -ne 'Off') {
        if ($guest.State -ne 'Running') { throw '请在管理器中检查来宾状态。' }
        # Deliberately no -TurnOff or -Force on a Windows guest.
        Stop-VM -VM $guest -Confirm:$false
        if ((Get-IsolationResource $Record Guest).State -ne 'Off') { throw '请先在 Windows 来宾内正常关机。' }
    }
    $gateway = Get-IsolationResource $Record Gateway
    if ($gateway -and $gateway.State -ne 'Off') {
        if ($gateway.State -ne 'Running' -or @(Get-VMHardDiskDrive -VM $gateway).Count -or @(Get-VMSnapshot -VM $gateway).Count) {
            throw '请检查网关状态、硬盘和检查点。'
        }
        Stop-VM -VM $gateway -TurnOff -Confirm:$false
        if ((Get-IsolationResource $Record Gateway).State -ne 'Off') { throw '网关仍未关闭，请检查。' }
    }
}

function Complete-IsolationSetup($Record,$Paths,[string]$HomeDir) {
    if ($Record.Stage -eq 'Installed') { Assert-IsolationTopology $Record $Paths; return }
    if ($Record.Stage -notin 'Ready','Finishing') { throw '请先完成 Windows 安装。' }
    $vm = Get-IsolationResource $Record Guest
    if ($vm.State -ne 'Off') { throw '请先让 Windows 来宾正常关机。' }
    Test-IsolationMedia $Record $Paths
    Assert-IsolationConfiguration $Record $Paths
    # Reject an obviously empty install without mounting the private disk on the host.
    # Only the operator can attest that Windows actually completed installation.
    if ((Get-IsolationDisk $Record $Paths).FileSize -lt 1GB) {
        throw '动态磁盘实际文件不足 1 GiB，可能尚未安装 Windows。请保留安装介质并检查来宾。'
    }
    if ($Record.Stage -eq 'Ready') { Save-IsolationStage $Record $HomeDir Finishing }
    $vm = Get-IsolationResource $Record Guest
    if ($vm.State -ne 'Off') { throw '来宾状态已变化，请正常关机后再收尾。' }
    Assert-IsolationDrive $vm $Record $Paths
    $disk = @(Get-VMHardDiskDrive -VM $vm)
    if ($disk.Count -ne 1 -or $disk[0].Path -ne $Paths.Disk) { throw '来宾硬盘不符。' }
    foreach ($drive in @(Get-VMDvdDrive -VM $vm)) {
        if ($drive.Path -in @($Paths.Windows,$Paths.Answer)) { Remove-VMDvdDrive -VMDvdDrive $drive -Confirm:$false }
        elseif ($drive.Path -ne $Paths.Tools) { throw '工具光盘不符。' }
    }
    Set-IsolationDvd $vm $Paths.Tools
    Set-VMFirmware -VM $vm -BootOrder @($disk[0])
    $Record.Stage='Installed'
    try {
        Assert-IsolationTopology $Record $Paths
        Save-IsolationState $HomeDir $Record
    } catch {
        $Record.Stage='Finishing'
        throw
    }
    Write-Host '已按用户确认卸下安装介质。请执行 Start，进入来宾完成三阶段网络验收。'
}

function Set-IsolationGpu {
    param($Record,$Paths,[string]$HomeDir,[bool]$Enable,[string]$SourceRoot,
          [int]$GpuIndex=0,[string]$SelectedKey,[switch]$BundleLocalDriver)
    if ($Record.Stage -ne 'Installed') { throw '请先完成安装并执行 Finish。' }
    $vm = Get-IsolationResource $Record Guest
    if ($vm.State -ne 'Off') { throw 'GPU-P 操作前请让来宾正常关机。' }
    $attached = @(Get-IsolationGpuAdapters $vm $true)
    if ($attached.Count -gt 1 -or ($attached.Count -eq 1 -and
        (-not $Record.GpuId -or [string]$attached[0].Id -ne $Record.GpuId))) {
        throw '检测到非本工具记录的分区适配器，保留原状。'
    }
    if ($Enable) {
        if ($Record.Version -ne 3) { throw '旧版记录仅保留原设置，不自动迁移 GPU。' }
        Assert-IsolationTopology $Record $Paths
        if ($attached.Count) {
            if ($SelectedKey -or $GpuIndex -or $BundleLocalDriver) { throw '如需重新选卡或更换光盘，请先通过菜单 8 撤回旧配对。' }
            return
        }
        if ($Record.GpuStage -ne 'None' -or $Record.GpuId) { throw '请先完成上次显卡撤回。' }
        if (-not $SelectedKey) { $SelectedKey=(Select-IsolationGpu @(Get-IsolationGpuInventory) $GpuIndex).Key }
        $card=Find-IsolationGpu $SelectedKey
        $disc=New-IsolationGpuMedia $SourceRoot $HomeDir $Paths $card -BundleLocalDriver:$BundleLocalDriver
        # A long export may outlive the selection. Recheck the machine and exact device.
        Assert-IsolationTopology $Record $Paths
        $vm=Get-IsolationResource $Record Guest
        if ($vm.State -ne 'Off') { throw '来宾不再处于关机状态。' }
        $card=Find-IsolationGpu $SelectedKey
        $Record.GpuDisc=$disc.Id
        $Record.GpuHash=$disc.Hash
        $Record.GpuKey=$SelectedKey
        $Record.GpuStage='Preparing'
        Save-IsolationState $HomeDir $Record
        Set-IsolationDvd $vm (Get-IsolationGpuDisc $Record $Paths)
        $new=@(Add-VMGpuPartitionAdapter -VM $vm -InstancePath $card.Instance -Passthru -ErrorAction Stop)
        $check=@(Get-IsolationGpuAdapters $vm $true)
        if ($new.Count -ne 1 -or -not $new[0].Id -or $check.Count -ne 1 -or
            [string]$new[0].Id -ne [string]$check[0].Id -or [string]$check[0].InstancePath -ne $card.Instance) {
            throw '无法核对新适配器的身份，已停止。请保留现场，不要接管未登记的设备。'
        }
        $Record.GpuId=[string]$new[0].Id
        try { Save-IsolationState $HomeDir $Record }
        catch {
            # Compensate only for the exact adapter returned to this invocation.
            $current=Get-IsolationResource $Record Guest
            $again=@(Get-IsolationGpuAdapters $current $true)
            if ($current.State -eq 'Off' -and $again.Count -eq 1 -and
                [string]$again[0].Id -eq $Record.GpuId -and $again[0].InstancePath -eq $card.Instance) {
                Remove-VMGpuPartitionAdapter -VMGpuPartitionAdapter $again[0] -Confirm:$false
            }
            throw 'GPU 身份写入失败，来宾仍未启动。请用菜单 8 核对和恢复。'
        }
        $Record.GpuStage='Attached'
        Assert-IsolationTopology $Record $Paths
        Save-IsolationState $HomeDir $Record
        Write-Host ('已连接 '+$card.Model+'。启动后在来宾 HVI_TOOLS 光盘中运行 Compute.cmd 做实际计算验证。')
        return
    }

    if ($Record.Version -eq 3) {
        if ($Record.GpuStage -eq 'None') { return }
        $discPath=Get-IsolationGpuDisc $Record $Paths
        $drives=@(Get-VMDvdDrive -VM $vm | Where-Object { $_.Path -eq $discPath })
        if ($drives.Count -gt 1) { throw '存在重复的 GPU 光盘，已停止。' }
        $Record.GpuStage='Detaching'
        Save-IsolationState $HomeDir $Record
    }
    if ($attached.Count) {
        Remove-VMGpuPartitionAdapter -VMGpuPartitionAdapter $attached[0] -Confirm:$false
        if (@(Get-IsolationGpuAdapters $vm $true).Count) { throw 'GPU 分区仍在，请核对后重试。' }
    }
    if ($Record.Version -eq 3) {
        if ($drives.Count) {
            Remove-VMDvdDrive -VMDvdDrive $drives[0] -Confirm:$false
            if (@(Get-VMDvdDrive -VM $vm | Where-Object { $_.Path -eq $discPath }).Count) { throw 'GPU 光盘仍在，请核对后重试。' }
        }
        $Record.GpuStage='None'
        $Record.GpuKey=$Record.GpuHash=$Record.GpuDisc=''
    }
    $Record.GpuId=''
    Save-IsolationState $HomeDir $Record
    Write-Host '已撤回本次 GPU 连接。来宾里已安装的驱动和本机私有文件均保留。'
}

function Remove-IsolationRun($Record,$Paths,[string]$HomeDir) {
    $retry = $Record.Stage -eq 'Removing'
    $guest = Get-IsolationResource $Record Guest -AllowAbsent:$retry
    $gateway = Get-IsolationResource $Record Gateway -AllowAbsent:$retry
    $lan = Get-IsolationResource $Record Switch -AllowAbsent:$retry
    foreach ($vm in @($guest,$gateway)) {
        if ($vm -and ($vm.State -ne 'Off' -or @(Get-VMSnapshot -VM $vm).Count)) { throw '请先正常关机，确认不含任何检查点。' }
    }
    if ($lan) { Assert-IsolationMembers $Record }
    if ($Record.GpuId -or ($Record.Version -eq 3 -and $Record.GpuStage -ne 'None')) { throw '请先执行 GpuOff。' }
    if ($guest -and @(Get-IsolationGpuAdapters $guest).Count) { throw '来宾有未登记的 GPU 分区适配器，需手动复核。' }
    if ($gateway -and @(Get-VMHardDiskDrive -VM $gateway).Count) { throw '网关有额外磁盘。' }
    $early = $Record.Stage -eq 'Prepared' -or ($retry -and -not $Record.DiskId)
    if ($guest) {
        Assert-IsolationDrive $guest $Record $Paths -AllowIncomplete:$early
    } elseif ($Record.DiskId) {
        $null = Get-IsolationDisk $Record $Paths
    }
    Save-IsolationStage $Record $HomeDir Removing
    foreach ($role in 'Guest','Gateway') {
        $vm = Get-IsolationResource $Record $role -AllowAbsent:$retry
        if (-not $vm) { continue }
        if ($vm.State -ne 'Off' -or @(Get-VMSnapshot -VM $vm).Count) { throw '注销时状态或检查点已改变。' }
        if ($role -eq 'Guest') {
            Assert-IsolationDrive $vm $Record $Paths -AllowIncomplete:$early
        } elseif (@(Get-VMHardDiskDrive -VM $vm).Count) { throw '网关有额外磁盘。' }
        Remove-VM -VM $vm -Force -Confirm:$false
    }
    if ($lan) {
        $lan = Get-IsolationResource $Record Switch
        Assert-IsolationMembers $Record
        if (@(Get-VMNetworkAdapter -All | Where-Object { [string]$_.SwitchId -eq $Record.SwitchId }).Count) {
            throw '交换机仍有成员，已保留。'
        }
        Remove-VMSwitch -VMSwitch $lan -Confirm:$false
    }
    [IO.File]::Move((Join-Path $HomeDir 'active.json'),(Join-Path $Paths.Dir 'retired.json'))
    Write-Host '已注销本次资源。VHDX、含节点的 ISO、依赖和 Hyper-V 功能均保留。请按文档处置私人数据。'
}

function Get-IsolationStatus($Record,$Paths) {
    if (-not $Record) { return [pscustomobject]@{ Stage='None'; EgressVerified=$false } }
    $checked = $false
    if ($Record.Stage -in 'Wired','Ready','Installed') {
        Assert-IsolationTopology $Record $Paths
        $checked = $true
    }
    $gateway = Get-IsolationResource $Record Gateway -AllowAbsent:($Record.Stage -eq 'Removing')
    $guest = Get-IsolationResource $Record Guest -AllowAbsent:($Record.Stage -eq 'Removing')
    [pscustomobject][ordered]@{
        Stage=$Record.Stage; Gateway=if ($gateway) { [string]$gateway.State } else { 'Absent' }
        Guest=if ($guest) { [string]$guest.State } else { 'Absent' }
        TopologyAndMediaChecked=$checked; GpuRecorded=[bool]$Record.GpuId
        VcpuCount=$Record.Cpu; DynamicMemory=($Record.Version -eq 3)
        StartupGiB=if ($Record.Version -eq 3) { $Record.StartupGB } else { $Record.MemoryGB }
        MemoryLimitGiB=$Record.MemoryGB; DiskLimitGiB=$Record.DiskGB
        CpuUsagePercent=if ($guest -and $guest.State -eq 'Running') { $guest.CPUUsage } else { $null }
        AssignedMiB=if ($guest -and $guest.State -eq 'Running') { [math]::Round($guest.MemoryAssigned/1MB) } else { $null }
        DemandMiB=if ($guest -and $guest.State -eq 'Running') { [math]::Round($guest.MemoryDemand/1MB) } else { $null }
        DiskFileGiB=if ($checked) { [math]::Round((Get-IsolationDisk $Record $Paths).FileSize/1GB,2) } else { $null }
        GpuStage=if ($Record.Version -eq 3) { $Record.GpuStage } else { 'Legacy' }
        WindowsInstallVerified=$false; EgressVerified=$false; GpuWorkloadVerified=$false
    }
}
