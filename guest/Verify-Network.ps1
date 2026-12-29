#requires -Version 5.1
[CmdletBinding()]
param([switch]$Online)

# Safe to dot-source for offline tests. All device access is below the opt-in gate.
function Get-GuestLink {
    $computer = Get-CimInstance -ClassName Win32_ComputerSystem
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    if ($computer.Manufacturer -ne 'Microsoft Corporation' -or $computer.Model -ne 'Virtual Machine' -or
        [int]$os.BuildNumber -lt 22000 -or $os.ProductType -ne 1) { throw 'guest' }

    $nic = @(Get-NetAdapter)
    if ($nic.Count -ne 1 -or $nic[0].Status -ne 'Up') { throw 'adapter' }
    $index = $nic[0].ifIndex
    $driver = Get-CimInstance -ClassName Win32_NetworkAdapter -Filter "InterfaceIndex=$index"
    if ($driver.ServiceName -ne 'netvsc') { throw 'driver' }
    $ipv4 = @(Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv4)
    if ($ipv4.Count -ne 1 -or $ipv4[0].AddressState -ne 'Preferred' -or $ipv4[0].PrefixLength -ne 24 -or
        $ipv4[0].PrefixOrigin -ne 'Dhcp' -or -not (Test-GuestIPv4 $ipv4[0].IPAddress) -or
        $ipv4[0].IPAddress -notmatch '^10\.\d{1,3}\.\d{1,3}\.10$') { throw 'lan' }
    $router = $ipv4[0].IPAddress -replace '\.10$', '.1'
    $defaults = @(Get-NetRoute -PolicyStore ActiveStore | Where-Object { $_.DestinationPrefix -in '0.0.0.0/0','::/0' })
    if ($defaults.Count -ne 1 -or $defaults[0].InterfaceIndex -ne $index -or
        $defaults[0].NextHop -ne $router -or $defaults[0].DestinationPrefix -ne '0.0.0.0/0') { throw 'route' }
    return "$($nic[0].InterfaceGuid)/$router"
}

function Test-GuestIPv4([string]$Value) {
    [Net.IPAddress]$parsed = $null
    return ($Value -cmatch '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' -and
        [Net.IPAddress]::TryParse($Value, [ref]$parsed) -and $parsed.ToString() -ceq $Value)
}

function Read-GuestEgress {
    $secret = Read-Host '输入独立确认的预期出口 IPv4，多个用英文逗号分隔，输入隐藏' -AsSecureString
    $ptr = [IntPtr]::Zero
    try {
        $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
        $values = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr).Split(',')
        foreach ($value in $values) {
            if (-not (Test-GuestIPv4 $value.Trim())) { throw 'format' }
        }
        foreach ($value in $values) { $value.Trim() }
    } finally {
        if ($ptr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
        if ($secret) { $secret.Dispose() }
    }
}

function Read-GuestDnsName([byte[]]$Data, [ref]$Offset) {
    # Decode a bounded DNS name. Only backward pointers are valid, including in CNAMEs.
    $cursor = $Offset.Value
    $jumped = $false
    $labels = @()
    $wire = 1
    for ($steps = 0; $steps -lt 160; $steps++) {
        if ($cursor -ge $Data.Length) { throw 'dns' }
        $length = [int]$Data[$cursor]
        if ($length -ge 192) {
            if (($cursor + 1) -ge $Data.Length) { throw 'dns' }
            $target = 256 * ($length -band 63) + $Data[$cursor+1]
            if ($target -lt 12 -or $target -ge $cursor) { throw 'dns' }
            if (-not $jumped) { $Offset.Value = $cursor + 2 }
            $jumped = $true
            $cursor = $target
            continue
        }
        $cursor++
        if ($length -eq 0) {
            if (-not $jumped) { $Offset.Value = $cursor }
            if (-not $labels.Count) { throw 'dns' }
            return ($labels -join '.')
        }
        $wire += $length + 1
        if ($wire -gt 255 -or $length -gt 63 -or ($cursor + $length) -gt $Data.Length) { throw 'dns' }
        $label = [Text.Encoding]::ASCII.GetString($Data, $cursor, $length)
        if ($label -cnotmatch '\A[A-Za-z0-9_-]+\z') { throw 'dns' }
        $labels += $label
        $cursor += $length
    }
    throw 'dns'
}

function Get-GuestDnsResult([byte[]]$Request, [byte[]]$Reply) {
    if ($Request.Length -lt 17 -or $Reply.Length -lt $Request.Length -or
        $Reply[0] -ne $Request[0] -or $Reply[1] -ne $Request[1] -or
        ($Reply[2] -band 0xFE) -ne 0x80 -or ($Reply[3] -band 0x4F) -ne 0 -or
        $Reply[4] -ne 0 -or $Reply[5] -ne 1) { return 'unknown' }
    for ($i = 12; $i -lt $Request.Length; $i++) {
        if ($Request[$i] -ne $Reply[$i]) { return 'unknown' }
    }
    # Require an IN A RR for the queried name or its CNAME chain.
    # An unrelated answer or malformed trailing record does not count.
    try {
        $offset = 12
        $name = Read-GuestDnsName $Reply ([ref]$offset)
        if ($offset + 4 -ne $Request.Length) { return 'unknown' }
        $offset = $Request.Length
        $count = 256 * [int]$Reply[6] + $Reply[7]
        $found = $false
        for ($a = 0; $a -lt $count; $a++) {
            $owner = Read-GuestDnsName $Reply ([ref]$offset)
            if ($offset + 10 -gt $Reply.Length) { return 'unknown' }
            $kind = 256 * [int]$Reply[$offset] + $Reply[$offset+1]
            $class = 256 * [int]$Reply[$offset+2] + $Reply[$offset+3]
            $size = 256 * [int]$Reply[$offset+8] + $Reply[$offset+9]
            $offset += 10
            $end = $offset + $size
            if ($end -gt $Reply.Length) { return 'unknown' }
            if ($class -eq 1 -and $owner -eq $name) {
                if ($kind -eq 1) {
                    if ($size -ne 4) { return 'unknown' }
                    $found = $true
                } elseif ($kind -eq 5) {
                    if ($found) { return 'unknown' }
                    $name = Read-GuestDnsName $Reply ([ref]$offset)
                    if ($offset -ne $end) { return 'unknown' }
                }
            }
            $offset = $end
        }
        if ($found) { return 'answer' }
    } catch { return 'unknown' }
    return 'unknown'
}

function Invoke-GuestDns {
    # Send an A query directly over UDP. Do not reuse the Windows DNS cache.
    [byte[]]$query = @((Get-Random -Maximum 256), (Get-Random -Maximum 256), 1,0,0,1,0,0,0,0,0,0)
    foreach ($label in 'api','ipify','org') {
        $query += [byte]$label.Length
        $query += [Text.Encoding]::ASCII.GetBytes($label)
    }
    $query += [byte[]]@(0,0,1,0,1)
    $client = [Net.Sockets.UdpClient]::new()
    try {
        $client.Client.ReceiveTimeout = 4000
        $server = [Net.IPEndPoint]::new([Net.IPAddress]::Parse('1.1.1.1'),53)
        $client.Connect($server)
        [void]$client.Send($query, $query.Length)
        try {
            $reply = $client.Receive([ref]$server)
        } catch {
            $cause = $_.Exception.GetBaseException()
            if ($cause -is [Net.Sockets.SocketException] -and $cause.SocketErrorCode -eq 'TimedOut') {
                return 'silent'
            }
            return 'unknown'
        }
        return Get-GuestDnsResult $query $reply
    } finally { $client.Close() }
}

function Get-GuestHttpsResult([bool]$Pinned, [string[]]$Expected, [int]$Code, [string[]]$Lines) {
    if (-not $Lines -or $Lines[-1] -notmatch '^__probe__([0-9]{3})/([0-9]+[.,][0-9]+)$') {
        return 'unknown'
    }
    $http = $Matches[1]
    $tls = $Matches[2] -notmatch '^0[.,]0+$'
    if ($http -eq '000' -and -not $tls) {
        if ($Code -in 7,28 -or ($Code -eq 6 -and -not $Pinned)) { return 'silent' }
        return 'unknown'
    }
    if ($Code -ne 0 -or $http -ne '200' -or -not $tls) { return 'reachable' }
    if ($Lines.Count -lt 2) { return 'reachable' }
    $body = @($Lines[0..($Lines.Count-2)])
    if ($Pinned) {
        $body = @($body | Where-Object { $_ -cmatch '^ip=' } | ForEach-Object { $_.Substring(3) })
    }
    if ($body.Count -ne 1 -or -not (Test-GuestIPv4 $body[0])) { return 'reachable' }
    if ($body[0] -in $Expected) { return 'match' }
    return 'mismatch'
}

function Invoke-GuestHttps([bool]$Pinned, [string[]]$Expected) {
    $PSNativeCommandUseErrorActionPreference = $false
    $options = @('--disable','--silent','--ipv4','--noproxy','*','--connect-timeout','6',
        '--max-time','10','--max-filesize','16384','--write-out','\n__probe__%{http_code}/%{time_appconnect}')
    if ($Pinned) {
        # Keep TLS and hostname verification, but take DNS out of this request.
        $options += @('--resolve','one.one.one.one:443:1.1.1.1','https://one.one.one.one/cdn-cgi/trace')
    } else {
        $options += 'https://api.ipify.org/'
    }
    $response = @(& "$env:SystemRoot\System32\curl.exe" @options 2>$null)
    return Get-GuestHttpsResult $Pinned $Expected $LASTEXITCODE $response
}

function Invoke-GuestRound([string]$Link, [string[]]$Expected, [bool]$Interrupted) {
    if ((Get-GuestLink) -ne $Link) { throw 'topology' }
    $dns = Invoke-GuestDns
    $web = Invoke-GuestHttps $false $Expected
    $direct = Invoke-GuestHttps $true $Expected
    if ((Get-GuestLink) -ne $Link) { throw 'topology' }
    Write-Host "UDP DNS=$dns  HTTPS=$web  固定地址 HTTPS=$direct"
    if ($Interrupted) {
        return ($dns -eq 'silent' -and $web -eq 'silent' -and $direct -eq 'silent')
    }
    return ($dns -eq 'answer' -and $web -eq 'match' -and $direct -eq 'match')
}

function Invoke-GuestVerification {
    $ErrorActionPreference = 'Stop'
    $interruptionFailed = $false
    $sampling = $false
    try {
        $link = Get-GuestLink
        Write-Host '仅限本人获准测试的 Windows 来宾。将向 ipify 和 Cloudflare 查询出口及 DNS。'
        Write-Host '如果隔离失效，服务方可能看到真实出口。请先准备另一个能独立停用并恢复测试节点的终端。'
        if ((Read-Host '确认在测试来宾内并同意联网，输入 START') -cne 'START') { return 2 }
        $expected = @(Read-GuestEgress)
        if (-not $expected.Count) { return 2 }
        Write-Host '1/3  检查正常出口'
        if (-not (Invoke-GuestRound $link $expected $false)) {
            Write-Host '基线未通过。请先排查出口、服务可用性和 DNS，暂时不要中断节点。'
            return 4
        }
        Write-Host '2/3  只中断获准测试的远端节点。保持网关和上联正常，两台虚拟机都要运行。'
        Write-Host '即使测试中途退出，也请自行恢复该节点。'
        try {
            if ((Read-Host '确认节点已中断、上联仍通后输入 DOWN') -cne 'DOWN') { return 2 }
            $sampling = $true
            foreach ($round in 1,2) {
                if (-not (Invoke-GuestRound $link $expected $true)) {
                    $interruptionFailed = $true
                    Write-Host '断链验收未通过。有响应或结果不明确，立即停止敏感操作。恢复节点不会清除此告警。'
                }
                if ($round -eq 1) { Start-Sleep -Seconds 5 }
            }
            $sampling = $false
        } finally { Write-Host '请现在恢复远端测试节点，确保网关和上联仍正常。' }
        if ((Read-Host '确认恢复后输入 UP') -cne 'UP') {
            if ($interruptionFailed) { return 4 }
            return 2
        }
        Write-Host '3/3  复核恢复后的出口'
        $restored = Invoke-GuestRound $link $expected $false
        if ($interruptionFailed -or -not $restored) {
            Write-Host '验收未通过。若断链期间仍有响应，立即停止在来宾中处理敏感数据，复核出口与上联证据。'
            return 4
        }
        Write-Host '三阶段采样符合预期。还需独立核实上联持续可用、节点确实中断和宿主机出口。'
        return 0
    } catch {
        if ($sampling -or $interruptionFailed) {
            Write-Host '断链验收未通过。检测发生异常，立即停止敏感操作，并检查测试节点已恢复。'
            return 4
        }
        Write-Host '已停止。请检查来宾型号、单网卡、默认路由、系统 curl 和输入格式。测试如已中断节点，请恢复。'
        return 3
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }
if (-not $Online) {
    Write-Output '未执行检测。请先阅读验收说明，仅在获准测试的 Windows 来宾中使用 -Online。'
    exit 2
}
exit (Invoke-GuestVerification)
