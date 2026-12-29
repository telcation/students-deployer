# hosts-switch.ps1（Windows の hosts で、telcation.f5.si をバックアップサーバーか本番サーバーに向ける。管理者の PowerShell で実行）
#
# 使い方:
#   .\hosts-switch.ps1 -To backup    昇格したとき（192.168.3.201）
#   .\hosts-switch.ps1 -To prod      切り戻したとき（192.168.3.200）
#   .\hosts-switch.ps1 -Show       いまの向き先を見るだけ
#
# Windows は hosts で telcation.f5.si を LAN の本番サーバーに向けている（もとから 22 行目）。
# 昇格したら、ここもバックアップサーバーに向けないと、Windows からは止まった本番サーバーを見に行ってしまう。
param(
    [ValidateSet("backup", "prod")][string]$To,
    [switch]$Show
)
$H = "C:\Windows\System32\drivers\etc\hosts"
$Name = "telcation.f5.si"
$IP = @{ backup = "192.168.3.201"; prod = "192.168.3.200" }

function Show-Current {
    Select-String -Path $H -Pattern "\s$([regex]::Escape($Name))(\s|$)" | ForEach-Object { "hosts {0}: {1}" -f $_.LineNumber, $_.Line }
    Resolve-DnsName $Name -Type A -ErrorAction SilentlyContinue | Select-Object Name, IPAddress | Format-Table -AutoSize | Out-String | Write-Host
}

if ($Show -or -not $To) { Show-Current; exit 0 }

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { Write-Host "管理者の PowerShell で実行してください"; exit 2 }

$lines = Get-Content $H
$hit = @()
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match "^\s*192\.168\.3\.20[01]\s+$([regex]::Escape($Name))(\s|$)") { $hit += $i }
}
if ($hit.Count -ne 1) {
    Write-Host ("{0} の行が {1} 行ある（1 行のはず）。何も変えていません" -f $Name, $hit.Count)
    Show-Current; exit 1
}
$i = $hit[0]
$new = "{0} {1}" -f $IP[$To], $Name
if ($lines[$i] -eq $new) { Write-Host ("すでに {0}（{1}）を向いている" -f $To, $IP[$To]) }
else {
    Copy-Item $H "$H.bak-hosts-switch" -Force
    $lines[$i] = $new
    Set-Content -Path $H -Value $lines -Encoding ascii
    Write-Host ("{0} 行目を {1}（{2}）に変えた（控え: {3}.bak-hosts-switch）" -f ($i + 1), $To, $IP[$To], $H)
}
ipconfig /flushdns | Out-Null
Show-Current
Write-Host "Chrome は chrome://net-internals/#dns の「Clear host cache」も押す"
