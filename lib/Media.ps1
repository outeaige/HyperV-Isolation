# Windows PowerShell 5.1. All paths used for private work must be local.
# The caller owns the state directory ACL. No download without -AllowDownload.
function Resolve-IsolationMediaPath {
    param([string]$Path)
    if ($Path -match '^[\\/]{2}|["\x00-\x1f]|:(?![\\/])') { throw '只支持本地磁盘路径。' }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($full -notmatch '^[A-Za-z]:\\' -or $full.Substring(2).Contains(':') -or
        [IO.DriveInfo]::new($full.Substring(0,3)).DriveType -eq [IO.DriveType]::Network) {
        throw '请使用本地目录。'
    }
    $current = [IO.DirectoryInfo]::new($full)
    while ($null -ne $current) {
        if (($current.Exists -or [IO.File]::Exists($current.FullName)) -and
            ([IO.File]::GetAttributes($current.FullName) -band [IO.FileAttributes]::ReparsePoint)) {
            throw '路径中有链接或目录联接，请改用普通本地目录。'
        }
        $current = $current.Parent
    }
    if ($full.Length -le 3) { throw '请选择单独的工作目录。' }
    return $full.TrimEnd('\')
}

function Read-IsolationLock {
    param([string]$SourceRoot)
    $file = Join-Path $SourceRoot 'dependencies.lock.json'
    $entries = [IO.File]::ReadAllText($file) | ConvertFrom-Json -ErrorAction Stop
    $hosts = @{
        alpine = 'dl-cdn.alpinelinux.org'
        engine = 'github.com'
        iso    = 'files.pythonhosted.org'
        python = 'www.python.org'
    }
    $seen = @{}
    $roles = @{ alpine=0; engine=0; iso=0; python=0 }
    foreach ($item in $entries) {
        $name = [string]$item.name
        $url = [uri]$item.url
        if ($name -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9_.+-]*[A-Za-z0-9]\z' -or
            $name -match '^(con|aux|nul|prn|com\d|lpt\d)(\.|$)' -or $seen.ContainsKey($name) -or
            $item.role -cnotin $hosts.Keys -or $item.sha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
            ($item.size -isnot [int] -and $item.size -isnot [long]) -or
            $item.size -lt 1 -or $item.size -gt 512MB -or
            -not $url.IsAbsoluteUri -or $url.Scheme -ne 'https' -or $url.Port -ne 443 -or
            $url.UserInfo -or $url.Query -or $url.Fragment -or $url.Host -ne $hosts[$item.role] -or
            $url.Segments[-1] -cne $name -or
            ($item.role -eq 'engine' -and -not $url.AbsolutePath.StartsWith('/SagerNet/sing-box/releases/download/'))) {
            throw '依赖清单格式、来源或文件名异常。'
        }
        $seen[$name] = $true
        $roles[$item.role]++
    }
    if ($roles.alpine -lt 1 -or $roles.engine -ne 1 -or $roles.iso -ne 1 -or $roles.python -ne 1) {
        throw '依赖清单缺失或重复。'
    }
    return $entries
}

function Assert-IsolationFile {
    param([string]$Path, $Entry)
    $info = [IO.FileInfo]::new($Path)
    if (-not $info.Exists -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $info.Length -ne $Entry.size -or (Get-FileHash -Algorithm SHA256 -LiteralPath $Path -ErrorAction Stop).Hash -ne $Entry.sha256) {
        throw "缓存校验失败，原文件已保留。请检查 $($Entry.name)"
    }
}

function Save-IsolationDependency {
    param([string]$Path, $Entry)
    Add-Type -AssemblyName System.Net.Http
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $http = [Net.Http.HttpClient]::new($handler)
    $http.DefaultRequestHeaders.UserAgent.ParseAdd('HyperV-Isolation/1.0')
    $timer = [Threading.CancellationTokenSource]::new([TimeSpan]::FromMinutes(5))
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.part'
    $target = $null
    $reply = $null
    try {
        $uri = [uri]$Entry.url
        $allowed = @($uri.Host)
        if ($Entry.role -eq 'engine') {
            $allowed += 'release-assets.githubusercontent.com', 'objects.githubusercontent.com'
        }
        for ($redirect = 0; $redirect -lt 5; $redirect++) {
            if ($uri.Scheme -ne 'https' -or $uri.Port -ne 443 -or $uri.UserInfo -or $uri.Host -notin $allowed) {
                throw 'Unexpected redirect'
            }
            $reply = $http.GetAsync($uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $timer.Token).GetAwaiter().GetResult()
            if ([int]$reply.StatusCode -notin 301,302,303,307,308) { break }
            $uri = [uri]::new($uri, $reply.Headers.Location)
            $reply.Dispose()
        }
        if ([int]$reply.StatusCode -ne 200) { throw 'Download unavailable' }
        $target = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
        $source = $reply.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $buffer = [byte[]]::new(65536)
        while (($n = $source.ReadAsync($buffer, 0, $buffer.Length, $timer.Token).GetAwaiter().GetResult()) -gt 0) {
            if ($target.Position + $n -gt $Entry.size) { throw 'Oversize download' }
            $target.Write($buffer, 0, $n)
        }
        $target.Dispose()
        Assert-IsolationFile $temp $Entry
        [IO.File]::Move($temp, $Path)
    } catch {
        throw "下载或校验失败，请检查网络或使用与清单匹配的离线缓存。文件 $($Entry.name)"
    } finally {
        if ($null -ne $target) {
            $target.Dispose()
            if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
        }
        if ($null -ne $reply) { $reply.Dispose() }
        $timer.Dispose()
        $http.Dispose()
    }
}

function Get-IsolationDependencies {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$Cache,
        [switch]$AllowDownload
    )
    $ErrorActionPreference = 'Stop'
    $SourceRoot = Resolve-IsolationMediaPath $SourceRoot
    $Cache = Resolve-IsolationMediaPath $Cache
    $entries = Read-IsolationLock $SourceRoot
    $side = Join-Path $SourceRoot 'offline-cache'
    if ([IO.Directory]::Exists($side)) { $side = Resolve-IsolationMediaPath $side }
    $missing = foreach ($entry in $entries) {
        $path = Join-Path $Cache $entry.name
        if ([IO.File]::Exists($path)) {
            Assert-IsolationFile $path $entry
        } elseif ([IO.File]::Exists((Join-Path $side $entry.name))) {
            $from = Resolve-IsolationMediaPath (Join-Path $side $entry.name)
            Assert-IsolationFile $from $entry
            [void][IO.Directory]::CreateDirectory($Cache)
            $temp = $path + '.' + [guid]::NewGuid().ToString('N') + '.part'
            try {
                [IO.File]::Copy($from,$temp,$false)
                Assert-IsolationFile $temp $entry
                [IO.File]::Move($temp,$path)
            } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        } elseif ($AllowDownload) {
            $entry
        } else {
            throw "离线缓存不完整，缺少 $($entry.name)"
        }
    }
    if ($AllowDownload -and $missing) {
        [void][IO.Directory]::CreateDirectory($Cache)
        foreach ($entry in $missing) {
            Write-Host ('下载并核对 '+$entry.name)
            for ($attempt=1; $attempt -le 3; $attempt++) {
                try { Save-IsolationDependency (Join-Path $Cache $entry.name) $entry; break }
                catch { if ($attempt -eq 3) { throw }; Start-Sleep -Seconds (2*$attempt) }
            }
        }
    }
}

# The only process input containing a node is the child's anonymous stdin pipe.
# Copy the SecureString into short-lived buffers and clear them after writing.
function Write-IsolationNodeInput {
    param([IO.Stream]$Stream, [Security.SecureString]$NodeUri, [hashtable]$Network)
    if ($NodeUri.Length -lt 1 -or $NodeUri.Length -ge 4096) { throw '节点链接长度无效。' }
    $prefix = ($Network | ConvertTo-Json -Compress).TrimEnd('}') + ',"uri":"'
    $head = [Text.Encoding]::ASCII.GetBytes($prefix)
    $chars = [char[]]::new($NodeUri.Length)
    $bytes = $null
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($NodeUri)
    try {
        [Runtime.InteropServices.Marshal]::Copy($pointer, $chars, 0, $chars.Length)
        $bytes = [Text.Encoding]::UTF8.GetBytes($chars)
        foreach ($b in $bytes) {
            if ($b -lt 32 -or $b -eq 34 -or $b -eq 92) { throw '节点链接含无效字符，请使用 URL 编码。' }
        }
        $Stream.Write($head, 0, $head.Length)
        $Stream.Write($bytes, 0, $bytes.Length)
        $Stream.WriteByte(34)
        $Stream.WriteByte(125)
        $Stream.WriteByte(10)
        $Stream.Flush()
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        [Array]::Clear($chars, 0, $chars.Length)
        if ($null -ne $bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
    }
}

function Invoke-IsolationImageBuild {
    param(
        [string]$SourceRoot, [string]$Cache, [string]$Work, [string]$OutFile,
        [ValidateSet('Demo','Node','Tools','Gpu')][string]$Mode, [string]$GpuSource,
        [Security.SecureString]$NodeUri, [hashtable]$Network, [int]$ImageIndex
    )
    $ErrorActionPreference = 'Stop'
    $SourceRoot = Resolve-IsolationMediaPath $SourceRoot
    $Cache = Resolve-IsolationMediaPath $Cache
    $Work = Resolve-IsolationMediaPath $Work
    $OutFile = Resolve-IsolationMediaPath $OutFile
    $tree = $SourceRoot + '\'
    if (($Work + '\').StartsWith($tree, [StringComparison]::OrdinalIgnoreCase) -or
        $OutFile.StartsWith($tree, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetPathRoot($Work) -ne [IO.Path]::GetPathRoot($OutFile) -or
        [IO.Path]::GetExtension($OutFile) -ine '.iso' -or
        -not [IO.Directory]::Exists($Work) -or
        -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($OutFile))) {
        throw '请在源码目录外选择同一磁盘上的专用工作目录和 ISO 输出目录。'
    }
    if ([IO.File]::Exists($OutFile) -or [IO.Directory]::Exists($OutFile)) { throw '输出已存在，不会覆盖。' }
    Get-IsolationDependencies -SourceRoot $SourceRoot -Cache $Cache
    $python = Read-IsolationLock $SourceRoot | Where-Object { $_.role -eq 'python' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    Add-Type -AssemblyName System.IO.Compression
    $stage = Join-Path $Work ('media-' + [guid]::NewGuid().ToString('N'))
    $iso = Join-Path $stage 'image.iso'
    $files = [Collections.Generic.List[string]]::new()
    $process = [Diagnostics.Process]::new()
    $running = $false
    $null = New-Item -ItemType Directory -Path $stage -ErrorAction Stop
    try {
        # Pin the verified runtime file while extracting to the new private directory.
        $stream = [IO.File]::Open((Join-Path $Cache $python.name), 'Open', 'Read', 'Read')
        try {
            if ((Get-FileHash -InputStream $stream -Algorithm SHA256).Hash -ne $python.sha256) {
                throw 'Python 运行库校验失败。'
            }
            $stream.Position = 0
            $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read)
            try {
                foreach ($entry in $zip.Entries) {
                    if ($entry.FullName -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9_.-]*[A-Za-z0-9]\z') {
                        throw '运行库压缩包结构异常。'
                    }
                    $path = Join-Path $stage $entry.FullName
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $path, $false)
                    $files.Add($path)
                }
            } finally { $zip.Dispose() }
        } finally { $stream.Dispose() }

        $scriptName = 'gateway\build.py'
        $option = ''
        if ($Mode -eq 'Gpu') {
            $scriptName = 'gateway\tools_iso.py'
            $GpuSource=Resolve-IsolationMediaPath $GpuSource
            if ([IO.Path]::GetDirectoryName($GpuSource) -ine $Work -or
                [IO.Path]::GetFileName($GpuSource) -cnotmatch '\Agpu-source-[a-f0-9]{32}\z') { throw '显卡介质来源异常。' }
            $option=' --gpu "'+$GpuSource+'"'
        } elseif ($Mode -eq 'Tools') {
            $scriptName = 'gateway\tools_iso.py'
            $option = ' --index ' + $ImageIndex
        } elseif ($Mode -eq 'Demo') {
            $option = ' --demo'
        }
        $builder = Join-Path $SourceRoot $scriptName
        $start = $process.StartInfo
        $start.FileName = Join-Path $stage 'python.exe'
        $start.Arguments = '-I -B "{0}" --cache "{1}" --out "{2}"{3}' -f $builder, $Cache, $iso, $option
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.WorkingDirectory = $stage
        $start.EnvironmentVariables['TMP'] = $stage
        $start.EnvironmentVariables['TEMP'] = $stage
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $running = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        try {
            if ($Mode -eq 'Node') {
                Write-IsolationNodeInput -Stream $process.StandardInput.BaseStream -NodeUri $NodeUri -Network $Network
            }
        } finally { $process.StandardInput.Close() }
        if (-not $process.WaitForExit(300000)) { throw '构建超时。' }
        $running = $false
        # Do not echo child diagnostics, even on errors.
        if ($process.ExitCode -ne 0 -or -not [IO.File]::Exists($iso)) {
            if ($Mode -eq 'Node') { throw '网关构建失败，请检查节点链接、支持的参数和缓存。' }
            if ($Mode -eq 'Gpu') { throw '显卡配对盘构建失败。请检查缓存、磁盘和驱动包是否仅有一个匹配型号、版本及目录签名的 INF。可在菜单 7 只选 GPU，或菜单 4 用 CPU 启动。' }
            throw '构建失败，请检查源码、工作目录和缓存。'
        }
        $digest = (Get-FileHash -LiteralPath $iso -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($Mode -notin 'Tools','Gpu') {
            try { $result = $stdout.Result | ConvertFrom-Json -ErrorAction Stop }
            catch { throw '网关构建输出异常。' }
            if ($result.demo -isnot [bool] -or $result.demo -ne ($Mode -eq 'Demo') -or $result.sha256 -cne $digest) {
                throw '网关类型或镜像校验失败。'
            }
        }
        [IO.File]::Move($iso, $OutFile)
        return $digest
    } finally {
        if ($running -and -not $process.HasExited) {
            $process.Kill()
            $process.WaitForExit()
        }
        $process.Dispose()
        # Only remove outputs of this invocation. Never recursively delete a user path.
        foreach ($path in $files) { [IO.File]::Delete($path) }
        if ([IO.File]::Exists($iso)) { [IO.File]::Delete($iso) }
        [IO.Directory]::Delete($stage, $false)
    }
}

function New-IsolationImage {
    [CmdletBinding(DefaultParameterSetName='Node')]
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$Cache,
        [Parameter(Mandatory)][string]$Work,
        [Parameter(Mandatory)][string]$OutFile,
        [Parameter(Mandatory,ParameterSetName='Demo')][switch]$Demo,
        [Parameter(Mandatory,ParameterSetName='Node')][Security.SecureString]$NodeUri,
        [Parameter(Mandatory,ParameterSetName='Node')][string]$Wan,
        [Parameter(Mandatory,ParameterSetName='Node')][string]$Lan,
        [Parameter(Mandatory,ParameterSetName='Node')][string]$Client,
        [Parameter(Mandatory,ParameterSetName='Node')][string]$Subnet
    )
    if ($Demo) {
        Invoke-IsolationImageBuild $SourceRoot $Cache $Work $OutFile -Mode Demo
    } else {
        if ($null -eq $NodeUri) { throw '请在本机输入节点。' }
        $network = @{wan=$Wan; lan=$Lan; client=$Client; subnet=$Subnet}
        Invoke-IsolationImageBuild $SourceRoot $Cache $Work $OutFile -Mode Node -NodeUri $NodeUri -Network $network
    }
}

function New-IsolationToolsImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$Cache,
        [Parameter(Mandatory)][string]$Work,
        [Parameter(Mandatory)][string]$OutFile,
        [ValidateRange(0,999)][int]$ImageIndex=0
    )
    Invoke-IsolationImageBuild $SourceRoot $Cache $Work $OutFile -Mode Tools -ImageIndex $ImageIndex
}

function Export-IsolationDisplayDriver([string]$Inf,[string]$OutDir) {
    if ($Inf -notmatch '\Aoem[0-9]{1,8}\.inf\z') { throw '无法确认签名显示驱动对应的 INF。请使用不附带驱动的 GPU 模式。' }
    $null=New-Item -ItemType Directory -Path $OutDir -ErrorAction Stop
    # Export exactly the previously matched display package. Never run an installer on the host.
    $null=& "$env:SystemRoot\System32\pnputil.exe" /export-driver $Inf $OutDir 2>&1
    if ($LASTEXITCODE -ne 0) { throw '指定的显示驱动无法导出。可改选 GPU，仅连接适配器。' }
}

function New-IsolationGpuMedia {
    param([string]$SourceRoot,[string]$HomeDir,$Paths,$Card,[switch]$BundleLocalDriver)
    if ($BundleLocalDriver -and -not $Card.Inf) { throw '无法识别唯一的本机签名驱动包，请选择 GPU。' }
    $id=[guid]::NewGuid().ToString('N')
    $staging=Join-Path $Paths.Dir ('gpu-source-'+$id)
    $out=Join-Path $Paths.Dir ('GPU-'+$id+'.iso')
    Assert-LocalPath $staging
    Assert-LocalPath $out
    $cache=Join-Path $HomeDir 'cache'
    Get-IsolationDependencies -SourceRoot $SourceRoot -Cache $cache
    if ($BundleLocalDriver -and [IO.DriveInfo]::new([IO.Path]::GetPathRoot($HomeDir)).AvailableFreeSpace -lt 8GB) {
        throw '准备本地驱动光盘需要更多临时空间。请预留 8 GiB 再试，或输入 GPU 只连接分区。'
    }
    $null=New-Item -ItemType Directory -Path $staging -ErrorAction Stop
    $profile=[ordered]@{
        Schema=1; VendorId=$Card.VendorId; DeviceId=$Card.DeviceId
        Model=$Card.Model; Driver=$Card.Driver; Package=[bool]$BundleLocalDriver
    }
    [IO.File]::WriteAllText((Join-Path $staging 'profile.json'),($profile | ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
    if ($BundleLocalDriver) {
        Write-Host '正在导出本机匹配的显示驱动。私有介质和导出目录仅供本次测试，禁止上传。'
        Export-IsolationDisplayDriver $Card.Inf (Join-Path $staging 'package')
    }
    $sha=Invoke-IsolationImageBuild -SourceRoot $SourceRoot -Cache $cache -Work $Paths.Dir -OutFile $out -Mode Gpu -GpuSource $staging
    [pscustomobject]@{ Id=$id; Hash=$sha }
}
