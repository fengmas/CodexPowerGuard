# PowerGuard

一个面向 Windows 笔记本的晚间自动关机与电源守护工具。它会在校园网断网前使用
Windows 正常关机流程关闭电脑，并在关机前发送邮件通知。

当前版本针对“22:00 开始监控、22:58 前关机、23:00 断网”的场景设计，同时处理远程
会话、键鼠空闲和低电量三类情况。默认值都可以在安装时修改。

## 功能

- 22:00 开始晚间监控，22:56 显示最终倒计时，22:58 前正常关机。
- 检测到远程控制会话时，不依赖本机键鼠输入，在断网前关机。
- 没有远程会话且键鼠连续空闲 60 分钟时，提示后关机。
- 使用电池、电量低于 20%、且键鼠连续空闲 60 分钟时，提示后关机。
- 低电量规则优先处理，避免电池继续掉到危险区间。
- 弹窗可以明确点击“取消关机”；空闲类提示下重新操作键鼠也会取消。
- 锁屏或登录界面无人值守时，由 SYSTEM 级任务保持唤醒并在断网前兜底关机。
- 关机前通过 SMTP 发送邮件；邮件失败不会阻塞本地关机。
- 使用 `shutdown.exe /s /t`，不使用 `/f`，让应用走正常保存和关闭流程。
- 自动睡眠默认关闭（交流、电池均为 0），屏幕关闭和手动睡眠不受影响。

## 不再每五分钟启动命令行

电池守护在登录时启动一次并常驻后台，通过 Windows 的电源接入、断开和电池状态变化
事件唤醒，不创建新的命令行窗口。

- 常规状态最多 15 分钟做一次内部健康兜底。
- 只有已低电量、正在等待键鼠空闲满 60 分钟时，才做最长为 5 分钟的内部等待。
- 启动器是 `wscript.exe` + VBS，PowerShell 守护进程的主窗口句柄为 `0`。
- 单实例互斥锁防止重复判断；安装器会先通知旧守护正常退出，再启动新实例。

## 规则优先级

1. 电量低于阈值且已断开电源、键鼠空闲达到阈值：低电量关机。
2. 检测到远程控制：22:56 最终提示，22:58 前关机。
3. 无人登录：SYSTEM 兜底在断网前发送邮件并正常关机。
4. 无远程且键鼠空闲 60 分钟：提示后关机。
5. 到达 22:56：无论前面是否满足，进入最终可取消提示。

“无动作”只指本机键盘和鼠标输入。远程软件已安装、服务常驻或云端心跳连接，不等于
正在被远程控制。UDP 中继、加密画面和静默串流无法保证零漏判，因此程序始终保留
22:56 的固定截止兜底。

## 系统要求

- Windows 10 或 Windows 11。
- Windows PowerShell 5.1。
- 管理员权限。
- 笔记本电池可选；没有电池时，低电量规则自动跳过。
- 邮件通知可选，但建议配置，以便关机前收到记录。

## 安装

在管理员 PowerShell 中进入项目目录，运行：

```powershell
.\Install-AutoShutdown.ps1
```

默认安装到 `C:\ProgramData\CodexAutoShutdown`，创建五个计划任务：

- `Codex-AutoShutdown-Evening`：每天 22:00 开始晚间监控。
- `Codex-AutoShutdown-Cutoff`：22:56 独立兜底，防止主监控未运行。
- `Codex-AutoShutdown-Battery`：登录时启动的事件驱动电池守护。
- `Codex-AutoShutdown-KeepAwake`：SYSTEM 权限，22:00–22:58 防止系统提前睡眠。
- `Codex-AutoShutdown-SystemGuard`：SYSTEM 权限，无人登录时兜底关机。

安装器会先检查 PowerShell 语法、关闭自动睡眠、保存原始电源设置，并清理旧版本任务。

### 修改时间或阈值

```powershell
.\Install-AutoShutdown.ps1 `
  -StartTime '22:00' `
  -CutoffTime '22:58' `
  -IdleMinutes 60 `
  -LowBatteryPercent 20 `
  -CountdownSeconds 60
```

`-StartTime` 是晚间监控窗口开始时间，`-CutoffTime` 是断网前必须完成关机的时刻。
`-IdleMinutes` 是连续无键鼠输入的阈值，`-LowBatteryPercent` 是低电量百分比阈值。

## 邮件通知

先运行交互式配置向导：

```powershell
& "C:\ProgramData\CodexAutoShutdown\Setup-EmailNotification.ps1"
```

向导会要求发件邮箱、收件邮箱和 SMTP 授权码。授权码输入时不显示，也不会写入脚本、
仓库或普通配置文件。

配置保存位置：

- `C:\ProgramData\CodexAutoShutdown\config.json`：SMTP 地址、端口、发件人和收件人。
- Windows 凭据管理器：当前用户的 SMTP 授权码。
- `email-secret.dat`：机器级 DPAPI 加密副本，供 SYSTEM 任务读取，仅允许 SYSTEM
  和管理员访问。

支持的默认 SMTP 设置：

| 邮箱 | 服务器 | 端口 | 加密 |
| --- | --- | --- | --- |
| 163 | `smtp.163.com` | 465 | 隐式 TLS |
| 126 | `smtp.126.com` | 465 | 隐式 TLS |
| QQ / Foxmail | `smtp.qq.com` | 465 | 隐式 TLS |
| Gmail | `smtp.gmail.com` | 587 | STARTTLS |
| Outlook / Hotmail / Live | `smtp.office365.com` | 587 | STARTTLS |

QQ、163、126 使用的是“SMTP 授权码”，不是网页登录密码。第一次配置后请检查收件箱、
垃圾邮件和广告邮件，并把发件人加入白名单。

发送测试邮件：

```powershell
& "C:\ProgramData\CodexAutoShutdown\AutoShutdown.ps1" -SendTestEmail
```

邮件成功只表示 SMTP 服务器接收，不保证对方立即看到。邮件失败会写入日志，但不会
阻止本地正常关机。

## 检查状态

```powershell
& "C:\ProgramData\CodexAutoShutdown\AutoShutdown.ps1" -Status
& "C:\ProgramData\CodexAutoShutdown\AutoShutdown.ps1" -SelfTest
schtasks /Query /TN Codex-AutoShutdown-Battery /V /FO LIST
Get-Content "C:\ProgramData\CodexAutoShutdown\logs\auto-shutdown.log" -Tail 50
```

`-Status` 显示当前键鼠空闲时间、远程判断、电池状态、邮件配置和下次任务时间。

检查电池守护是否只有一个实例：

```powershell
Get-CimInstance Win32_Process |
  Where-Object CommandLine -Match 'AutoShutdown.ps1.*-BatteryGuard' |
  Select-Object ProcessId, Name, CommandLine
```

测试弹窗但绝不关机：

```powershell
& "C:\ProgramData\CodexAutoShutdown\AutoShutdown.ps1" `
  -TestPopup -IgnoreInputForTest -CountdownSeconds 10
```

## 卸载

保留日志和邮件配置：

```powershell
.\Uninstall-AutoShutdown.ps1 -KeepConfiguration
```

完全移除计划任务和安装目录：

```powershell
.\Uninstall-AutoShutdown.ps1
```

卸载器默认恢复安装前的自动睡眠和唤醒定时器设置。如果希望保留当前电源设置：

```powershell
.\Uninstall-AutoShutdown.ps1 -KeepPowerSettings
```

## 常见问题

### 为什么仍然看到电源相关进程？

正常情况下只会看到一个 `wscript.exe` 和一个无窗口的 `powershell.exe` 守护进程。
它们不会每五分钟重新创建，也不会弹出命令行窗口。

### 锁屏后为什么没有按计划运行？

`Codex-AutoShutdown-KeepAwake` 会以 SYSTEM 权限覆盖 22:00–22:58，阻止自动睡眠。
如果系统仍进入睡眠，请检查电源策略、厂商电源管理软件和任务计划程序中的任务状态。

### 为什么远程软件已安装但没有判定为远程？

程序判断的是“正在被远程控制”的证据，例如活动 RDP、已建立的远程连接、远程进程持续
传输数据或 UU 串流日志增长。仅安装软件或保持服务常驻不算远程控制。

### 关机时应用没有保存怎么办？

程序调用 `shutdown.exe /s /t`，不使用 `/f`，会请求应用正常保存和关闭。如果某个应用
阻止关机，Windows 会按系统策略处理；建议提前测试自己的关键应用。

### 邮件发送失败会阻止关机吗？

不会。邮件是告警通道，本地关机保护优先。失败原因会记录在
`C:\ProgramData\CodexAutoShutdown\logs\auto-shutdown.log`。

## 安全

- 不要把 SMTP 授权码、`config.json`、`email-secret.dat` 或日志提交到仓库。
- 不要在命令行参数中传递明文授权码。
- 不要关闭 TLS 证书校验。
- 授权码泄露后，立即在邮箱后台撤销并重新生成。
- 本项目只处理本机计划关机，不包含远程控制、持久化后门或绕过系统安全机制的功能。

## 文件

- `AutoShutdown.ps1`：晚间监控、电池守护、远程检测、弹窗和正常关机。
- `EmailNotification.ps1`：SMTP、TLS、凭据管理和邮件发送。
- `Configure-EmailNotification.ps1`：保存邮件配置并发送测试邮件。
- `Setup-EmailNotification.ps1`：交互式邮件配置向导。
- `Install-AutoShutdown.ps1`：安装五个计划任务并保存原始电源设置。
- `Start-AutoShutdown.vbs`：无控制台窗口地启动 PowerShell 守护进程。
- `Uninstall-AutoShutdown.ps1`：移除任务、恢复电源设置并清理安装目录。

## 许可

MIT License。详见 [LICENSE](LICENSE)。
