﻿param([switch]$Check, [string]$Shot, [switch]$Minimized)

# 需要按你的环境修改
$script:clashPartyExe = 'C:\Program Files\Clash Party\Clash Party.exe'
# 说明：规则里的 %LOCALAPPDATA% 需在覆写文件中替换成真实绝对路径


# ============================================================
# Antigravity 流量面板
# 只做三件事：看真实状态 / 给 AGY-TW 换台湾节点 / 切出站模式与系统代理
# 状态全部来自 mihomo 内核 API（与 Clash Party 面板同源），不写死任何节点名
# ============================================================

$ErrorActionPreference = 'Stop'
$script:readOnly = [bool]$Shot   # 截图模式只读，不触发任何 PATCH/PUT

# 单实例：开机自启 + 手动双击不会开出第二个面板
if (-not $Check -and -not $Shot) {
    $script:created = $false
    $script:mutex = New-Object System.Threading.Mutex($true, 'Local\AntigravityFlowPanel', [ref]$script:created)
    if (-not $script:created) { return }
}
$AGY_GROUP = 'AGY-TW'
$script:overlayId = 'agy-tw'   # 改成你自己的覆写 id（override.yaml 里的 id）


function Get-PipePath {
    $p = Get-CimInstance Win32_Process -Filter "Name='mihomo.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { throw 'mihomo 内核未运行（Clash Party 没开？）' }
    $m = [regex]::Match($p.CommandLine, '-ext-ctl-pipe\s+"?\\\\.\\pipe\\([^"\s]+)"?')
    if ($m.Success) { return $m.Groups[1].Value }
    # 内核提权（SYSTEM）运行时命令行读不到，改为枚举命名管道
    $cands = @([System.IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -match 'mihomo' })
    if ($cands.Count -eq 0) { throw '找不到内核控制管道（内核没起？）' }
    $pick = $cands | Sort-Object Length -Descending | Select-Object -First 1
    return ($pick -replace [regex]::Escape('\\.\pipe\'), '')
}

function Get-BodyText([byte[]]$all) {
    $he = -1
    for ($i = 0; $i -lt $all.Length - 3; $i++) {
        if ($all[$i] -eq 13 -and $all[$i+1] -eq 10 -and $all[$i+2] -eq 13 -and $all[$i+3] -eq 10) { $he = $i + 4; break }
    }
    if ($he -lt 0) { throw "响应缺少头部结束标记（连接可能被中断）" }
    $hdr = [System.Text.Encoding]::ASCII.GetString($all, 0, $he)
    if ($hdr -match 'Transfer-Encoding:\s*chunked') {
        $out = New-Object System.IO.MemoryStream
        $pos = $he
        while ($pos -lt $all.Length) {
            $nl = -1
            for ($i = $pos; $i -lt $all.Length - 1; $i++) { if ($all[$i] -eq 13 -and $all[$i+1] -eq 10) { $nl = $i; break } }
            if ($nl -lt 0) { break }
            $s = [System.Text.Encoding]::ASCII.GetString($all, $pos, $nl - $pos).Trim()
            if (-not $s) { break }
            $hex = ($s -split ';')[0].Trim()   # 支持 chunk extension
            $len = [Convert]::ToInt32($hex, 16)
            if ($len -eq 0) { break }
            $pos = $nl + 2
            if ($pos + $len -gt $all.Length) { $len = $all.Length - $pos }
            $out.Write($all, $pos, $len)
            $pos += $len + 2
        }
        return [System.Text.Encoding]::UTF8.GetString($out.ToArray())
    }
    return [System.Text.Encoding]::UTF8.GetString($all, $he, $all.Length - $he)
}

function Invoke-Api {
    param([string]$Method, [string]$Path, [string]$Body)
    # 只读模式（-Shot）禁止任何写操作，避免副作用
    if ($script:readOnly -and $Method -ne 'GET') { throw "只读模式：拒绝 $Method $Path" }
    $deadline = (Get-Date).AddSeconds(6)
    $pipe = Get-PipePath
    $ps = $null
    try {
        $ps = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipe, [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::Asynchronous)
        $connectTask = $ps.ConnectAsync(3000)
        $left = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
        if (-not $connectTask.Wait($left)) { throw "连接内核管道超时" }
        if ($Body) {
            $bb = [System.Text.Encoding]::UTF8.GetBytes($Body)
            $head = "$Method $Path HTTP/1.1`r`nHost: localhost`r`nContent-Type: application/json`r`nContent-Length: $($bb.Length)`r`nConnection: close`r`n`r`n"
            $hb = [System.Text.Encoding]::UTF8.GetBytes($head)
            $ps.Write($hb, 0, $hb.Length)
            $ps.Write($bb, 0, $bb.Length)
        } else {
            $hb = [System.Text.Encoding]::UTF8.GetBytes("$Method $Path HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`n`r`n")
            $ps.Write($hb, 0, $hb.Length)
        }
        $ps.Flush()
        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 65536
        while ($true) {
            $left = [int](($deadline - (Get-Date)).TotalMilliseconds)
            if ($left -le 0) { throw "读取内核响应超时（6s 总期限）" }
            $task = $ps.ReadAsync($buf, 0, $buf.Length)
            if (-not $task.Wait($left)) { throw "读取内核响应超时（6s 总期限）" }
            $n = $task.Result
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
        }
        $all = $ms.ToArray()
        $he = -1
        for ($i = 0; $i -lt $all.Length - 3; $i++) {
            if ($all[$i] -eq 13 -and $all[$i+1] -eq 10 -and $all[$i+2] -eq 13 -and $all[$i+3] -eq 10) { $he = $i + 4; break }
        }
        if ($he -lt 0) { throw "响应缺少头部（连接被中断）" }
        $statusLine = [System.Text.Encoding]::ASCII.GetString($all, 0, [Math]::Min($he, 60))
        if ($statusLine -notmatch 'HTTP/1\.[01] 2\d\d') { throw ("内核返回错误：" + ($statusLine -split "`r`n")[0]) }
        return (Get-BodyText $all)
    } finally {
        if ($ps) { try { $ps.Dispose() } catch { } }
    }
}

function Get-State {
    $proxy = Invoke-Api 'GET' '/proxies' $null | ConvertFrom-Json
    $conf = Invoke-Api 'GET' '/configs' $null | ConvertFrom-Json
    $groups = @()
    $nodes = @{}
    foreach ($pr in $proxy.proxies.PSObject.Properties) {
        $v = $pr.Value
        if ($v.all) {
            $groups += [pscustomobject]@{ Name = $pr.Name; Type = $v.type; Now = $v.now; All = @($v.all) }
        } else {
            $d = 0
            if ($v.history -and $v.history.Count -gt 0) { $d = [int]$v.history[-1].delay }
            $nodes[$pr.Name] = $d
        }
    }
    $sysOn = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings').ProxyEnable -eq 1
    return [pscustomobject]@{ Groups = $groups; Nodes = $nodes; Mode = $conf.mode; SysProxy = $sysOn; Tun = [bool]$conf.tun.enable }
}

function Get-NodeDelay {
    param([string]$Node, [int]$TimeoutMs = 1500)
    $enc = [uri]::EscapeDataString($Node)
    $raw = Invoke-Api 'GET' "/proxies/$enc/delay?url=http%3A%2F%2Fcp.cloudflare.com%2Fgenerate_204&timeout=$TimeoutMs" $null
    if ($raw -match '"delay"\s*:\s*(\d+)') { return [int]$Matches[1] }
    return 0
}

function Test-Binding {
    $raw = Invoke-Api 'GET' '/connections' $null | ConvertFrom-Json
    $all = @($raw.connections)
    # 既看进程，也看 Antigravity 专属域名——进程识别为空的连接也能检出
    $ep = 'cloudcode-pa|aicode|generativelanguage|antigravity|oauth2|play\.googleapis|lh3\.googleusercontent|www\.googleapis|run\.app'
    $agy = @($all | Where-Object { $_.metadata.process -match 'Antigravity|language_server' -or $_.metadata.host -match $ep })
    if ($agy.Count -eq 0) {
        return [pscustomobject]@{ Ok = $null; Msg = '当前没有 Antigravity 相关活动连接（空闲）。跑一次对话再验证。' }
    }
    $bad = @($agy | Where-Object { -not (($_.chains -join ',') -match $AGY_GROUP) })
    $noPid = @($agy | Where-Object { -not $_.metadata.process })
    $sample = $agy | Select-Object -First 1
    $chain = ($sample.chains -join ' <- ')
    if ($bad.Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Msg = "有 $($bad.Count)/$($agy.Count) 条连接没走 $AGY_GROUP！示例：$($sample.metadata.host) chain=$chain" }
    }
    $extra = if ($noPid.Count -gt 0) { "；其中 $($noPid.Count) 条进程识别为空，靠域名规则兜住" } else { "" }
    return [pscustomobject]@{ Ok = $true; Msg = "绑定正常：$($agy.Count) 条相关连接全部经 $AGY_GROUP$extra（示例：$($sample.metadata.host) -> $chain）" }
}
function Set-GroupNode {
    param([string]$Group, [string]$Node)
    $enc = [uri]::EscapeDataString($Group)
    Invoke-Api 'PUT' "/proxies/$enc" (@{ name = $Node } | ConvertTo-Json -Compress) | Out-Null
    Start-Sleep -Milliseconds 350
    $st = Get-State
    $g = $st.Groups | Where-Object Name -eq $Group
    if (-not $g) { throw "组 $Group 不存在" }
    if ($g.Now -ne $Node) { throw "切换未生效：组当前为 $($g.Now)" }
}

function Set-Mode {
    param([string]$Mode)
    Invoke-Api 'PATCH' '/configs' (@{ mode = $Mode } | ConvertTo-Json -Compress) | Out-Null
}

function Set-SysProxy {
    param([bool]$Enable)
    if ($script:readOnly) { throw "只读模式：拒绝写系统代理（注册表）" }
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    Set-ItemProperty -Path $k -Name ProxyEnable -Value ([int]$Enable) -Type DWord
    Set-ItemProperty -Path $k -Name ProxyServer -Value '127.0.0.1:7890' -Type String
}

function Get-OverlayState {
    $pf = "$env:APPDATA\mihomo-party\profile.yaml"
    if (-not (Test-Path $pf)) { return [pscustomobject]@{ Ok=$false; Current=''; Bound=$false; Msg='找不到 profile.yaml' } }
    $txt = [System.IO.File]::ReadAllText($pf, [System.Text.Encoding]::UTF8)
    $cur = [regex]::Match($txt, '(?m)^current:\s*(\S+)\s*$').Groups[1].Value
    if (-not $cur) { return [pscustomobject]@{ Ok=$false; Current=''; Bound=$false; Msg='profile.yaml 里没有 current 订阅' } }
    $blocks = $txt -split '(?m)^(?=  - id: )'
    $blk = $blocks | Where-Object { $_ -match ("(?m)^  - id:\s*" + [regex]::Escape($cur) + "\s*$") } | Select-Object -First 1
    if (-not $blk) { return [pscustomobject]@{ Ok=$false; Current=$cur; Bound=$false; Msg="找不到当前订阅块 $cur" } }
    $bound = [bool]($blk -match ('(?m)^\s*-\s*' + [regex]::Escape($script:overlayId) + '\s*$'))
    return [pscustomobject]@{ Ok=$true; Current=$cur; Bound=$bound; Msg='' }
}

function Set-OverlayBinding {
    $pf = "$env:APPDATA\mihomo-party\profile.yaml"
    $st = Get-OverlayState
    if (-not $st.Ok) { throw $st.Msg }
    if ($st.Bound) { return 'already' }
    Copy-Item $pf "$pf.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')" -Force
    $txt = [System.IO.File]::ReadAllText($pf, [System.Text.Encoding]::UTF8)
    $blocks = $txt -split '(?m)^(?=  - id: )'
    $idPattern = '(?m)^  - id:\s*' + [regex]::Escape($st.Current) + '\s*$'
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        if ($blocks[$i] -notmatch $idPattern) { continue }
        if ($blocks[$i] -match '(?m)^(\s{4})override:\s*\[\]\s*$') {
            $blocks[$i] = $blocks[$i] -replace '(?m)^(\s{4})override:\s*\[\]\s*$', "`$1override:`n`$1  - $($script:overlayId)"
        } elseif ($blocks[$i] -match '(?m)^(\s{4})override:\s*$') {
            $blocks[$i] = $blocks[$i] -replace '(?m)^(\s{4})override:\s*$', "`$1override:`n`$1  - $($script:overlayId)"
        } else {
            $blocks[$i] = $blocks[$i] -replace $idPattern, "`$0`n    override:`n      - $($script:overlayId)"
        }
        break
    }
    [System.IO.File]::WriteAllText($pf, ($blocks -join ''), (New-Object System.Text.UTF8Encoding($false)))
    return 'bound'
}

# ---------------- 无界面自检 ----------------
if ($Check) {
    $script:fail = 0
    function Chk($ok, $msg) { if ($ok) { "[OK]   $msg" } else { $script:fail++; "[FAIL] $msg" } }
    try {
        $s  = Get-State
        $c  = Invoke-Api 'GET' '/configs' $null | ConvertFrom-Json
        $r  = Invoke-Api 'GET' '/rules' $null | ConvertFrom-Json
        $px = Invoke-Api 'GET' '/proxies' $null | ConvertFrom-Json
    } catch {
        "[FAIL] 无法读取内核：" + $_.Exception.Message
        exit 1
    }
    "出站模式      : $($s.Mode)"
    "系统代理      : $(if ($s.SysProxy) { '开' } else { '关（其他应用直连）' })"
    Chk ($c.tun.enable -eq $true) "TUN = $($c.tun.enable)"
    Chk ($c.ipv6 -eq $false) "ipv6 = $($c.ipv6)"
    if ($c.'find-process-mode' -eq 'always') { "[OK]   find-process-mode = always" } else { "[WARN] find-process-mode = $($c.'find-process-mode')（建议 always，已写入 local-config，重启客户端后生效）" }
    $first = $r.rules[0]
    Chk ($first.type -eq 'ProcessName' -and $first.payload -eq 'Antigravity.exe' -and $first.proxy -eq 'AGY-TW') "第 1 条规则 = $($first.type) $($first.payload) -> $($first.proxy)"
    $matches = @($r.rules | Where-Object { $_.type -eq 'Match' })
    $firstMatch = $r.rules | Where-Object { $_.type -eq 'Match' } | Select-Object -First 1
    Chk ($firstMatch.proxy -eq 'AGY-OTHERS') "首个 MATCH -> $($firstMatch.proxy)（共 $($r.rules.Count) 条规则，其后订阅规则不可达）"
    $agy = $px.proxies.'AGY-TW'
    Chk ($null -ne $agy -and @($agy.all).Count -gt 0) "AGY-TW now=$($agy.now) fixed='$($agy.fixed)' 成员=$(@($agy.all).Count)"
    $oth = $px.proxies.'AGY-OTHERS'
    Chk ($oth.now -eq 'DIRECT') "AGY-OTHERS now=$($oth.now)（DIRECT = 不花额度）"
    try {
        $ost = Get-OverlayState
        if (-not $ost.Ok) { "[WARN] 覆写引用：$($ost.Msg)" }
        elseif (-not $ost.Bound) { "[WARN] 覆写引用：当前订阅 $($ost.Current) 未绑定 $($script:overlayId)（面板可一键修复）" }
        else { "[OK]   覆写引用：$($ost.Current) -> $($script:overlayId)" }
    } catch { }
    foreach ($g in ($s.Groups | Where-Object { $_.Type -eq 'Selector' -and $_.Name -ne $AGY_GROUP -and $_.Name -ne 'AGY-OTHERS' })) {
        "其他应用组     : $($g.Name) -> $($g.Now)"
    }
    "`n结论：$(if ($script:fail -eq 0) { '全部通过' } else { "$($script:fail) 项未通过" })"
    exit $script:fail
}

# ---------------- 界面 ----------------
# 内核可能比面板晚就绪：最多等 20 秒（放在函数定义之后，避免自调用失败）
if (-not $Check -and -not $Shot) {
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        try { $null = Get-PipePath; break } catch { Start-Sleep -Seconds 1 }
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Antigravity 流量面板'
$form.Size = New-Object System.Drawing.Size(560, 470)
$form.StartPosition = 'CenterScreen'
$form.Font = $font
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false

function Add-Label($text, $x, $y, $w, $h, $bold = $false) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    if ($bold) { $l.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold) }
    $form.Controls.Add($l); return $l
}
function Add-Combo($x, $y, $w) {
    $c = New-Object System.Windows.Forms.ComboBox
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, 24)
    $c.DropDownStyle = 'DropDownList'
    $form.Controls.Add($c); return $c
}
function Add-Button($text, $x, $y, $w, $h, $onClick) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.Add_Click($onClick)
    $form.Controls.Add($b); return $b
}

$lblTop = Add-Label '状态读取中…' 14 12 520 20 $true
$lblTop.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)

Add-Label '— Antigravity 通道（固定走台湾组） —' 14 42 520 18 $true | Out-Null
$lblAgy = Add-Label '…' 14 62 520 20
$lblAgy.ForeColor = [System.Drawing.Color]::DarkGreen

Add-Label '— 其他应用（默认直连，不花额度） —' 14 96 300 18 $true | Out-Null
$btnOthers = Add-Button '其他应用：?' 330 94 212 24 { }
$cmbGroup = Add-Combo 14 118 520
$lblGroupNow = Add-Label '…' 14 146 520 20
$lblGroupNow.ForeColor = [System.Drawing.Color]::DimGray

Add-Label '节点' 14 176 40 20 | Out-Null
$cmbNode = Add-Combo 56 174 300
Add-Label '' 14 204 520 20 | Out-Null
$lblDelay = Add-Label '' 14 204 520 20

Add-Button '测延迟' 366 172 80 26 { } | Out-Null
Add-Button '应用到此组' 452 172 90 26 { } | Out-Null

Add-Label '— 出站模式 —' 14 236 520 18 $true | Out-Null
$btnRule = Add-Button '规则（推荐）' 14 258 110 28 { }
$btnGlobal = Add-Button '全局（绕过绑定）' 116 258 146 28 { }
$btnDirect = Add-Button '直连' 266 258 60 28 { }
$btnSys = Add-Button '系统代理：?' 330 258 212 28 { }
$log = New-Object System.Windows.Forms.TextBox
$log.Location = New-Object System.Drawing.Point(14, 298)
$log.Size = New-Object System.Drawing.Size(528, 100)
$log.Multiline = $true; $log.ReadOnly = $true; $log.ScrollBars = 'Vertical'
$log.BackColor = [System.Drawing.Color]::White
$form.Controls.Add($log)

Add-Button '刷新' 14 406 90 30 { } | Out-Null
Add-Button '验证绑定' 112 406 110 30 { } | Out-Null
$btnOverlay = Add-Button '覆写引用：?' 230 406 160 30 { }
Add-Button '打开 Clash Party' 400 406 142 30 { Start-Process $script:clashPartyExe } | Out-Null

`$script:logFile = "`$PSScriptRoot\agy-panel.log"
function Write-Log($m) {
    $line = "$(Get-Date -Format 'MM-dd HH:mm:ss')  $m"
    $log.AppendText($line + "`r`n") | Out-Null
    try {
        if ((Test-Path $script:logFile) -and ((Get-Item $script:logFile).Length -gt 512KB)) { Remove-Item $script:logFile -Force }
        Add-Content -Path $script:logFile -Value $line -Encoding UTF8
    } catch { }
}

$global:State = $null
$script:agyHealing = $false
$script:agyHealNext = (Get-Date)
$script:tunRetryNext = (Get-Date)
$script:agyBad = 0
$global:NodeNames = @()
$global:GroupNames = @()

function Refresh-All {
    try {
        $s = Get-State
        $global:State = $s
        # 自愈：TUN 若被关掉，自动尝试打开（Antigravity 的绑定依赖它）
        if (-not $s.Tun -and -not $script:readOnly -and ((Get-Date) -gt $script:tunRetryNext)) {
            $script:tunRetryNext = (Get-Date).AddMinutes(5)
            try {
                Invoke-Api 'PATCH' '/configs' '{"tun":{"enable":true}}' | Out-Null
                Start-Sleep -Seconds 2
                $s = Get-State
                if ($s.Tun) { Write-Log '检测到 TUN 关闭 -> 已自动开启' } else { Write-Log 'TUN 自动开启失败（可能需要管理员授权），5 分钟后重试' }
            } catch { Write-Log ('TUN 自动开启异常：' + $_.Exception.Message) }
        }
        $tunTxt = if ($s.Tun) { '开 ✅' } else { '关 ❌（Antigravity 会漏直连！）' }
        $lblTop.Text = "出站模式：$($s.Mode)   |   系统代理：$(if ($s.SysProxy) { '开' } else { '关' })   |   虚拟网卡 TUN：$tunTxt"
        $btnSys.Text = "系统代理：$(if ($s.SysProxy) { '开（点击关闭）' } else { '关（点击开启）' })"

        $agy = $s.Groups | Where-Object Name -eq $AGY_GROUP
        if ($agy) {
            $d = 0; if ($s.Nodes.ContainsKey($agy.Now)) { $d = $s.Nodes[$agy.Now] }
            $lblAgy.Text = "当前：$($agy.Now)   $d ms   （组内 $($agy.All.Count) 条台湾线路）" + $(if (-not $s.Tun) { "`n⚠ TUN 未开：部分请求会绕过代理直连（香港）" } else { "" })
        } else {
            $lblAgy.Text = '未找到 AGY-TW 组：覆写可能没勾选（订阅管理 → 编辑信息 → 覆写）'
            $lblAgy.ForeColor = [System.Drawing.Color]::Firebrick
        }

        $og = $s.Groups | Where-Object Name -eq 'AGY-OTHERS'
        if ($og) {
            $btnOthers.Text = if ($og.Now -eq 'DIRECT') {
                '其他应用：直连（不花额度）→ 放开'
            } else {
                "其他应用：计费中 → 点此收回"
            }
        } else {
            $btnOthers.Text = '其他应用：未配置 AGY-OTHERS 组'
        }
        try {
            $ost = Get-OverlayState
            $btnOverlay.Text = if (-not $ost.Ok) { '覆写引用：读取失败' } elseif ($ost.Bound) { '覆写引用：已绑定' } else { '覆写引用：未绑定（点击修复）' }
        } catch { $btnOverlay.Text = '覆写引用：?' }
        # 自愈：当前节点连续 2 个周期异常（0ms 或 >1500ms）才切换，避免抖动误切
        if ($agy -and -not $script:readOnly -and -not $script:agyHealing -and ((Get-Date) -gt $script:agyHealNext)) {
            $curD = if ($s.Nodes.ContainsKey($agy.Now)) { $s.Nodes[$agy.Now] } else { 0 }
            if ($curD -eq 0 -or $curD -gt 1500) {
                $script:agyBad++
                Write-Log "AGY-TW 节点「$($agy.Now)」延迟异常（${curD}ms，连续 $($script:agyBad)/2 次）"
                if ($script:agyBad -ge 2) {
                    $script:agyHealing = $true
                    try {
                        # 只测最多 4 个候选，每个 1.2 秒（避免 UI 冻结）
                        $cands = @($agy.All | Where-Object { $_ -ne $agy.Now } | Select-Object -First 4)
                        $best = $null; $bestD = 999999
                        foreach ($n in $cands) {
                            $d = Get-NodeDelay $n 1200
                            if ($d -gt 0 -and $d -lt $bestD) { $bestD = $d; $best = $n }
                        }
                        if ($best) {
                            $old = $agy.Now
                            Set-GroupNode $AGY_GROUP $best
                            Write-Log "已切换 AGY-TW：$old（${curD}ms）-> $best（${bestD}ms）"
                            Start-Sleep -Milliseconds 600
                            $s = Get-State
                            $global:State = $s
                        } else {
                            Write-Log "候选节点全部不可用（测了 $($cands.Count) 个），保持现状"
                        }
                    } catch {
                        Write-Log ('守护切换异常：' + $_.Exception.Message)
                    } finally {
                        # 无论成功/异常都复位，否则守护会被永久卡死
                        $script:agyBad = 0
                        $script:agyHealNext = (Get-Date).AddMinutes(10)
                        $script:agyHealing = $false
                    }
                }
            } else {
                if ($script:agyBad -ne 0) { Write-Log "AGY-TW 节点恢复正常（${curD}ms），异常计数清零" }
                $script:agyBad = 0
            }
        }
        $sel = $s.Groups | Where-Object {
            $_.Type -eq 'Selector' -and $_.Name -ne $AGY_GROUP -and $_.Name -ne 'GLOBAL' -and
            $_.Name -notmatch '广告|小说|拦截' -and
            (@($_.All | Where-Object { $_ -notin 'REJECT','DIRECT' }).Count -gt 0)
        }
        $curG = $cmbGroup.SelectedItem
        $cmbGroup.Items.Clear()
        $global:GroupNames = @($sel | ForEach-Object { $_.Name })
        foreach ($g in $sel) { [void]$cmbGroup.Items.Add($g.Name) }
        if ($curG -and $cmbGroup.Items.Contains($curG)) {
            $cmbGroup.SelectedItem = $curG
        } else {
            $pref = $global:GroupNames | Where-Object { $_ -eq 'AGY-OTHERS' } | Select-Object -First 1
            if (-not $pref) { $pref = $global:GroupNames | Where-Object { $_ -match '手动|选择' } | Select-Object -First 1 }
            if ($pref) { $cmbGroup.SelectedItem = $pref } elseif ($cmbGroup.Items.Count -gt 0) { $cmbGroup.SelectedIndex = 0 }
        }

        Update-NodeList
        Write-Log '已刷新'
    } catch {
        $lblTop.Text = "读取失败：$($_.Exception.Message)"
        Write-Log "错误：$($_.Exception.Message)"
    }
}

function Update-NodeList {
    if (-not $global:State) { return }
    $gname = $cmbGroup.SelectedItem
    if (-not $gname) { return }
    $g = $global:State.Groups | Where-Object Name -eq $gname
    $lblGroupNow.Text = "该组当前：$($g.Now)"
    $cmbNode.Items.Clear()
    $global:NodeNames = @($g.All)
    foreach ($n in $g.All) {
        $d = if ($global:State.Nodes.ContainsKey($n)) { $global:State.Nodes[$n] } else { 0 }
        [void]$cmbNode.Items.Add("$(if ($d -gt 0) { $d.ToString().PadLeft(4) } else { '   -' }) ms  $n")
    }
    if ($cmbNode.Items.Count -gt 0) { $cmbNode.SelectedIndex = 0 }
}

# 事件绑定
$cmbGroup.Add_SelectedIndexChanged({ Update-NodeList })
($form.Controls | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -eq '测延迟' }).Add_Click({
    if ($cmbNode.SelectedIndex -lt 0) { return }
    $n = $global:NodeNames[$cmbNode.SelectedIndex]
    try { $d = Get-NodeDelay $n; if ($d -gt 0) { $lblDelay.Text = "$n -> ${d} ms"; Write-Log "$n = ${d}ms" } else { $lblDelay.Text = "$n -> 不可用" } }
    catch { Write-Log "测延迟失败：$($_.Exception.Message)" }
})
($form.Controls | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -eq '应用到此组' }).Add_Click({
    if ($cmbNode.SelectedIndex -lt 0) { return }
    $g = $cmbGroup.SelectedItem; $n = $global:NodeNames[$cmbNode.SelectedIndex]
    if ($g -eq $AGY_GROUP) {
        $script:agyHealNext = (Get-Date).AddMinutes(10)
        $script:agyBad = 0
        Write-Log '已手动指定 AGY 节点，自动守护暂停 10 分钟'
    }
    try { Set-GroupNode $g $n; Write-Log "已把 [$g] 切到 $n"; Refresh-All } catch { Write-Log "切换失败：$($_.Exception.Message)" }
})
$btnRule.Add_Click({ try { Set-Mode 'rule'; Write-Log '已切到 规则模式'; Refresh-All } catch { Write-Log $_.Exception.Message } })
$btnGlobal.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('全局模式会绕过进程规则，Antigravity 会跟着 GLOBAL 选择器走（可能变成香港）。确定切换吗？', '确认', 'YesNo', 'Warning')
    if ($r -eq 'Yes') { try { Set-Mode 'global'; Write-Log '已切到 全局模式（Antigravity 绑定失效）'; Refresh-All } catch { Write-Log $_.Exception.Message } }
})
$btnDirect.Add_Click({ try { Set-Mode 'direct'; Write-Log '已切到 直连模式'; Refresh-All } catch { Write-Log $_.Exception.Message } })
$btnSys.Add_Click({
    try {
        $newOn = -not $global:State.SysProxy
        Set-SysProxy -Enable $newOn
        Write-Log "系统代理 -> $(if ($newOn) { '开（其他应用也走主选择组）' } else { '关（其他应用直连）' })"
        Refresh-All
    } catch { Write-Log $_.Exception.Message }
})
($form.Controls | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -eq '刷新' }).Add_Click({ Refresh-All })
$btnOthers.Add_Click({
    try {
        $s = Get-State
        $og = $s.Groups | Where-Object Name -eq 'AGY-OTHERS'
        if (-not $og) { Write-Log '没有 AGY-OTHERS 组，覆写可能未生效'; return }
        if ($og.Now -eq 'DIRECT') {
            $target = if ($global:OthersNode -and $og.All -contains $global:OthersNode) { $global:OthersNode } else { ($og.All | Where-Object { $_ -ne 'DIRECT' } | Select-Object -First 1) }
            Set-GroupNode 'AGY-OTHERS' $target
            Write-Log "其他应用已放开 -> $target（开始计费）"
        } else {
            $global:OthersNode = $og.Now
            Set-GroupNode 'AGY-OTHERS' 'DIRECT'
            Write-Log '其他应用已收回 -> DIRECT（不再计费）'
        }
        Refresh-All
    } catch { Write-Log ('切换失败：' + $_.Exception.Message) }
})
($form.Controls | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -eq '验证绑定' }).Add_Click({
    try {
        $r = Test-Binding
        if ($r.Ok -eq $true) { Write-Log $r.Msg }
        elseif ($r.Ok -eq $false) { Write-Log ('[!] ' + $r.Msg); [System.Windows.Forms.MessageBox]::Show($r.Msg, '绑定异常', 'OK', 'Warning') | Out-Null }
        else { Write-Log $r.Msg }
    } catch { Write-Log ('验证失败：' + $_.Exception.Message) }
})

($form.Controls | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -like '覆写引用*' }).Add_Click({
    try {
        $st = Get-OverlayState
        if (-not $st.Ok) { Write-Log ('覆写检查失败：' + $st.Msg); return }
        if ($st.Bound) { Write-Log "当前订阅 $($st.Current) 已绑定覆写 $($script:overlayId)，无需修改"; return }
        $ans = [System.Windows.Forms.MessageBox]::Show("将把覆写 `"$($script:overlayId)`" 绑定到当前订阅 $($st.Current)。会先备份 profile.yaml；不会重启客户端、不会热载。继续？", '确认绑定覆写', 'YesNo', 'Question')
        if ($ans -ne 'Yes') { Write-Log '已取消绑定'; return }
        $res = Set-OverlayBinding
        if ($res -eq 'bound') { Write-Log "已写入绑定：$($st.Current) -> $($script:overlayId)。重启 Clash Party 或重载订阅后生效（未自动重启）" }
        else { Write-Log '无需修改' }
        Refresh-All
    } catch { Write-Log ('绑定失败：' + $_.Exception.Message) }
})

$form.Add_Shown({ Refresh-All; $lblAgy.ForeColor = [System.Drawing.Color]::DarkGreen })

# 60 秒周期守护：持续检查 TUN / 节点健康（不只是启动时一次）
$script:tmrWatch = New-Object System.Windows.Forms.Timer
$script:tmrWatch.Interval = 2000      # 首刷 2 秒
$script:firstTick = $true
$script:tmrWatch.Add_Tick({
    try { Refresh-All } catch { }
    if ($script:firstTick) { $script:firstTick = $false; $script:tmrWatch.Interval = 60000 }
})
$script:tmrWatch.Start()

if ($Shot) {
    $t2 = New-Object System.Windows.Forms.Timer
    $t2.Interval = 1800
    $t2.Add_Tick({
        try {
            $w = $form.Width; $h = $form.Height
            $bmp = New-Object System.Drawing.Bitmap($w, $h)
            $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $w, $h)))
            $bmp.Save($Shot, [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        } catch { }
        $t2.Stop()
        $script:reallyExit = $true
        $form.Close()
    })
    $t2.Start()
}
# ---------------- 托盘 + 退出控制 ----------------
$script:reallyExit = $false
$ni = New-Object System.Windows.Forms.NotifyIcon
$ni.Icon = [System.Drawing.SystemIcons]::Application
$ni.Text = 'Antigravity 流量面板'
$ni.Visible = $true
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('打开面板')
$miRefresh = $menu.Items.Add('刷新状态')
$miExit = $menu.Items.Add('退出')
$ni.ContextMenuStrip = $menu

$showForm = {
    $form.ShowInTaskbar = $true
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()
}
$ni.Add_DoubleClick($showForm)
$miOpen.Add_Click($showForm)
$miRefresh.Add_Click({ Refresh-All })
$miExit.Add_Click({
    $script:reallyExit = $true
    $ni.Visible = $false
    $form.Close()
})

$form.Add_FormClosing({
    param($sender, $e)
    if (-not $script:reallyExit) {
        $e.Cancel = $true
        $form.Hide()
        $ni.ShowBalloonTip(1200, 'Antigravity 流量面板', '已最小化到托盘，双击图标可打开。', [System.Windows.Forms.ToolTipIcon]::Info)
    }
})

if ($Minimized) {
    $form.ShowInTaskbar = $false
    $form.WindowState = 'Minimized'
    Refresh-All   # 最小化启动时 Shown 不触发，这里主动刷一次
}

[System.Windows.Forms.Application]::Run($form)
$ni.Visible = $false
$ni.Dispose()
