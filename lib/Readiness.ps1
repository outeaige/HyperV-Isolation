# Only the virtual gateway's COM1 is used. No listener, IP probe or untrusted console output.
function Get-IsolationPipePath($Record) {
    if ($Record.Run -cnotmatch '\A[a-f0-9]{32}\z') { throw '网关串口标识无效。' }
    '\\.\pipe\HVI-' + $Record.Run
}

function Read-IsolationSignal($State,[string]$Chunk,[long]$Milliseconds) {
    $lines = ($State.Partial + $Chunk).Split([char]10)
    $State.Partial = $lines[-1]
    if ($State.Partial.Length -gt 64) { throw '网关信号过长。请检查串口设置。' }
    for ($i=0; $i -lt ($lines.Length-1); $i++) {
        $line = $lines[$i].TrimEnd([char]13)
        if ($line -ceq 'HVI1 READY') {
            $State.Last = 'READY'
            if ($State.Since -lt 0 -or ($Milliseconds - $State.Since) -gt 12000) {
                $State.Since = $Milliseconds
                $State.Stable = $false
            } elseif (($Milliseconds - $State.Since) -ge 2000) { $State.Stable = $true }
        } else {
            $State.Since = -1
            $State.Stable = $false
            if ($line -ceq 'HVI1 WAIT DHCP') { $State.Last = 'DHCP' }
            elseif ($line -ceq 'HVI1 DOWN') { $State.Last = 'DOWN' }
            elseif ($line -cmatch '\AHVI1 BLOCKED (OFFLINE_DEMO|MODULES|FIREWALL|WAN|LAN|POLICY|CONFIG|DHCP_SERVER|DHCP_CLIENT|SUBNET_CONFLICT|TUNNEL_ROUTE|INTERNAL)\z') {
                $State.Last = $Matches[1]
                throw ('网关已阻止转发。代码 '+$State.Last+'。请按操作手册核查。')
            } else { $State.Last = 'UNKNOWN' }
        }
    }
}

function Wait-IsolationGateway($Record) {
    $pipeName = (Get-IsolationPipePath $Record).Substring(9)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $buffer = [byte[]]::new(512)
    $state = @{Partial='';Since=-1;Stable=$false;Last='NO_SIGNAL'}
    Write-Host '等待网关本地自检连续两次就绪，最长约 150 秒。此步骤无法证明节点实际可用。'
    while ($clock.ElapsedMilliseconds -lt 150000) {
        $pipe = [IO.Pipes.NamedPipeClientStream]::new('.',$pipeName,[IO.Pipes.PipeDirection]::InOut,
            [IO.Pipes.PipeOptions]::Asynchronous,[Security.Principal.TokenImpersonationLevel]::Anonymous)
        try {
            try { $pipe.Connect(1000) }
            catch [TimeoutException] { continue }
            while ($pipe.IsConnected -and $clock.ElapsedMilliseconds -lt 150000) {
                $read = $pipe.ReadAsync($buffer,0,$buffer.Length)
                $timeout = [int][math]::Max(1L,150000L-$clock.ElapsedMilliseconds)
                if (-not $read.Wait($timeout)) { break }
                $size = $read.GetAwaiter().GetResult()
                if (-not $size) { break }
                Read-IsolationSignal $state ([Text.Encoding]::ASCII.GetString($buffer,0,$size)) $clock.ElapsedMilliseconds
                if ($state.Stable -and -not $state.Partial) { return }
            }
        } finally { $pipe.Dispose() }
        $state.Since=-1
        $state.Stable=$false
        $state.Partial=''
        Start-Sleep -Milliseconds 300
    }
    throw ('网关等待超时，未发出本次来宾启动指令。最后状态 '+$state.Last+'。请检查网关控制台、上联 DHCP 和隧道配置。')
}
