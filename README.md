# anti-antigravity

> 把某个只认"地区"的应用死死锁在指定地区，同时让其他流量老老实实直连、不烧一分额度。

一个很小的 Windows 工具集，解决一个很具体的坑：**Google Antigravity 在不受支持的地区会直接判定 `1008 / LOCATION_NOT_ELIGIBLE`，而它的后端进程有一部分根本不读系统代理/环境变量。**

---

## 问题长什么样

典型症状：

```
Error  Your current account is not eligible for Gemini Code Assist for individuals
        because it is not currently available in your location.
Error ID: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx-1008
```

日志里能抓到更直接的证据：

```
PERMISSION_DENIED (code 403): Your location is not eligible for this service
at this time. Detected location: HK.
reason: LOCATION_NOT_ELIGIBLE  error_number: 1008
```

而"我明明挂了代理"之所以没用，是因为：

| 客户端 | 是否读 `HTTPS_PROXY` / 系统代理 | 结果 |
|---|---|---|
| 登录 / token 校验 | 读 | 走代理 |
| **模型调用 / 配额 / AICode** | **不读** | 直连 → 暴露真实出口地区 |

实测抓到的旁证（同一进程同时存在两种连接）：

```
language_server.exe → 127.0.0.1:7890     ← 读了代理的
language_server.exe → 172.217.116.4:443  ← 没读代理，直连出去的
```

## 思路

**在网卡层截获，而不是在应用层劝说。** 四层叠加，缺一层就漏：

1. **TUN 虚拟网卡** —— 唯一能抓住"不读代理设置"的客户端的办法。
2. **进程规则** —— `PROCESS-NAME` + `PROCESS-PATH` 双保险，把目标进程钉到目标节点组。
3. **域名规则** —— 进程识别失败时（TUN 下单连接偶发识别为空）用域名兜底。
4. **显式直连组** —— 其余流量进 `AGY-OTHERS`，默认 `DIRECT`（不消耗机场额度），需要时一键放开。

外加两个配套脚本：

- `scripts/agy-panel.ps1` —— 托盘小面板：看状态、换节点、切出站模式、开/关系统代理、**验证绑定**、节点退化自动切换。
- `scripts/agy-guard.ps1` —— 命令行自检：系统代理 / TUN / 出口 / 内核规则 / **真实连接链**，五段输出。

## 快速开始

### 1. 前置

- Windows 10/11 + PowerShell 5.1
- Clash Party（或任意支持 mihomo 覆写、TUN、进程规则的客户端）
- 一个含有目标地区节点的订阅

### 2. 套用覆写

复制 `examples/agy-axis.example.yaml` 到客户端的「覆写」里，把占位符替换掉：

| 占位符 | 换成 |
|---|---|
| `filter: "(?i)TW"` | 你的目标地区关键字（`TW` / `Japan` / `SG`…） |
| `<YOUR_LOCALAPPDATA>` | `C:\Users\<你>\AppData\Local` |

> 注意：mihomo 不展开 `%LOCALAPPDATA%` 这类变量，`PROCESS-PATH` 必须写**绝对路径**。

### 3. 打开 TUN

客户端里开启「虚拟网卡 / TUN」，协议栈用默认 Mixed。**这一步是必须的**，否则不读代理的客户端会绕过所有规则。

### 4. 验证

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-guard.ps1
```

然后**真的发一条消息**，看最后一段是否报出连接链：

```
[OK]   Antigravity 连接 12 条，其中 0 条未走 AGY-TW
       language_server.exe → aicode.googleapis.com  chain=TW 02 Hysteria | CT<-AGY-TW
```

没有活动连接时，脚本会明确写「连接链未验证」，不会假报通过。

## 面板

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-panel.ps1
```

- 顶部：出站模式 / 系统代理 / **TUN 状态**（TUN 关掉会变红）
- 「Antigravity 通道」：当前节点 + 延迟
- 「其他应用」：默认 DIRECT；一键放开走节点（开始计费）
- 「验证绑定」：读内核连接表，告诉你 N 条连接里有多少条没走目标组
- 后台守护：60 秒一轮；当前节点**连续 2 次**异常才切换（避免抖动误切）；手动选节点后暂停 10 分钟

`-Check` 是无界面自检，7 项断言 + 退出码，适合塞进计划任务：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agy-panel.ps1 -Check
```

## 踩过的坑（都写在代码注释里了）

1. **环境变量对 Go 程序只覆盖一部分客户端** —— `http.Transport` 默认 `Proxy=nil`，只有显式使用 `ProxyFromEnvironment` 的客户端才读。这是本项目的起点。
2. **进程名规则会被 TUN 下的短连接"漏掉"** —— 所以加了域名规则兜底，并把 `find-process-mode` 设为 `always`。
3. **`url-test` 组被手动选中后会锁死（fixed）** —— 节点退化时不会自动换。解决办法是关掉 `profile.store-selected`，让每次启动重新自动挑选。
4. **YAML 覆写管不了 `ipv6` / `store-selected`**（优先级低于应用自身配置），得改内核模板 `mihomo.yaml`。
5. **面板自身也踩过坑**：管道 `ReadAsync` 在同步句柄上会退化成阻塞读；`Set-*` 绕过统一入口直接写注册表；最小化启动不触发 `Shown`。这些都已修，并留了注释。

## 已知限制

- **TUN 会接管全系统流量**。其他应用虽然走 `DIRECT`，但确实经过了内核一跳。若你的环境有 Docker/WSL/VMware，注意虚拟网卡冲突。
- **走节点的流量会计入机场额度**。默认只有目标应用计费；点「放开」后其他应用也会计费。
- **节点地区必须真实**。名字写 `TW` 不代表出口在 TW，请用 `ipinfo.io` 之类实测（本项目文档里的做法）。
- **UDP 节点在某些网络下会被掐**（hysteria2 常见）。届时面板延迟会变 0，换 TCP 系节点（AnyTLS / Mierus 等）。
- **不保证符合产品条款**。地区限制是服务方的策略，是否使用请自行判断并承担后果。

## 安全

**不要把本机的 `profile.yaml` / `config.yaml` / 订阅 URL 提交进仓库**，它们包含订阅令牌与节点凭据。仓库里的 `.gitignore` 已经把这些排除，示例文件用 `.example.yaml` 命名。

---

## English (short)

A small Windows toolkit for pinning one application's traffic to a specific region while keeping everything else direct and off-quota.

The core problem: some backend processes of the app ignore `HTTPS_PROXY`/system proxy and dial out directly, exposing the real egress region. Application-level proxying can't fix that — **TUN + process rules + domain fallback** can.

Contents: a WinForms tray panel (status / node switch / binding verification / node watchdog) and a CLI self-check that reports the **actual connection chain**, not just inferred state.

See `examples/agy-axis.example.yaml` for the overlay template. Never commit your subscription credentials.

## License

MIT
