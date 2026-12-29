#requires -Version 5.1
# Called only during an approved installation. Work must be the private store.
# Read metadata only. A matching layout is not proof of authenticity or bootability.
function Get-IsolationIsoCandidate([string]$SourceRoot) {
    $box = Join-Path $SourceRoot 'ISO'
    if (-not [IO.Directory]::Exists($box)) { return }
    Assert-LocalPath $box
    $images = @(Get-ChildItem -LiteralPath $box -File -Filter '*.iso')
    if ($images.Count -eq 1) {
        Assert-LocalPath $images[0].FullName
        return $images[0].FullName
    }
    if ($images.Count -gt 1) { Write-Host 'ISO 目录里有多份镜像，请单独选择。' }
}

function Show-IsolationIsoPicker([string]$SourceRoot) {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = [System.Windows.Forms.OpenFileDialog]::new()
    try {
        $dialog.Title='选择微软 Windows 11 x64 的 ISO 文件'
        $dialog.Filter='Windows 11 (*.iso)|*.iso'
        $dialog.CheckFileExists=$true
        $dialog.Multiselect=$false
        $dialog.RestoreDirectory=$true
        $dialog.DereferenceLinks=$false
        $dialog.InitialDirectory=$SourceRoot
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.FileName }
    } finally { $dialog.Dispose() }
}

function Resolve-IsolationWindowsIso([string]$SourceRoot,[string]$WindowsIso,[switch]$Automatic) {
    if ($WindowsIso) { return $WindowsIso }
    if (-not $Automatic) { return (Read-Host '请输入已核验且有授权的 Windows 11 x64 原版 ISO 完整路径').Trim().Trim('"') }
    $candidate=Get-IsolationIsoCandidate $SourceRoot
    if ($candidate) { Write-Host '已选用 ISO 文件夹里的唯一一份安装镜像。'; return $candidate }
    $url='https://www.microsoft.com/zh-cn/software-download/windows11'
    Write-Host '选择 Windows 安装盘。F 打开文件选择器，D 前往微软官网下载，或直接粘贴本地 ISO 完整路径。'
    Write-Host '安装在虚拟机里。请勿运行安装助手或在宿主机上打开 setup.exe。'
    while ($true) {
        $choice=(Read-Host '回车选文件，D 下载，R 重新查看 ISO 文件夹，Q 退出').Trim().Trim('"')
        if ($choice -eq 'Q') { throw '已取消选择安装镜像。可以稍后再次双击继续。' }
        if ($choice -eq 'D') {
            Write-Host "在 $url 选择「下载适用于 x64 设备的 Windows 11 磁盘映像 (ISO)」。"
            Write-Host '选语言，保存原版 ISO，核对微软提供的 SHA-256。下载完成后回车选文件，或放入本项目 ISO 文件夹再输入 R。'
            try { Start-Process -FilePath $url -ErrorAction Stop } catch { Write-Host '请手动用浏览器访问上面的微软网址。' }
        } elseif ($choice -eq 'R') {
            $candidate=Get-IsolationIsoCandidate $SourceRoot
            if ($candidate) { return $candidate }
        } elseif (-not $choice -or $choice -eq 'F') {
            try { $picked=Show-IsolationIsoPicker $SourceRoot; if ($picked) { return $picked } }
            catch { Write-Host '文件选择器不可用，可粘贴 ISO 完整路径。' }
        } else {
            Assert-LocalPath $choice
            return $choice
        }
    }
}

function Get-IsolationWindowsMedia {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateRange(0,999)][int]$ImageIndex = 0,
        [Parameter(Mandatory)][string]$Work
    )
    $ErrorActionPreference = 'Stop'
    $WarningPreference = $VerbosePreference = $ProgressPreference = 'SilentlyContinue'
    $owned = $false
    $results = @()
    $reason = '请使用本机普通目录中已核验的 Windows 11 x64 ISO 和专用工作目录。'
    try {
        Assert-LocalPath $Path
        Assert-LocalPath $Work
        $Path = [IO.Path]::GetFullPath($Path)
        $Work = [IO.Path]::GetFullPath($Work)
        if ([IO.Path]::GetExtension($Path) -ine '.iso' -or
            -not (Test-Path -LiteralPath $Path -PathType Leaf) -or
            -not (Test-Path -LiteralPath $Work -PathType Container)) { throw $reason }
        $log = [IO.Path]::Combine($Work,'windows-media.log')
        Assert-LocalPath $log
        $dism = @{ LogPath=$log; ScratchDirectory=$Work; ErrorAction='Stop' }

        $reason = '无法确认 ISO 挂载状态。请检查权限和 Windows 存储组件。'
        $disk = Get-DiskImage -ImagePath $Path -StorageType ISO -ErrorAction Stop
        if ($disk.Attached -isnot [bool] -or $disk.ImagePath -ine $Path) { throw $reason }
        if (-not $disk.Attached) {
            $reason = '无法只读挂载 Windows ISO。请检查镜像完整性、权限和文件占用。'
            $disk = Mount-DiskImage -ImagePath $Path -StorageType ISO -Access ReadOnly -PassThru -ErrorAction Stop
            $owned = $true
        }

        $reason = '无法识别唯一的安装光驱。请核对系统自动挂载和盘符分配。'
        if (-not $disk.Attached -or $disk.ImagePath -ine $Path -or -not $disk.DevicePath) { throw $reason }
        for ($attempt=0; $attempt -lt 20; $attempt++) {
            if ($attempt) { Start-Sleep -Milliseconds 250 }
            try { $volumes = @($disk | Get-Volume -ErrorAction Stop) } catch { $volumes = @() }
            if ($volumes.Count -gt 1) { throw $reason }
            if ($volumes.Count -eq 1 -and [string]$volumes[0].DriveLetter -match '^[A-Za-z]$') { break }
        }
        if ($attempt -eq 20) { throw $reason }
        $root = [string]$volumes[0].DriveLetter + ':\'
        $reason = '缺少 x64 UEFI 引导文件或 Windows 安装文件，请使用完整原版 ISO。'
        foreach ($file in 'efi\boot\bootx64.efi','sources\boot.wim','setup.exe') {
            if (-not (Test-Path -LiteralPath ($root+$file) -PathType Leaf)) { throw $reason }
        }
        $reason = '介质已包含自动应答配置，请改用原版安装盘。'
        foreach ($file in 'autounattend.xml','sources\autounattend.xml','sources\unattend.xml') {
            if (Test-Path -LiteralPath ($root+$file)) { throw $reason }
        }
        $reason = '安装盘应包含唯一的 sources\install.wim 或 install.esd，不支持分卷。'
        $install = @()
        foreach ($file in 'sources\install.wim','sources\install.esd') {
            if (Test-Path -LiteralPath ($root+$file) -PathType Leaf) { $install += $root+$file }
        }
        if ($install.Count -ne 1 -or (Test-Path -LiteralPath ($root+'sources\install.swm'))) { throw $reason }

        # Index 2 on standard Windows installation media is Windows Setup (WinPE).
        $reason = '无法读取 x64 Windows 安装环境，请检查 boot.wim 和 DISM 支持。'
        $boot = @(Get-WindowsImage -ImagePath ($root+'sources\boot.wim') -Index 2 @dism)
        if ($boot.Count -ne 1 -or [string]$boot[0].Architecture -notin '9','amd64','x64' -or
            [string]$boot[0].ImageIndex -ne '2') { throw $reason }

        $reason = '不能读取安装映像索引，请检查介质及 DISM 支持。'
        $summary = @(Get-WindowsImage -ImagePath $install[0] @dism)
        if (-not $summary.Count) { throw $reason }
        $indices = @()
        foreach ($row in $summary) {
            if ([string]$row.ImageIndex -notmatch '^[1-9][0-9]{0,2}$' -or [int]$row.ImageIndex -in $indices) { throw $reason }
            $indices += [int]$row.ImageIndex
        }
        if ($ImageIndex) {
            $reason = '指定的安装索引不存在，请核对版本编号或选择手动安装。'
            if ($ImageIndex -notin $indices) { throw $reason }
            $indices = @($ImageIndex)
        }

        # Manual Setup offers all editions. Reject mixed media rather than hide invalid choices.
        foreach ($index in $indices) {
            $reason = '无法核对安装映像详情或索引，请检查介质及 DISM 支持。'
            $details = @(Get-WindowsImage -ImagePath $install[0] -Index $index @dism)
            if ($details.Count -ne 1 -or [string]$details[0].ImageIndex -ne [string]$index) { throw $reason }
            $item = $details[0]
            $reason = '安装映像必须为 Windows 11 x64 客户端，请核对架构、版本和索引。'
            $version = [version]$item.Version
            $name = ([string]$item.ImageName).Trim()
            if ([string]$item.Architecture -notin '9','amd64','x64' -or
                $item.InstallationType -ine 'Client' -or $item.EditionId -match 'Server' -or
                $version.Major -ne 10 -or $version.Minor -ne 0 -or $version.Build -lt 22000 -or
                $name -notmatch '^Windows 11(?: |$)' -or $name -match 'Server|[\p{Cc}\p{Cf}]' -or $name.Length -gt 128) {
                throw $reason
            }
            $results += [pscustomobject]@{ Index=$index; Name=$name; Version=$version.ToString() }
        }
    } catch {
        # Storage/DISM exceptions may include paths, identifiers or ISO metadata.
        throw $reason
    } finally {
        if ($owned) {
            try {
                $current = Get-DiskImage -ImagePath $Path -StorageType ISO -ErrorAction Stop
                if ($current.Attached -isnot [bool]) { throw 'state' }
                if ($current.Attached) {
                    if (-not $disk.DevicePath -or $current.DevicePath -ine $disk.DevicePath -or $current.ImagePath -ine $Path) {
                        throw 'identity'
                    }
                    $null = Dismount-DiskImage -ImagePath $Path -StorageType ISO -Confirm:$false -ErrorAction Stop
                }
            } catch {
                throw '未能确认本次临时光驱已卸载，请检查挂载状态后重试。'
            }
        }
    }
    $results
}
