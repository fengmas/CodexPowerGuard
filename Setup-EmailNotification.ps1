[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName Microsoft.VisualBasic

$from = [Microsoft.VisualBasic.Interaction]::InputBox(
    '请输入用于发送通知的邮箱地址，例如 name@qq.com。',
    '自动关机邮件通知',
    ''
).Trim()
if (-not $from) {
    throw 'No sender email address was supplied.'
}

$to = [Microsoft.VisualBasic.Interaction]::InputBox(
    '请输入接收通知的邮箱地址。留空则发送到上面的邮箱。',
    '接收通知的邮箱',
    $from
).Trim()
if (-not $to) {
    $to = $from
}

$password = Read-Host '请输入邮箱的 SMTP 授权码或应用专用密码（输入内容不会显示）' -AsSecureString
if (-not $password) {
    throw 'No SMTP password was supplied.'
}

$configureScript = Join-Path $PSScriptRoot 'Configure-EmailNotification.ps1'
& $configureScript -From $from -To $to -Password $password

[Microsoft.VisualBasic.Interaction]::MsgBox(
    '邮件配置已保存，测试邮件已发送。',
    [Microsoft.VisualBasic.MsgBoxStyle]::Information,
    '自动关机邮件通知'
) | Out-Null
