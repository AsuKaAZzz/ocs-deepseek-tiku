# OCS DeepSeek 题库网关

把 **OCS 网课助手** 的自定义题库接口接上 DeepSeek：每道题实时丢给模型算，不再受题库收录范围限制。考试、作业、章节测验都能用。

- **零第三方依赖**：不用 `npm install`，没有 `node_modules`，不编译原生模块
- **双引擎**：Node 版（快、带落盘缓存）+ PowerShell 版（连 Node 都不用装）
- **四类题型**：单选 / 多选 / 判断 / 填空，自动按脚本规则转换答案
- **答案缓存**：同一道题第二次直接秒回，不重复花 token
- **不修改原程序**：只加一条自定义题库配置，随时卸掉

---

# 快速开始（5 分钟）

## 0. 先选启动器：你机器上有 Node 吗？

| 你的情况 | 用哪个 | 说明 |
|---|---|---|
| 装过 Node.js **18 或更高** | **`start.bat`** | 推荐，性能最好 |
| 没装 Node，或版本太低 | **`start_ps.bat`** | 用系统自带 PowerShell，零安装 |

不确定？按 `Win + R` 输入 `cmd` 回车，敲：

```bat
node -v
```

- 显示 `v18.x` / `v20.x` / `v22.x` → 用 `start.bat`
- 提示“不是内部或外部命令”，或显示 `v16` 以下 → 用 `start_ps.bat`

> 两个**不要同时开**，它们抢同一个端口 `18080`。

---

## 1. 准备配置文件（必做，只需一次）

仓库里只有模板，不含任何 Key。首次使用先复制一份：

```powershell
copy config.example.json config.json
```

然后编辑 `config.json`，把 `apiKey` 换成你自己的：

```json
"apiKey": "sk-你的DeepSeek密钥"
```

Key 在 [DeepSeek 开放平台](https://platform.deepseek.com/) 创建。`config.json` 已被 `.gitignore` 排除，不会被提交。

不想改文件也可以走环境变量（临时生效）：

```powershell
set DEEPSEEK_API_KEY=sk-xxx
```

---

## 2. 启动网关

### 用 `start.bat`（Node 版）

**双击 `start.bat`**，会弹出一个黑色命令行窗口。看到这几行就成功了：

```
==============================================
  DeepSeek Tiku Gateway for OCS Desktop
  Close this window to stop the service
==============================================

[2026-01-01 12:00:00] [info] ==============================================
[2026-01-01 12:00:00] [info]  DeepSeek 题库网关已启动  http://127.0.0.1:18080/tiku
[2026-01-01 12:00:00] [info]  模型: deepseek-chat  |  并发: 3  |  缓存: 开
[2026-01-01 12:00:00] [info] ==============================================
```

要点：

- ✅ **这个窗口不能关**。关掉窗口 = 停服务，OCS 立刻连不上
- ✅ 答题时这个窗口会滚日志：`single OK 975ms | 题干… => A. xxx`
- ✅ 想停服务：直接关窗口，或按 `Ctrl + C`
- ✅ 每次开机都要重新双击一次（没做开机自启）
- ⚠️ 如果窗口一闪就没：说明双击后报错退出，看下面的「启动失败怎么办」

等价的命令行启动（想加参数时用）：

```powershell
cd ocs_tiku
node server.mjs
```

### 用 `start_ps.bat`（PowerShell 版）

**双击 `start_ps.bat`**，同样弹窗，成功标志一样：

```
 DeepSeek 题库网关 (PowerShell 版)  http://127.0.0.1:18080/tiku
 模型: deepseek-chat  |  模式: 真实调用
```

要点：

- ✅ 依赖只有一个：**Windows 自带的 PowerShell 5.1**（Win10 / Win11 默认就有，你什么都不用装）
- ✅ 不需要 Node、不需要 Python、不需要管理员权限
- ✅ 关闭窗口即停服务
- ⚠️ 这个版本是**单线程**的，逐题处理（OCS 本来也是逐题请求，感知不到差别）
- ⚠️ 缓存只在内存里，重启窗口就清空
- ⚠️ 如果系统被人“优化”过导致 SChannel 异常，它会在启动时**红字提示**，见「常见问题」第 2 条

等价的命令行启动：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File deepseek_tiku.ps1
```

想换端口或临时指定 Key：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File deepseek_tiku.ps1 -Port 18081 -ApiKey sk-xxx
```

### 两个版本对比

| | Node 版 `start.bat` | PowerShell 版 `start_ps.bat` |
|---|---|---|
| 运行前提 | Node.js 18+ | 系统自带 PS 5.1 |
| 安装成本 | 要装 Node（或用便携版） | **零安装** |
| 并发 | 3（可调） | 单线程串行 |
| 缓存 | 内存 + `db.json` 落盘 | 仅内存 |
| 速度 | 更快 | 慢几十毫秒，感知不到 |
| 端点 | 全量（含 `/clear-cache`） | `/tiku` `/stats` `/health` `/shutdown` |
| 适用 | 日常首选 | 装不了 Node 的机器 |

---

## 3. 接入 OCS

打开 OCS Desktop，进入任意网课页面，点右侧脚本悬浮窗：

**设置 → 题库配置 → 粘贴下面整段 JSON → 保存**

```json
[
  {
    "name": "DeepSeek AI 题库",
    "homepage": "http://127.0.0.1:18080",
    "url": "http://127.0.0.1:18080/tiku",
    "method": "post",
    "type": "GM_xmlhttpRequest",
    "contentType": "json",
    "responseType": "json",
    "headers": { "Content-Type": "application/json" },
    "data": {
      "title": "${title}",
      "options": "${options}",
      "type": "${type}"
    },
    "handler": "return (res) => [res.question, res.answer]"
  }
]
```

（也可以直接复制仓库里 `题库配置.json` 的内容。）

保存后题库列表会出现「DeepSeek AI 题库」，状态应显示 **连接成功（200）**。

⚠️ 两个不能改的字段：

- `"type"` 必须是 **`GM_xmlhttpRequest`**。默认的 `fetch` 是从 https 网页发起的，请求 `http://127.0.0.1` 会被浏览器按混合内容拦掉
- `"handler"` 必须写 **`return`**，少了就报「响应处理器必须返回一个函数」

---

## 4. 验证

**① 服务活着**

浏览器打开 <http://127.0.0.1:18080/>，应返回：

```json
{"ok":true,"service":"deepseek-tiku-gateway","version":"1.0.0",...}
```

**② 能出答案**

```powershell
curl "http://127.0.0.1:18080/tiku?title=1%2B1%3D%3F&options=A.1%0AB.2&type=single"
```

返回里 `"answer"` 非空（例如 `"B. 2"`）就通了。

**③ OCS 里跑一道题**

点开始答题，网关窗口应出现：

```
[2026-01-01 12:00:05] [info] single OK 975ms | 1+1=? => B. 2
```

同一题再答一次会看到 `cached: true`，说明缓存生效。

---

## 启动失败怎么办

| 现象 | 原因 | 处理 |
|---|---|---|
| 窗口一闪就消失 | Node 没装 / 版本 < 18 | 改用 `start_ps.bat`，或装 Node LTS |
| `'node' 不是内部或外部命令` | PATH 里没有 node | 装 Node，或用便携版放到 `.\node\node.exe` |
| `EADDRINUSE` / `[启动失败] 端口 18080 已被占用` | 之前开的服务没关，或另一个版本还开着 | 关掉旧窗口，或 `netstat -ano \| findstr :18080` 找 PID 后 `taskkill /f /pid <PID>` |
| `未配置 DeepSeek API Key` | `config.json` 没填，或文件名写错 | 确认目录下有 `config.json` 且 `apiKey` 已填 |
| `API Key 含非 ASCII 字符` | 还留着模板里的中文字符 | 把 `apiKey` 整个替换成 `sk-...` |
| PowerShell 版红字提示 SChannel | 系统 SChannel 被精简 | 见下方「常见问题」第 2 条 |

---

# 常见问题

## 1. OCS 题库面板显示「连接失败」

面板的连通性自检是发一个 **HEAD** 请求（`HEAD <url>?t=时间戳`），判定 `200~399` 就算通，超时 10 秒。

| 现象 | 原因 | 处理 |
|---|---|---|
| 浏览器也打不开 `http://127.0.0.1:18080/` | 网关没启动 | 双击 `start.bat` / `start_ps.bat` |
| 浏览器能打开，面板还红 | 面板缓存了旧状态 | 关掉题库面板重开一次 |
| 提示「连接超时」 | 端口被别的程序占用 | `netstat -ano \| findstr :18080` 查占用 |
| 面板绿了但答题全「未搜到答案」 | 能连网关，但网关连不上 DeepSeek | 看网关窗口的报错日志 |

## 2. PowerShell 版报「基础连接已经关闭 / The underlying connection was closed」

这是 **Windows 的 SChannel 安全程序包被精简过**（常见于“系统优化”“精简版系统”），跟网关代码无关。PowerShell、.NET、curl 全部走 SChannel，所以会一起坏；而 Chrome（BoringSSL）和 Node（OpenSSL）没事，特别容易让人误判。

**先判断**：

```powershell
# ① schannel.dll 必须在安全程序包里
(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders').SecurityProviders
# 正常：msapsspc.dll, schannel.dll, digest.dll, msnsspc.dll（带 credssp.dll 也行）

# ② Lsa 的 SSP 列表：首项必须是空字符串，且包含 schannel
(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -Name 'Security Packages').'Security Packages'
# 正常：["", "kerberos", "msv1_0", "schannel", "wdigest", "tspkg", "pku2u", "cloudAP", "negoexts"]
```

**再修**（管理员 PowerShell，改完重启系统）：

```powershell
Set-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders" `
  -Name SecurityProviders `
  -Value "credssp.dll, schannel.dll, msapsspc.dll, digest.dll, msnsspc.dll"

Set-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa" `
  -Name "Security Packages" `
  -Value ([string[]]@("", "kerberos", "msv1_0", "schannel", "wdigest", "tspkg", "pku2u", "cloudAP", "negoexts"))
```

验证：

```powershell
curl.exe -s -o NUL -w "%{http_code}" https://api.deepseek.com/
# 401 / 404 = 通了；000 = 还没好
```

> 不想动注册表就**直接用 `start.bat`**——Node 走 OpenSSL，完全绕开 SChannel。

## 3. 答题总是「未搜到答案」

- 网关窗口有没有日志？没有 → 请求没打到网关，检查 OCS 里填的地址和端口
- 有日志但 `code=0` → 看后面的 `msg`，通常是 Key 失效、额度用完、或网络不通
- 判断题答不出 → 脚本只认 `正确/错误` 这类词，纯图片题的选项文字匹配不上

## 4. 原题库要不要一起挂着？

**不建议**。脚本会把多个题库的答案**合并**再匹配，两边给不同答案时容易产生歧义。想提高准确率，开 `"doubleCheck": true` 比挂两个题库靠谱。

---

# 工作原理（可选阅读）

OCS Desktop 是个 Electron 壳：启动 Chromium、装扩展、注入「OCS 网课助手」用户脚本。答题逻辑全在注入的脚本里，程序本体没有任何题库代码，也没有内置 AI 接口。

脚本的题库机制叫 `AnswererWrapper`，一个数组，每项就是一个“题库”：

| 字段 | 说明 |
|---|---|
| `name` | 题库名，随便起 |
| `url` | 接口地址，支持占位符 |
| `method` | `get` / `post` |
| `type` | `fetch`（默认）或 `GM_xmlhttpRequest` |
| `headers` / `responseType` | `json` |
| `data` | 请求体，值里可用 `${title}` `${options}` `${type}` `${images}` |
| `handler` | **函数体字符串**，必须 `return` 一个函数：`(res) => [question, answer]` |

脚本拿到答案后的匹配规则：

| 题型 | 判定方式 | 应返回 |
|---|---|---|
| 单选 | 先文本相似匹配（>0.6），失败再按 `A/B/C` 的 charCode 兜底 | 选项原文（带不带 `A.` 都行） |
| 多选 | 按分隔符切开后逐项匹配 | `选项1#选项2` |
| 判断 | 必须命中词表（是/对/正确/true/T/yes/1 ↔ 非/否/错/错误/X/false/F/no/0） | `正确` / `错误` |
| 填空 | 按分隔符切成多个空 | `答案1#答案2` |

几条硬约束：

1. 题库请求**硬超时 60 秒**
2. HTTP 状态码**必须是 200**
3. `options` 是**所有选项用换行拼成的一个字符串**，顺序即 A/B/C/D
4. 脚本 `@connect` 白名单自带 `localhost` / `127.0.0.1`，可以直连本地
5. https 页面里发 `http://127.0.0.1` 会被混合内容拦掉 → 必须用 `GM_xmlhttpRequest`

数据流：

```
OCS 脚本 ──POST /tiku {title, options, type}──▶ server.mjs ──▶ DeepSeek /chat/completions
   ▲                                                │
   └────── {question, answer:"B. Windows"} ◀────────┘
```

网关做的事：

- 题型识别：`type` 字段 + 选项数量启发式
- 强制模型只吐 `{"index":[0],"confidence":0.9}`（0-based，越界值自动按 1-based 纠正）
- 把序号翻译成**选项原文**返回（比字母稳，不受页面选项顺序影响）
- 判断题归一化成 `正确`/`错误`，填空题 `答案1#答案2`
- 同题命中缓存秒回；失败返回空答案，脚本当作未搜到，不会崩

### 接口

| 端点 | 用途 |
|---|---|
| `POST /tiku` | 主接口（OCS 用这个） |
| `GET /tiku?title=&options=&type=` | GET 兼容，浏览器里能手测 |
| `GET /stats` | 缓存条数、最近答案 |
| `POST /clear-cache` | 清空答案缓存 |
| `GET/HEAD /`、`/health` | 健康检查（HEAD 供 OCS 面板探测） |
| `GET/POST /shutdown` | 优雅停止 |

---

# 调参（`config.json`）

| 字段 | 默认 | 说明 |
|---|---|---|
| `model` | `deepseek-chat` | 换 `deepseek-reasoner` 更准，但它经常超过 60 秒，OCS 会判超时 |
| `concurrency` | 3 | 被官方限流就降到 1 |
| `timeoutMs` | 45000 | 必须小于 60000 |
| `doubleCheck` | false | 选择题双采样交叉验证，准一点、token 翻倍 |
| `cache` | true | 命中缓存不再调 API（内存 + `db.json`） |
| `temperature` | 0 | 答题要稳定，别动 |
| `retry` | 1 | 失败重试次数 |
| `port` | 18080 | 改了端口，OCS 题库配置也要跟着改 |

---

# 依赖与部署

## 依赖清单

| 项目 | 是否必需 | 说明 |
|---|---|---|
| Node.js **18+** | 仅 `start.bat` 需要 | 用到内置 `fetch` / `AbortController` |
| Windows PowerShell 5.1 | 仅 `start_ps.bat` 需要 | Win10/11 自带 |
| `npm install` / `node_modules` | **不需要** | 全程零第三方包 |
| Visual Studio / Build Tools | **不需要** | 没有原生模块要编译 |
| Python | **不需要** | — |
| 管理员权限 | **不需要** | 只监听 `127.0.0.1` |
| 联网 | 只在答题时 | 调 DeepSeek 才出网 |

`server.mjs` 只用 5 个 Node 内置模块：

```js
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
```

**整个目录拷到任何机器都能跑**，不写注册表、不装服务、不留全局状态。

## 没有 Node 怎么用

1. **装 Node LTS**（要联网）：`winget install OpenJS.NodeJS.LTS`，或用官网 msi
2. **便携 Node**：下载 `node-vXX-win-x64.zip` 解压，把 `node.exe` 放到 `ocs_tiku\node\node.exe`，`start.bat` 会自动优先使用它
3. **完全不装**：直接用 `start_ps.bat`

---

# 文件清单

| 文件 | 作用 |
|---|---|
| `server.mjs` | 题库网关主体（Node 版，零依赖） |
| `start.bat` | Node 版启动器（自动优先找 `.\node\node.exe`） |
| `deepseek_tiku.ps1` | PowerShell 版网关（零安装兜底，**必须保持 UTF-8 带 BOM**） |
| `start_ps.bat` | PowerShell 版启动器 |
| `config.example.json` | 配置模板（入库，不含 Key） |
| `config.json` | 你自己的配置（含 Key，已被 `.gitignore` 忽略） |
| `题库配置.json` | 直接粘进 OCS 设置的题库配置 |
| `db.json` | 运行后自动生成的答案缓存（不入库） |
| `logs/` | 每日日志（不入库） |
| `.gitignore` | 排除 `config.json`、`db.json`、`logs/` 等 |

---

# 免责声明

本项目仅用于学习与技术研究，请勿用于违反所在平台或学校规定的场景。使用本工具产生的一切后果由使用者自行承担。