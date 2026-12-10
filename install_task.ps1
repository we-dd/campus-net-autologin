<#
注册"校园网自动认证"计划任务。

设计取舍：不做常驻进程，而是每隔一段时间把脚本拉起一次、跑完就退出。
  * 崩了不用管，下一次触发自动重来
  * 改代码立即生效，不需要重启任何东西
  * 不需要处理"开机时网络还没就绪"

四个触发器：登录 Windows 时、每隔几分钟一次、网络状态变化时、从睡眠唤醒时。

间隔短是为了"网一掉就尽快恢复"，但登录失败后脚本自己会退避
（见 config.json 的 retry_backoff_minutes），不会因为轮询快就把
登录请求打密 —— 打太密会被学校的风控锁账号。

用 pythonw.exe 而不是 python.exe：前者不弹黑色控制台窗口。
（代价是看不到控制台输出，但日志本来就会写进 campus-net.log。）

用法（普通权限即可，不需要管理员）：
  powershell -ExecutionPolicy Bypass -File install_task.ps1

⚠️ 本文件必须保存为「UTF-8 带 BOM」。
   Windows PowerShell 5.1 读无 BOM 的 .ps1 时会按系统 ANSI（中文机器上是 GBK）解码，
   里面的中文会被解错，进而把语法搞崩，报 "意外的标记" 之类看不懂的错。
   如果你编辑过这个文件，确认一下 BOM 还在：
     python -c "print(open('install_task.ps1','rb').read().startswith(b'\xef\xbb\xbf'))"
   打印 False 的话补上：
     python -c "p='install_task.ps1'; d=open(p,'rb').read(); open(p,'wb').write(b'\xef\xbb\xbf'+d)"
#>

$ErrorActionPreference = "Stop"

$TaskName   = "CampusNetAutoLogin"
$EveryMins  = 5
$TimeLimitM = 10      # 单次执行上限。登录最慢可能要一分钟，留足余量
$Root       = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script     = Join-Path $Root "login.py"

if (-not (Test-Path $Script)) { throw "找不到 login.py: $Script" }

# 找 pythonw.exe（和 python.exe 同目录）
$PyExe = (Get-Command python.exe -ErrorAction SilentlyContinue).Source
if (-not $PyExe) { throw "PATH 里找不到 python.exe，请先确认 Python 装好了" }
$PyW = Join-Path (Split-Path -Parent $PyExe) "pythonw.exe"
if (Test-Path $PyW) { $Python = $PyW } else { $Python = $PyExe }

$User = "$env:USERDOMAIN\$env:USERNAME"

Write-Host "解释器 : $Python"
Write-Host "脚本   : $Script"
Write-Host "工作目录: $Root"
Write-Host "运行身份: $User"
Write-Host ""

# 已存在就先删掉，避免重复注册
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "已移除旧的同名任务"
}

$Action = New-ScheduledTaskAction `
    -Execute $Python `
    -Argument "`"$Script`" --check" `
    -WorkingDirectory $Root

# 触发器 1：登录时
$T1 = New-ScheduledTaskTrigger -AtLogOn -User $User

# 触发器 2：从现在起 2 分钟后开始，每 $EveryMins 分钟一次。
# 故意不写 -RepetitionDuration：不指定持续时间的重复就是无限重复。
# （写 [TimeSpan]::MaxValue 会被计划任务拒绝，说持续时间超出范围。）
$T2 = New-ScheduledTaskTrigger `
    -Once `
    -At (Get-Date).AddMinutes(2) `
    -RepetitionInterval (New-TimeSpan -Minutes $EveryMins)

# 触发器 3：网络状态一变就立刻跑一次。
# PowerShell 5.1 没有对应的事件触发器 cmdlet，得用 CIM 手工构造。
#
# 订阅两个事件：
#   10000「网络已连接」   —— 开机 / 插网线后网卡一就绪就检查
#   4004 「网络状态变化」 —— **被校园网踢下线也走这条**
#
# 4004 是 2026-12-10 补上的。原来只订阅 10000，并在注释里断言"AC 踢人不发事件、
# 只能靠轮询兜住"——实测这句话是错的：那天 14:07:37 掉线时 Windows 明明打了
# 一条 4004（New Internet Connection Profile: false），只是没人订阅，于是脚本
# 只能等 5 分钟的定时器，而用户 2 分钟后自己手动登上去了。
# 代价很小：最近 7 天 4004 平均每天 18 次，在线时每次检查只要 0.6 秒。
$evtClass = Get-CimClass -Namespace root/Microsoft/Windows/TaskScheduler `
    -ClassName MSFT_TaskEventTrigger
$T3 = New-CimInstance -CimClass $evtClass -ClientOnly
$T3.Enabled = $true
$T3.Subscription = '<QueryList><Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"><Select Path="Microsoft-Windows-NetworkProfile/Operational">*[System[(EventID=10000 or EventID=4004)]]</Select></Query></QueryList>'
$T3.Delay = 'PT10S'

# 触发器 4：从睡眠唤醒时立刻跑一次。
# 睡眠期间计划任务不会执行，醒来后网络往往是断的 —— 这条让它一睁眼就检查。
# 用 Power-Troubleshooter 的 ID=1（"系统已从睡眠中恢复"），实测可靠。
# 注意：这里的 Delay 是 0（不延迟），因为刚唤醒时网卡可能还没就绪，
# 跑早了会判成"门户不可达"而跳过；但下一轮的 5 分钟轮询会兜住，
# 而且网络变化事件也会再触发一次。宁可早跑一次也不要漏。
$T4 = New-CimInstance -CimClass $evtClass -ClientOnly
$T4.Enabled = $true
$T4.Subscription = '<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[Provider[@Name="Microsoft-Windows-Power-Troubleshooter"] and EventID=1]]</Select></Query></QueryList>'

$Settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Minutes $TimeLimitM) `
    -MultipleInstances IgnoreNew

# LogonType Interactive：必须用交互式身份，否则 Chrome 无法显示窗口
$Principal = New-ScheduledTaskPrincipal `
    -UserId $User `
    -LogonType Interactive `
    -RunLevel Limited

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $Action `
    -Trigger @($T1, $T2, $T3, $T4) `
    -Settings $Settings `
    -Principal $Principal `
    -Description "校园网自动认证：定时探测，未认证时自动用浏览器登录。日志见 campus-net.log" | Out-Null

Write-Host "已注册计划任务: $TaskName"
Write-Host ""
Write-Host "触发器: 登录时 + 每 $EveryMins 分钟 + 网络状态变化时 + 从睡眠唤醒时"
Write-Host "查看:   schtasks /Query /TN $TaskName /V /FO LIST"
Write-Host "手动跑: schtasks /Run /TN $TaskName"
Write-Host "删除:   powershell -ExecutionPolicy Bypass -File uninstall_task.ps1"
Write-Host ""
Write-Host "注意: 任务以交互式身份运行，所以只在【已登录】状态下才会触发。"
Write-Host "      也就是开机后需要先进入桌面，浏览器才弹得出来。"
