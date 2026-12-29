#requires -Version 5.1
[CmdletBinding()]
param([switch]$Quick)
$ErrorActionPreference='Stop'
Write-Host 'Hyper-V Isolation   |   0.3 测试版 · 仅离线验证' -ForegroundColor Cyan
Write-Host '请先阅读 README，仅在获授权的独立测试机上使用。'
if ($Quick) { $choice='1' } else {
    Write-Host ' 1  首次部署或继续安装        2  检查电脑和显卡'
    Write-Host ' 3  查看部署状态              4  启动并打开来宾'
    Write-Host ' 5  请求正常关机              6  确认 Windows 已装好，卸下安装盘'
    Write-Host ' 7  选显卡、配驱动盘          8  撤回本工具接入的 GPU-P'
    Write-Host ' 9  注销本次虚拟机和私有交换机'
    Write-Host ' 0  安全退出'
    $choice = Read-Host '请选择'
    if ($choice -eq '0') { exit 0 }
    if ($choice -notmatch '^[1-9]$') { exit 2 }
}
$actions = @('Plan','Install','Check','Status','Start','Stop','Finish','GpuOn','GpuOff','Remove')
$action = $actions[[int]$choice]
$opts=@{Action=$action}
if ($action -notin 'Check','Status') { $opts.Apply=$true }
if ($action -eq 'Install') {
    Write-Host '首次部署将按需启用 Hyper-V、下载并校验缺失的公开依赖、只读检查 Windows ISO 副本。'
    Write-Host '会生成含本人节点明文的私有网关 ISO，创建私有交换机和两台虚拟机。启动后可能产生网络流量。'
    Write-Host '自备原版 Windows 11 x64 ISO、授权及获准测试的节点。会优先使用 ISO 目录下唯一的安装镜像。'
    Write-Host '自动选择共享的虚拟处理器，内存按需增减，动态硬盘上限 120 GiB。首次登录后可选实验性 GPU。'
    Write-Host '没有 Windows 安装镜像时，在选盘提示输入 D 打开微软官网。已有部署沿用原配置。'
    Write-Host '若需重启，请保存工作后手动重启，再次双击同一入口。'
    if ((Read-Host '确认在这台测试机上允许上述操作请输入 YES') -cne 'YES') { exit 2 }
    $opts.EnableHyperV=$true
    $opts.Download=$true
    $opts.Automatic=$true
}
if ($action -in 'Install','Start') { $opts.Console=$true }
if ($action -eq 'Finish') {
    if ((Read-Host '已完成首次登录并已关机？输入 DONE 卸下安装光盘') -cne 'DONE') { exit 2 }
    $opts.ConfirmInstalled=$true
}
if ($action -eq 'GpuOn') {
    $opts.InteractiveGpu=$true
    $opts.ExperimentalGpu=$true
}
if ($action -eq 'Remove') {
    Write-Host '将移除本次虚拟机配置和私有交换机。保留 VHDX 仍可能因 vTPM 或加密而无法恢复。'
    if ((Read-Host '已备份整机、恢复密钥并确认注销请输入 REMOVE') -cne 'REMOVE') { exit 2 }
    $opts.ConfirmRemoval=$true
}
$global:LASTEXITCODE=0
try {
    & "$PSScriptRoot\Deploy.ps1" @opts
    $result=$LASTEXITCODE
} catch {
    $result=1
    Write-Host '操作中断。请先查看文档并复核当前状态。' -ForegroundColor Yellow
}
if ($result -eq 10) { Write-Host '保存工作后手动重启，再次双击部署入口即可继续。' }
$null = Read-Host '按回车关闭'
exit $result
