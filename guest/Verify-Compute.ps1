#requires -Version 5.1
# Guest tools DVD only. Do not run on the host.
[CmdletBinding()]
param([switch]$InstallDriver)
$ErrorActionPreference='Stop'

function Test-ComputeProfile($Data) {
    if ($Data.Schema -ne 1 -or $Data.VendorId -cnotin '10DE','1002','8086' -or
        $Data.DeviceId -cnotmatch '\A[0-9A-F]{4}\z' -or $Data.Driver -notmatch '\A[0-9]{1,6}(?:\.[0-9]{1,6}){1,4}\z' -or
        $Data.Model -notmatch '\A[^\p{Cc}\p{Cf}]{1,128}\z' -or $Data.Package -isnot [bool]) { return $false }
    if (-not $Data.Package) { return ($Data.Inf -ceq '') }
    return ($Data.Inf -match '\A[a-z0-9_][a-z0-9_.-]{0,59}\.inf\z' -and
        $Data.Inf -notmatch '^(con|aux|nul|prn|com\d|lpt\d)\.' -and -not $Data.Inf.Contains('..'))
}

function Read-ComputePair([string]$Tools) {
    $machine=Get-CimInstance -ClassName Win32_ComputerSystem
    if ($machine.Manufacturer -ine 'Microsoft Corporation' -or $machine.Model -ine 'Virtual Machine' -or
        -not [Environment]::Is64BitProcess -or $Tools -notmatch '^[A-Za-z]:\\?$') {
        throw '请在 HVI-Guest 内直接打开 HVI_TOOLS 光盘的 Compute.cmd。'
    }
    $volumes=@(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=5')
    $tool=@($volumes | Where-Object { $_.DeviceID -eq $Tools.Substring(0,2) -and $_.VolumeName -eq 'HVI_TOOLS' })
    if ($tool.Count -ne 1) { throw '工具光盘身份不匹配。' }
    $cpu=$machine
    Write-Host ('当前 Windows 识别到 {0} 个逻辑处理器，约 {1:N1} GiB 内存。动态内存随负载变化。' -f
        $cpu.NumberOfLogicalProcessors,($cpu.TotalPhysicalMemory/1GB))
    $media=@($volumes | Where-Object { $_.VolumeName -eq 'HVI_GPU' -and $_.DeviceID -match '^[A-Z]:$' })
    if ($media.Count -eq 0) { return }
    if ($media.Count -ne 1) { throw 'GPU 配对盘不唯一。' }
    $disc=$media[0].DeviceID+'\'
    $item=Get-Item -LiteralPath ($disc+'GPU.json')
    if ($item.Length -gt 4096 -or $item.Length -lt 5) { throw '配对文件异常。' }
    $data=[IO.File]::ReadAllText($item.FullName) | ConvertFrom-Json
    if (-not (Test-ComputeProfile $data)) { throw '显卡匹配信息异常。' }
    [pscustomobject]@{Profile=$data;Root=$disc}
}

function Test-ComputeAdmin {
    $user=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-ComputeDriverTool([string]$Inf) {
    & "$env:SystemRoot\System32\pnputil.exe" /add-driver $Inf /install | Out-Host
    return $LASTEXITCODE
}

function Install-ComputePackage($Pair) {
    if (-not $Pair.Profile.Package -or -not (Test-ComputeProfile $Pair.Profile)) { throw '没有匹配的本机驱动包。' }
    if (-not (Test-ComputeAdmin)) { throw '安装驱动需要来宾管理员权限。' }
    $folder=Join-Path $Pair.Root 'DRV'
    $inf=Join-Path $folder $Pair.Profile.Inf
    $cats=@(Get-ChildItem -LiteralPath $folder -File -Filter '*.cat')
    if (-not (Test-Path -LiteralPath $inf -PathType Leaf) -or -not $cats.Count) { throw '驱动文件或签名目录缺失。' }
    foreach ($cat in $cats) {
        if ((Get-AuthenticodeSignature -LiteralPath $cat.FullName).Status -ne 'Valid') { throw '驱动目录签名不能确认，已停止。' }
    }
    Write-Host ('即将让本虚拟机的 Windows 检查并安装匹配的签名显示驱动。型号 '+$Pair.Profile.Model+'，版本 '+$Pair.Profile.Driver)
    Write-Host '只有在你确认驱动来源、授权和虚拟机身份后才能继续。不会强制降级或自动重启。'
    if ((Read-Host '输入 INSTALL 开始，回车取消') -cne 'INSTALL') { return 2 }
    # Windows verifies package/catalog membership and ranks compatible drivers.
    if ((Invoke-ComputeDriverTool $inf) -notin 0,3010) { throw 'Windows 未完成驱动操作，请核对驱动支持范围。' }
    Write-Host 'Windows 已处理此包。请正常重启来宾后再运行 Compute.cmd。驱动入库不保证设备已绑定。'
    return 5
}

function Get-ComputeDriverState($Profile,$Devices) {
    $id='VEN_'+$Profile.VendorId+'&DEV_'+$Profile.DeviceId
    $matching=@($Devices | Where-Object { ([string]$_.PNPDeviceID) -match ([regex]::Escape($id)+'(?:&|\\|$)') })
    if (-not $matching.Count) { return 'NotVisible' }
    if ($matching.Count -ne 1) { return 'Ambiguous' }
    $device=$matching[0]
    if ($null -eq $device.ConfigManagerErrorCode) { return 'Unknown' }
    if ($device.ConfigManagerErrorCode -ne 0) { return ('DeviceError '+[int]$device.ConfigManagerErrorCode) }
    if ([string]$device.DriverVersion -ne $Profile.Driver) { return 'DifferentVersion' }
    return 'VersionMatched'
}

function Invoke-ComputeProbe($Profile,[string]$Tools) {
    Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $Tools 'GpuProbe.cs'))) -ErrorAction Stop
    [Hvi.GpuProbe]::Run([Convert]::ToUInt32($Profile.VendorId,16),[Convert]::ToUInt32($Profile.DeviceId,16))
}

function Get-ComputeOutcome($Profile,$Result) {
    if ($Result.DirectCompute -cne 'Passed') { return 4 }
    if ($Profile.VendorId -ceq '10DE' -and $Result.Cuda -cne 'Passed') { return 6 }
    return 0
}

function Invoke-ComputeCheck([string]$Tools,[bool]$Install) {
    $pair=Read-ComputePair $Tools
    if (-not $pair) {
        Write-Host '当前没有 GPU 配对盘。若需要 GPU，请先正常关闭来宾，在宿主机 Start.cmd 选 7，再选 4。'
        return 3
    }
    $profile=$pair.Profile
    if ($Install) { return Install-ComputePackage $pair }
    Write-Host ('宿主机选定 '+$profile.Model+'，驱动 '+$profile.Driver)
    try {
        $devices=@(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
        $state=Get-ComputeDriverState $profile $devices
        Write-Host ('来宾显示驱动  '+$state)
        if ($state -eq 'DifferentVersion') { Write-Host '来宾显示驱动版本与配对盘不同。请核对厂商的来宾支持说明。' }
        if ($state -eq 'NotVisible') { Write-Host '设备管理器未返回对应 PCI 标识，继续通过 DXGI 实测。' }
    } catch { Write-Host '无法读取来宾显示驱动清单，继续通过 DXGI 实测。' }
    $result=Invoke-ComputeProbe $profile $Tools
    $name=([string]$result.Adapter -replace '[\p{Cc}\p{Cf}]','').Trim()
    if ($name) { Write-Host ('来宾 DXGI 识别到 '+$name) }
    Write-Host ('DirectCompute  '+$result.DirectCompute)
    if ($profile.VendorId -eq '10DE') { Write-Host ('CUDA  '+$result.Cuda) }
    $code=Get-ComputeOutcome $profile $result
    if ($code -eq 0) {
        Write-Host '本次计算并回读 256 个结果，全部符合预期。下一步请在你自己的应用里选择这块 GPU 再测。'
        return 0
    }
    if ($code -eq 6) { Write-Host 'DirectCompute 已通过，CUDA 尚未通过。需要 CUDA 的应用暂不能据此判定可用。' }
    else { Write-Host '未通过硬件 DirectCompute 验证。请检查设备管理器、系统和来宾驱动。' }
    if ($profile.Package) {
        Write-Host '如需安装配对盘里的签名驱动，请在下面输入 DRIVER。回车保留当前状态。'
        if ((Read-Host '驱动安装会请求来宾 UAC') -ceq 'DRIVER') {
            $path=Join-Path $Tools 'Verify-Compute.ps1'
            $parameters='-NoLogo -NoProfile -ExecutionPolicy Bypass -File "'+$path+'" -InstallDriver'
            $proc=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $parameters -Verb RunAs -Wait -PassThru
            if ($proc.ExitCode -eq 5) { Write-Host '重启来宾后再测。'; return 5 }
            Write-Host '驱动操作已取消或未成功，原检测结果保留。'
        }
    } else { Write-Host '可按手册查找厂商提供的来宾驱动。有相应许可时也可以回到宿主机选 8，再选 7 和 GPU+DRIVER。' }
    return $code
}

try {
    $outcome=Invoke-ComputeCheck $PSScriptRoot ([bool]$InstallDriver)
    if ($InstallDriver) { $null=Read-Host '按回车关闭' }
    exit $outcome
} catch {
    Write-Host '检测或安装中止。检查来宾身份、两个光盘、设备状态、驱动签名和权限。' -ForegroundColor Yellow
    if ($InstallDriver) { $null=Read-Host '按回车关闭' }
    exit 1
}
