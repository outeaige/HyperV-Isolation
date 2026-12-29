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

function Set-IsolationGpu($Record,$Paths,[string]$HomeDir,[bool]$Enable) {
    if ($Record.Stage -ne 'Installed') { throw '请先完成安装并执行 Finish。' }
    $vm = Get-IsolationResource $Record Guest
    if ($vm.State -ne 'Off') { throw 'GPU-P 操作前来宾必须关机。' }
    $attached = @(Get-VMGpuPartitionAdapter -VM $vm)
    if ($attached.Count -gt 1 -or ($attached.Count -eq 1 -and
        (-not $Record.GpuId -or [string]$attached[0].Id -ne $Record.GpuId))) {
        throw '检测到非本工具记录的分区适配器。'
    }
    if ($Enable) {
        Assert-IsolationTopology $Record $Paths
        if ($attached.Count) { return }
        if ($Record.GpuId) { throw '适配器身份记录不一致。' }
        $gpus = @(Get-VMHostPartitionableGpu)
        if ($gpus.Count -ne 1 -or -not $gpus[0].Name) { throw '需要恰好一块可分区的 GPU。不会自动挑选或修改驱动。' }
        Add-VMGpuPartitionAdapter -VM $vm -InstancePath $gpus[0].Name
        $attached = @(Get-VMGpuPartitionAdapter -VM $vm)
        if ($attached.Count -ne 1 -or -not $attached[0].Id) { throw '无法确认 GPU-P 接入状态，请人工检查。' }
        $Record.GpuId = [string]$attached[0].Id
        Write-Host '已接入默认分区适配器。需在来宾单独验证驱动与实际计算任务。'
    } else {
        if ($attached.Count) { Remove-VMGpuPartitionAdapter -VMGpuPartitionAdapter $attached[0] -Confirm:$false }
        $Record.GpuId = ''
    }
    Save-IsolationState $HomeDir $Record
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
    if ($Record.GpuId) { throw '请先执行 GpuOff。' }
    if ($guest -and @(Get-VMGpuPartitionAdapter -VM $guest).Count) { throw '来宾有未登记的 GPU 分区适配器，需手动复核。' }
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
        WindowsInstallVerified=$false; EgressVerified=$false; GpuWorkloadVerified=$false
    }
}
