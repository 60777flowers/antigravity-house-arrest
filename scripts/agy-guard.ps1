# Antigravity 出口自检（分段版）
# 用法: powershell -NoProfile -ExecutionPolicy Bypass -File .\agy-guard.ps1
# 说明: 只读。分段给出"物理出口/代理监听/系统代理/内核规则/实际连接链"，避免结论含糊。

$ErrorActionPreference = 'SilentlyContinue'
$curl = "$env:SystemRoot\System32\curl.exe"
$fail = 0
$script:noActivity = $false
function Line($ok, $msg) {
    if ($ok) { "[OK]   $msg" } else { $script:fail++; "[FAIL] $msg" }
}

"=== 1. 系统代理（关=其他应用不经代理；开=经主选择组） ==="
$k = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
"       ProxyEnable = $($k.ProxyEnable)    ProxyServer = $($k.ProxyServer)"

"`n=== 2. 代理监听与 TUN ==="
$listen = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -eq 7890 }
Line ($null -ne $listen) "127.0.0.1:7890 正在监听"
$tun = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceDescription -match 'Meta Tunnel|wintun' -and $_.Status -eq 'Up' })
Line ($tun.Count -gt 0) "TUN 网卡 Up（$($tun.Count) 个）"

"`n=== 3. 默认路由出口（注意：TUN 开启时这也已被内核接管，不等同物理直连） ==="
$raw = & $curl -s --max-time 10 --noproxy '*' https://ipinfo.io/json 2>$null
if ($raw) { $o = $raw | ConvertFrom-Json; "       $($o.ip) / $($o.country) / $($o.org)" }
else { Line $false "物理出口探测失败（curl 10s）" }

"`n=== 4. 内核：TUN / 规则 / 组 ==="
$pipeName = ([System.IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -match 'mihomo' } | Select-Object -First 1) -replace [regex]::Escape('\\.\pipe\'), ''
if (-not $pipeName) { Line $false "找不到 mihomo 管道"; "`n结论：$($fail) 项失败"; exit 1 }
function Get-Bytes($q) {
    $ps = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
    $ps.Connect(5000)
    $hb = [System.Text.Encoding]::UTF8.GetBytes("GET $q HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`n`r`n")
    $ps.Write($hb,0,$hb.Length); $ps.Flush()
    $ms = New-Object System.IO.MemoryStream; $buf = New-Object byte[] 65536
    while (($n = $ps.Read($buf,0,$buf.Length)) -gt 0) { $ms.Write($buf,0,$n) }
    $ps.Dispose(); $ms.ToArray()
}
function Body([byte[]]$all) {
    $he = -1
    for ($i=0; $i -lt $all.Length-3; $i++) { if ($all[$i] -eq 13 -and $all[$i+1] -eq 10 -and $all[$i+2] -eq 13 -and $all[$i+3] -eq 10) { $he = $i+4; break } }
    $hdr = [System.Text.Encoding]::ASCII.GetString($all, 0, $he)
    if ($hdr -match 'chunked') {
        $o = New-Object System.IO.MemoryStream; $pos = $he
        while ($pos -lt $all.Length) {
            $nl = -1; for ($i=$pos; $i -lt $all.Length-1; $i++) { if ($all[$i] -eq 13 -and $all[$i+1] -eq 10) { $nl = $i; break } }
            if ($nl -lt 0) { break }
            $s = [System.Text.Encoding]::ASCII.GetString($all, $pos, $nl-$pos).Trim(); if (-not $s) { break }
            $len = [Convert]::ToInt32($s, 16); if ($len -eq 0) { break }
            $pos = $nl+2; if ($pos+$len -gt $all.Length) { $len = $all.Length-$pos }
            $o.Write($all, $pos, $len); $pos += $len+2
        }
        return [System.Text.Encoding]::UTF8.GetString($o.ToArray())
    }
    return [System.Text.Encoding]::UTF8.GetString($all, $he, $all.Length-$he)
}
$cfg = (Body (Get-Bytes '/configs')) | ConvertFrom-Json
Line ($cfg.tun.enable -eq $true) "内核 tun.enable = $($cfg.tun.enable)   (stack=$($cfg.tun.stack), ipv6=$($cfg.ipv6))"
$rules = (Body (Get-Bytes '/rules')) | ConvertFrom-Json
$firstRule = $rules.rules[0]
Line ($firstRule.type -eq 'ProcessName') "规则总数 $($rules.rules.Count)，第 1 条为 $($firstRule.type) $($firstRule.payload)"
$px = (Body (Get-Bytes '/proxies')) | ConvertFrom-Json
$agy = $px.proxies.'AGY-TW'
$oth = $px.proxies.'AGY-OTHERS'
Line ($null -ne $agy) "AGY-TW now=$($agy.now)   fixed='$($agy.fixed)'"
Line ($null -ne $oth) "AGY-OTHERS now=$($oth.now)   (DIRECT=不花额度)"

"`n=== 5. 实际连接链（证据项，不是推断） ==="
$cn = (Body (Get-Bytes '/connections')) | ConvertFrom-Json
$hits = @($cn.connections | Where-Object { $_.metadata.process -match 'Antigravity|language_server' })
if ($hits.Count -eq 0) {
        $script:noActivity = $true
        "       当前没有 Antigravity 活动连接 —— 连接链【未验证】（跑一次对话再复查）"
} else {
    $bad = @($hits | Where-Object { -not (($_.chains -join ',') -match 'AGY-TW') })
    Line ($bad.Count -eq 0) "Antigravity 连接 $($hits.Count) 条，其中 $($bad.Count) 条未走 AGY-TW"
    $hits | Select-Object -First 5 | ForEach-Object { "         $($_.metadata.process) → $($_.metadata.host)  chain=$($_.chains -join '<-')" }
}

"`n=== 结论 ==="
if ($fail -eq 0 -and $script:noActivity) { "静态检查全部通过，但**连接链未验证**（无活动连接）。" }
elseif ($fail -eq 0) { "全部通过（含连接链）。" }
else { "有 $fail 项未通过，按 [FAIL] 处理。" }
exit $fail
