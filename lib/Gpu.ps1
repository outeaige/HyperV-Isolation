# Match by the complete PCI device instance, never by a product name or a partial VEN/DEV match.
# No device access on import. Native calls are isolated in Get-IsolationGpuInventory.
function Get-IsolationGpuKey([string]$Instance,[string]$Driver) {
    $hash=[Security.Cryptography.SHA256]::Create()
    try {
        $raw=[Text.Encoding]::UTF8.GetBytes($Instance.ToUpperInvariant()+'|'+$Driver)
        ([BitConverter]::ToString($hash.ComputeHash($raw)) -replace '-','').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function ConvertTo-IsolationPci([string]$Name) {
    $path=$Name.Replace('#','\')
    if ($path.StartsWith('\\?\')) { $path=$path.Substring(4) }
    if ($path -match '\A(PCI\\VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4}(?:&[A-Z0-9_]+)*\\[A-Z0-9_&.-]+)(?:\\\{[A-F0-9-]{36}\}(?:\\GPUPARAV)?)?\z') {
        return $Matches[1].ToUpperInvariant()
    }
    ''
}

function Resolve-IsolationGpuInventory {
    param([object[]]$Cards,[object[]]$Partitions,[object[]]$Drivers,[bool]$Ready)
    $vendors=@{'10DE'='NVIDIA';'1002'='AMD';'8086'='Intel'}
    $slot=0
    foreach ($card in @($Cards | Sort-Object PNPDeviceID)) {
        $pci=ConvertTo-IsolationPci $card.PNPDeviceID
        if (-not $pci -or $pci -notmatch '^PCI\\VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})') { continue }
        $ven=$Matches[1]; $dev=$Matches[2]
        $model=([string]$card.Name -replace '[\p{Cc}\p{Cf}]','').Trim()
        if (-not $model -or $model.Length -gt 128) { $model='Display adapter' }
        $vendor=$vendors[$ven]
        $ver=[string]$card.DriverVersion
        $gpu=@($Partitions | Where-Object { (ConvertTo-IsolationPci $_.Name) -eq $pci })
        $signed=@($Drivers | Where-Object {
            $_.DeviceID -eq $pci -and $_.IsSigned -eq $true -and [string]$_.DriverVersion -eq $ver -and $_.DeviceClass -eq 'DISPLAY'
        })
        $instance=''; $key=''; $inf=''; $number=0; $position=''
        # Disambiguate same-model cards without printing an instance ID or a serial number.
        if ($signed.Count -eq 1 -and $signed[0].PSObject.Properties['Location']) {
            $location=[string]$signed[0].Location
            $fields=[regex]::Matches($location,'[0-9]+')
            if ($location -match 'PCI' -and $fields.Count -eq 3 -and $location.Length -lt 96 -and
                $fields[0].Length -le 3 -and [int]$fields[0].Value -le 255 -and
                $fields[1].Length -le 2 -and [int]$fields[1].Value -le 31 -and
                $fields[2].Length -eq 1 -and [int]$fields[2].Value -le 7) {
                $position='PCI '+$fields[0].Value+'/'+$fields[1].Value+'/'+$fields[2].Value
            }
        }
        $reason=if (-not $vendor) { '暂不支持该厂商' }
        elseif (-not $Ready) { '请先启用 Hyper-V 并检查管理工具' }
        elseif ($null -eq $card.ConfigManagerErrorCode -or $card.ConfigManagerErrorCode -ne 0) { '请检查设备管理器中的设备状态' }
        elseif ($gpu.Count -ne 1) { '未找到唯一匹配的可分区设备' }
        elseif ($ver -notmatch '\A[0-9]{1,6}(?:\.[0-9]{1,6}){1,4}\z' -or $signed.Count -ne 1) { '未确认唯一的同版本签名显示驱动' }
        elseif (@($Cards | Where-Object { (ConvertTo-IsolationPci $_.PNPDeviceID) -eq $pci }).Count -ne 1) { '设备实例不唯一' }
        else {
            $instance=[string]$gpu[0].Name
            $key=Get-IsolationGpuKey $instance $ver
            if ($signed[0].InfName -match '\Aoem[0-9]{1,8}\.inf\z') { $inf=[string]$signed[0].InfName }
            $slot++
            $number=$slot
            if ($inf) { '可尝试 GPU-P，可选本机签名驱动包' } else { '可尝试 GPU-P，需另备来宾驱动' }
        }
        if ($ver -notmatch '^[0-9.]{1,35}$') { $ver='未知' }
        [pscustomobject]@{
            Index=$number; Model=$model; Vendor=$vendor; VendorId=$ven; DeviceId=$dev
            Driver=$ver; Position=$position; Inf=$inf; Reason=$reason; Instance=$instance; Key=$key
        }
    }
}

function Get-IsolationGpuInventory([bool]$Ready=$true) {
    try {
        $cards=@(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
        $drivers=@(Get-CimInstance -ClassName Win32_PnPSignedDriver -Filter "DeviceClass='DISPLAY'" -ErrorAction Stop)
        $partitionList=@()
        if ($Ready) {
            foreach ($cmd in 'Get-VMHostPartitionableGpu','Get-VMGpuPartitionAdapter','Add-VMGpuPartitionAdapter','Remove-VMGpuPartitionAdapter') {
                if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) { $Ready=$false; break }
            }
            if ($Ready) {
                try { $partitionList=@(Get-VMHostPartitionableGpu -ErrorAction Stop) } catch { $Ready=$false }
            }
        }
        Resolve-IsolationGpuInventory -Cards $cards -Partitions $partitionList -Drivers $drivers -Ready $Ready
    } catch {
        Write-Host '显卡清单暂时不可用，仍可使用 CPU 模式。请核对驱动和 Hyper-V 管理模块。'
    }
}

function Show-IsolationGpuInventory($Cards) {
    if (-not $Cards) { Write-Host '没有识别到可匹配的 PCI 显卡。可继续使用 CPU。'; return }
    foreach ($card in $Cards) {
        $slot=if ($card.Index) { [string]$card.Index } else { '-' }
        Write-Host ('[{0}] {1}   {2}   驱动 {3}   {4}' -f $slot,$card.Model,$card.Position,$card.Driver,$card.Reason)
    }
}

function Select-IsolationGpu($Cards,[int]$Index=0) {
    $choices=@($Cards | Where-Object { $_.Index -gt 0 })
    if (-not $Index -and $choices.Count -eq 1) { return $choices[0] }
    if (-not $Index) { throw '需要选定一块可分区且驱动匹配的显卡。请先查看菜单 2。' }
    $selected=@($choices | Where-Object { $_.Index -eq $Index })
    if ($selected.Count -ne 1) { throw '指定的显卡编号不可用。请重新检查。' }
    $selected[0]
}

function Find-IsolationGpu([string]$Key) {
    if (-not $Key) { throw '缺少显卡选择。' }
    $match=@(Get-IsolationGpuInventory | Where-Object { $_.Index -gt 0 -and $_.Key -ceq $Key })
    if ($match.Count -ne 1) { throw '显卡或驱动已变化。请关机，用菜单 8 撤回，再用菜单 7 重新匹配。' }
    $match[0]
}

function Get-IsolationGpuAdapters($VM,[bool]$Required=$false) {
    if (-not (Get-Command -Name Get-VMGpuPartitionAdapter -ErrorAction SilentlyContinue)) {
        if ($Required) { throw '没有 GPU-P 管理命令，无法确认已接入的设备。' }
        return
    }
    Get-VMGpuPartitionAdapter -VM $VM -ErrorAction Stop
}

function Assert-IsolationGpuBinding($Record,$VM) {
    $adapters=@(Get-IsolationGpuAdapters $VM ([bool]$Record.GpuId))
    if (-not $Record.GpuId) {
        if ($adapters.Count) { throw '来宾存在未登记的 GPU 适配器。请核对资源归属。' }
        if ($Record.Version -eq 3 -and $Record.GpuStage -ne 'None') { throw 'GPU 操作未完成，请使用菜单 8。' }
        return
    }
    if ($adapters.Count -ne 1 -or [string]$adapters[0].Id -ne $Record.GpuId) { throw '来宾显卡与记录不符。' }
    if ($Record.Version -eq 3) {
        if ($Record.GpuStage -ne 'Attached') { throw 'GPU 操作未完成，请使用菜单 8。' }
        $card=Find-IsolationGpu $Record.GpuKey
        if ([string]$adapters[0].InstancePath -ne $card.Instance) { throw 'GPU 关联的物理设备已变化。' }
    }
}

function Request-IsolationGpu($Record,$Paths,[string]$HomeDir,[string]$SourceRoot) {
    if ($Record.Version -ne 3) { Write-Host '旧版记录保留原配置。新式 GPU 配对仅限 0.3 新建来宾。'; return }
    if ($Record.GpuStage -ne 'None') {
        if ($Record.GpuStage -ne 'Attached') { throw '上次 GPU 操作未完成，请先关机并用菜单 8 恢复。' }
        Assert-IsolationTopology $Record $Paths
        Write-Host '已接入显卡，无需重复添加。请在来宾的 HVI_TOOLS 光盘运行 Compute.cmd。'
        return
    }
    $cards=@(Get-IsolationGpuInventory)
    Show-IsolationGpuInventory $cards
    $eligible=@($cards | Where-Object { $_.Index -gt 0 })
    if (-not $eligible.Count) { Write-Host '本次保留 CPU 模式。'; return }
    Write-Host 'Windows 11 桌面 GPU-P 属于实验功能，可能导致来宾无法启动。先备份。菜单 8 可撤回适配器。'
    $index=0
    if ($eligible.Count -gt 1) {
        Write-Host 'PCI 一栏依次是总线、设备和功能号。请对照设备管理器里的位置，无法区分时直接回车。'
        $pick=Read-Host '有多块候选显卡，请输入上方编号，回车跳过'
        if (-not $pick) { return }
        if ($pick -notmatch '^[1-9][0-9]{0,2}$') { throw '无效的 GPU 编号。' }
        $index=[int]$pick
    }
    $card=Select-IsolationGpu $cards $index
    Write-Host ('已匹配 '+$card.Model+'。输入 GPU 只接入分区，回车保持 CPU 模式。')
    if ($card.Inf) { Write-Host '如有权在这台来宾内使用此驱动，可输入 GPU+DRIVER，额外制作本机专用驱动光盘。不会修改宿主机驱动。' }
    $answer=Read-Host '选择 GPU、GPU+DRIVER 或回车'
    if (-not $answer) { return }
    if ($answer -cnotin 'GPU','GPU+DRIVER') { throw '未收到有效的 GPU 授权。' }
    Set-IsolationGpu $Record $Paths $HomeDir $true -SourceRoot $SourceRoot -SelectedKey $card.Key -BundleLocalDriver:($answer -ceq 'GPU+DRIVER')
}
