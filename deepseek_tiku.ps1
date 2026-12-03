<#
.SYNOPSIS
  DeepSeek 题库网关 —— 纯 PowerShell 版（零安装兜底）
.DESCRIPTION
  系统自带 Windows PowerShell 5.1 就能跑，不需要 Node / Python / npm。
  TcpListener 自建 HTTP 服务（不占 URL ACL，无需管理员），调 DeepSeek 兼容接口，
  把答案翻译成 OCS 网课助手能吃的一串文本。

  用法：
    powershell -ExecutionPolicy Bypass -File deepseek_tiku.ps1
    powershell -ExecutionPolicy Bypass -File deepseek_tiku.ps1 -Mock      # 离线自测
    powershell -ExecutionPolicy Bypass -File deepseek_tiku.ps1 -Port 18081

  题库地址： http://127.0.0.1:18080/tiku
#>
param(
  [int]$Port = 18080,
  [string]$Bind = '127.0.0.1',
  [switch]$Mock,
  [string]$ApiKey = '',
  [string]$Model = 'deepseek-chat',
  [string]$BaseUrl = 'https://api.deepseek.com',
  [int]$TimeoutSec = 45
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }

# ---------------- 配置：命令行 > config.json > 默认 ----------------
$CfgPath = Join-Path $ScriptDir 'config.json'
if (Test-Path $CfgPath) {
  try {
    $cfg = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $PSBoundParameters.ContainsKey('Port') -and $cfg.port) { $Port = [int]$cfg.port }
    if (-not $PSBoundParameters.ContainsKey('Model') -and $cfg.model) { $Model = [string]$cfg.model }
    if (-not $PSBoundParameters.ContainsKey('BaseUrl') -and $cfg.baseUrl) { $BaseUrl = [string]$cfg.baseUrl }
    if (-not $PSBoundParameters.ContainsKey('TimeoutSec') -and $cfg.timeoutMs) { $TimeoutSec = [int]([math]::Floor([int]$cfg.timeoutMs / 1000)) }
    if (-not $ApiKey -and $cfg.apiKey) { $ApiKey = [string]$cfg.apiKey }
  } catch { Write-Host "[warn] config.json 解析失败：$($_.Exception.Message)" -ForegroundColor Yellow }
}
if (-not $ApiKey -and $env:DEEPSEEK_API_KEY) { $ApiKey = $env:DEEPSEEK_API_KEY }
if ($Mock) { $ApiKey = 'mock' }
if ($ApiKey -and ($ApiKey -notmatch '^[\x21-\x7e]+$')) {
  Write-Host '[warn] API Key 含非 ASCII 字符（占位符没替换干净？）' -ForegroundColor Yellow
  $ApiKey = ''
}

# ---------------- 日志 ----------------
function Write-Log([string]$Level, [string]$Msg) {
  $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Msg
  $color = switch ($Level) { 'warn' { 'Yellow' } 'error' { 'Red' } 'ok' { 'Green' } default { 'Gray' } }
  Write-Host $line -ForegroundColor $color
}

# ---------------- 文本工具 ----------------
$PrefixRe = '^\s*[（(【\[]?\s*[A-Za-z]\s*[\.、\)）\]】:：,，]\s*|^\s*[（(【\[]?\s*\d{1,2}\s*[\.、\)）\]】:：,，]\s*|^\s*[①-⑳]\s*'
$CorrectWords = @('是','对','正确','确定','对的','是的','正确的','true','T','yes','1','√','✓')
$IncorrectWords = @('非','否','错','错误','X','×','错的','不对','不正确的','不正确','不是','不是的','false','F','no','0')

function Strip-Prefix([string]$s) {
  if (-not $s) { return '' }
  return ($s -replace $PrefixRe, '').Trim()
}
function Get-Options([string]$optStr) {
  if (-not $optStr) { return @() }
  return @($optStr -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
function Get-Kind([string]$type, $opts) {
  $t = "$type".ToLower()
  if ($t -match 'judge|true_false') { return 'judgement' }
  if ($t -match 'multi') { return 'multiple' }
  if ($t -match 'completion|blank|fill|essay') { return 'completion' }
  if ($t -match 'single|radio|choice') { return 'single' }
  if ($opts.Count -eq 0) { return 'completion' }
  if ($opts.Count -eq 2) {
    $a = Strip-Prefix $opts[0]; $b = Strip-Prefix $opts[1]
    $cWords = @('正确','对','是','√','✓','T','true','1')
    $iWords = @('错误','错','否','×','X','F','false','0')
    if (($cWords -contains $a -or $iWords -contains $a) -and ($cWords -contains $b -or $iWords -contains $b)) { return 'judgement' }
  }
  return 'single'
}

# ---------------- 提示词 ----------------
function Build-Prompt([string]$kind, [string]$title, $opts) {
  $kindName = switch ($kind) {
    'single' { '单选题' } 'multiple' { '多选题' } 'judgement' { '判断题' } default { '填空题/简答题' }
  }
  $lettered = ''
  for ($i = 0; $i -lt $opts.Count; $i++) {
    $lettered += ('{0}. {1}' -f [char](65 + $i), (Strip-Prefix $opts[$i]))
    if ($i -lt $opts.Count - 1) { $lettered += "`n" }
  }
  $fmt = if ($kind -eq 'completion') { '{"text":["第1空答案"],"confidence":0.9}' } else { '{"index":[序号],"confidence":0.9}' }
  $sb = @()
  $sb += "【题型】$kindName"
  $sb += "【题干】$(if($title){$title}else{'(空)'})"
  if ($opts.Count -gt 0) { $sb += "【选项】`n$lettered" }
  $sb += "【输出格式】$fmt"
  return ($sb -join "`n`n")
}
$SystemPrompt = @'
你是中国高校网课与在线考试的资深答题助手，长期处理超星/学习通、智慧树、职教云、中国大学MOOC、雨课堂等平台的题目。
要求：
1. 只输出一个 JSON 对象，不要输出解释、不要 markdown 代码块。
2. 选项序号从 0 开始，按给出的顺序对应 A、B、C、D……
3. 单选题给 1 个序号；多选题给多个序号；判断题给 1 个序号；填空题/简答题给文本。
4. 不确定时也要给出你认为最可能正确的答案，不要留空。
'@

# ---------------- 调用模型 ----------------
function Invoke-DeepSeek([string]$kind, [string]$title, $opts) {
  if ($Mock) {
    if ($kind -eq 'completion') { return @{ text = @('模拟答案'); confidence = 1 } }
    $idx = if ($kind -eq 'multiple') { @(0, [Math]::Min(2, [Math]::Max(0, $opts.Count - 1))) } else { @(0) }
    return @{ index = $idx; confidence = 1 }
  }
  if (-not $ApiKey) { throw '未配置 DeepSeek API Key：config.json 的 apiKey 或环境变量 DEEPSEEK_API_KEY' }

  $url = ($BaseUrl.TrimEnd('/')) + '/chat/completions'
  $payload = @{
    model       = $Model
    messages    = @(
      @{ role = 'system'; content = $SystemPrompt },
      @{ role = 'user'; content = (Build-Prompt $kind $title $opts) }
    )
    temperature = 0
    max_tokens  = 512
    stream      = $false
  }
  if ($Model -notmatch 'reasoner') { $payload['response_format'] = @{ type = 'json_object' } }

  $json = $payload | ConvertTo-Json -Depth 10 -Compress
  $bytes = [Text.Encoding]::UTF8.GetBytes($json)
  $resp = Invoke-WebRequest -Uri $url -Method Post -Body $bytes `
    -Headers @{ 'Authorization' = "Bearer $ApiKey" } `
    -ContentType 'application/json' -TimeoutSec $TimeoutSec -UseBasicParsing
  $data = $resp.Content | ConvertFrom-Json
  $content = $data.choices[0].message.content
  if (-not $content) { throw '模型返回为空' }
  try { return ($content | ConvertFrom-Json) } catch {
    $m = [regex]::Match($content, '\{[\s\S]*\}')
    if ($m.Success) { return ($m.Value | ConvertFrom-Json) }
    throw "模型输出无法解析为 JSON: $($content.Substring(0, [Math]::Min(200, $content.Length)))"
  }
}

# ---------------- 答案组装 ----------------
function Get-Indexes($parsed, [int]$optCount) {
  $nums = New-Object System.Collections.Generic.List[int]
  $add = {
    param($v)
    if ($null -eq $v) { return }
    $s = "$v"
    if ($s -match '^\s*\d+\s*$') { $nums.Add([int]$s); return }
    foreach ($ch in $s.ToUpper().ToCharArray()) {
      if ($ch -ge [char]'A' -and $ch -le [char]'Z') { $nums.Add([int]$ch - 65) }
    }
  }
  if ($null -ne $parsed.index) {
    if ($parsed.index -is [Array]) { foreach ($v in $parsed.index) { & $add $v } } else { & $add $parsed.index }
  } elseif ($null -ne $parsed.answer) {
    if ($parsed.answer -is [Array]) { foreach ($v in $parsed.answer) { & $add $v } } else { & $add $parsed.answer }
  }
  if ($nums.Count -eq 0) { return @() }

  $hasZero = $nums -contains 0
  $hasOverflow = $false
  foreach ($n in $nums) { if ($n -ge $optCount) { $hasOverflow = $true } }
  $fixed = @()
  foreach ($n in $nums) {
    if (-not $hasZero -and $hasOverflow) { $fixed += ($n - 1) } else { $fixed += $n }
  }
  return @($fixed | Where-Object { $_ -ge 0 -and $_ -lt $optCount } | Select-Object -Unique | Sort-Object)
}

function Get-JudgementWord([string]$optionLine) {
  $t = (Strip-Prefix $optionLine) -replace '[。\s]', ''
  if ($CorrectWords -contains $t) { return '正确' }
  if ($IncorrectWords -contains $t) { return '错误' }
  return $(if ($t) { $t } else { '正确' })
}

function Compose-Answer([string]$kind, $opts, $parsed) {
  if ($kind -eq 'completion') {
    $texts = @()
    if ($parsed.text) { $texts = @($parsed.text) }
    elseif ($parsed.answer) { $texts = @($parsed.answer) }
    $clean = @($texts | ForEach-Object { "$_".Trim().Trim('"', "'") } | Where-Object { $_ })
    if ($clean.Count -eq 0) { return @{ answer = ''; answers = @() } }
    return @{ answer = ($clean -join '#'); answers = $clean }
  }

  $idx = Get-Indexes $parsed $opts.Count
  if ($idx.Count -eq 0) {
    $t = if ($parsed.text) { "$($parsed.text)" } else { "$($parsed.answer)" }
    if ($t -and $t -ne '') { return @{ answer = $t.Trim(); answers = @($t.Trim()) } }
    return @{ answer = ''; answers = @() }
  }

  if ($kind -eq 'judgement') {
    $line = if ($idx[0] -lt $opts.Count) { $opts[$idx[0]] } else { $opts[0] }
    $w = Get-JudgementWord $line
    return @{ answer = $w; answers = @($w) }
  }

  $picked = @()
  foreach ($i in $idx) { if ($i -lt $opts.Count) { $picked += $opts[$i] } }
  return @{ answer = ($picked -join '#'); answers = $picked }
}

# ---------------- 主逻辑 ----------------
$script:Cache = @{}

function Resolve-Question($payload) {
  $title = "$($payload.title)$($payload.question)"
  $title = $title.Trim()
  $opts = Get-Options "$($payload.options)"
  $kind = Get-Kind "$($payload.type)" $opts

  $key = ($kind + '|' + ($title -replace '\s', '') + '|' + (($opts | ForEach-Object { Strip-Prefix $_ }) -join '|'))
  if ($script:Cache.ContainsKey($key)) {
    $c = $script:Cache[$key]
    return @{ code = 1; question = $title; answer = $c.answer; answers = $c.answers; kind = $kind; cached = $true; source = 'cache' }
  }

  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    $parsed = Invoke-DeepSeek $kind $title $opts
    $composed = Compose-Answer $kind $opts $parsed
    $sw.Stop()
    $res = @{
      code     = $(if ($composed.answer) { 1 } else { 0 })
      question = $title
      answer   = $composed.answer
      answers  = $composed.answers
      kind     = $kind
      source   = $(if ($Mock) { 'mock' } else { $Model })
      elapsed  = $sw.ElapsedMilliseconds
    }
    if ($composed.answer) { $script:Cache[$key] = @{ answer = $composed.answer; answers = $composed.answers } }
    Write-Log 'ok' ("{0} OK {1}ms | {2} => {3}" -f $kind, $sw.ElapsedMilliseconds, $title.Substring(0, [Math]::Min(36, $title.Length)), $composed.answer)
    return $res
  } catch {
    $sw.Stop()
    $msg = $_.Exception.Message
    if ($msg -match 'underlying connection was closed|基础连接已经关闭|credential|SSL|TLS|安全程序包') {
      $msg = '本机 SChannel 异常（SecurityProviders 缺少 schannel.dll），PowerShell 无法访问 HTTPS。请改用 start.bat（Node 版）；修复方法见启动窗口的红字提示。'
    }
    Write-Log 'error' "$msg"
    return @{ code = 0; question = $title; answer = ''; msg = $msg }
  }
}

# ---------------- 最小 HTTP 服务 ----------------
function Send-Head($stream) {
  $head = "HTTP/1.1 200 OK`r`nContent-Type: application/json; charset=utf-8`r`nAccess-Control-Allow-Origin: *`r`nAccess-Control-Allow-Headers: *`r`nAccess-Control-Allow-Methods: GET,POST,HEAD,OPTIONS`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
  $hb = [Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($hb, 0, $hb.Length)
  $stream.Flush()
}
function Send-Response($stream, [string]$json) {
  $body = [Text.Encoding]::UTF8.GetBytes($json)
  $head = "HTTP/1.1 200 OK`r`nContent-Type: application/json; charset=utf-8`r`nAccess-Control-Allow-Origin: *`r`nAccess-Control-Allow-Headers: *`r`nAccess-Control-Allow-Methods: GET,POST,OPTIONS`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n"
  $hb = [Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($hb, 0, $hb.Length)
  $stream.Write($body, 0, $body.Length)
  $stream.Flush()
}

function Read-Request($stream) {
  $buf = New-Object byte[] 4096
  $all = New-Object System.Collections.Generic.List[byte]
  $headerEnd = -1
  while ($true) {
    $n = $stream.Read($buf, 0, $buf.Length)
    if ($n -le 0) { break }
    for ($i = 0; $i -lt $n; $i++) { $all.Add($buf[$i]) }
    $arr = $all.ToArray()
    for ($i = 0; $i -le $arr.Length - 4; $i++) {
      if ($arr[$i] -eq 13 -and $arr[$i+1] -eq 10 -and $arr[$i+2] -eq 13 -and $arr[$i+3] -eq 10) { $headerEnd = $i; break }
    }
    if ($headerEnd -ge 0) { break }
  }
  if ($headerEnd -lt 0) { return $null }

  $headerText = [Text.Encoding]::ASCII.GetString($all.ToArray(), 0, $headerEnd)
  $lines = $headerText -split "`r`n"
  $requestLine = $lines[0]
  $cl = 0
  foreach ($ln in $lines) { if ($ln -match '(?i)^Content-Length:\s*(\d+)') { $cl = [int]$Matches[1] } }

  $need = $headerEnd + 4 + $cl
  while ($all.Count -lt $need) {
    $n = $stream.Read($buf, 0, $buf.Length)
    if ($n -le 0) { break }
    for ($i = 0; $i -lt $n; $i++) { $all.Add($buf[$i]) }
  }
  $arr = $all.ToArray()
  $bodyText = ''
  if ($cl -gt 0 -and ($headerEnd + 4 + $cl) -le $arr.Length) {
    $bodyText = [Text.Encoding]::UTF8.GetString($arr, $headerEnd + 4, $cl)
  }
  $parts = $requestLine -split ' '
  return @{ method = $parts[0]; path = $parts[1]; body = $bodyText }
}

# ---------------- 启动 ----------------
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Parse($Bind), $Port)
try {
  $listener.Start()
} catch {
  Write-Host ""
  Write-Host "============================================================" -ForegroundColor Red
  Write-Host (" [启动失败] 端口 {0} 已被占用，无法监听 {1}" -f $Port, $Bind) -ForegroundColor Red
  Write-Host " 多半是 node 版 start.bat 还在后台/另一个窗口跑着。" -ForegroundColor Yellow
  Write-Host " 处理：关掉那个窗口，或执行  netstat -ano | findstr :$Port  查占用进程" -ForegroundColor Yellow
  Write-Host "============================================================" -ForegroundColor Red
  Write-Host ""
  Write-Host $_.Exception.Message -ForegroundColor DarkGray
  exit 1
}
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host (" DeepSeek 题库网关 (PowerShell 版)  http://{0}:{1}/tiku" -f $Bind, $Port) -ForegroundColor Cyan
Write-Host (" 模型: {0}  |  模式: {1}" -f $Model, $(if ($Mock) { 'MOCK 离线' } else { '真实调用' })) -ForegroundColor Cyan
if (-not $Mock -and -not $ApiKey) { Write-Host ' [warn] 还没配 API Key（-ApiKey 参数 / config.json / 环境变量）' -ForegroundColor Yellow }
Write-Host ' 关闭此窗口即停止服务' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan

# ---- HTTPS 能力自检：精简系统常把 schannel.dll 从安全程序包里摘掉 ----
$secProv = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders' -ErrorAction SilentlyContinue).SecurityProviders
$lsaPkgs = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -Name 'Security Packages' -ErrorAction SilentlyContinue).'Security Packages'
$schannelBad = $false
if ($secProv -and ($secProv -notmatch 'schannel\.dll')) { $schannelBad = $true }
if ($lsaPkgs -and -not (@($lsaPkgs) -contains 'schannel')) { $schannelBad = $true }
if ($lsaPkgs -and @($lsaPkgs).Count -gt 0 -and "$(@($lsaPkgs)[0])" -ne '') { $schannelBad = $true }
if ($schannelBad) {
  Write-Host ''
  Write-Host ' [!!] 本机缺 schannel.dll，这个版本在这台机器上答不了题' -ForegroundColor Red
  Write-Host "      SecurityProviders = $secProv" -ForegroundColor DarkGray
  Write-Host "      Lsa\Security Packages = [" + (@($lsaPkgs) -join ", ") + "]" -ForegroundColor DarkGray
  Write-Host '      具体表现：OCS 题库面板可能显示绿字「连接成功」，但每道题都返回「未搜到答案」。' -ForegroundColor Red
  Write-Host '      原因：PowerShell/.NET 走 Windows SChannel，而 schannel.dll 没注册进安全程序包。' -ForegroundColor DarkGray
  Write-Host '' 
  Write-Host '      >>> 请直接关掉本窗口，改用 start.bat（Node 版，走 OpenSSL 不受影响）<<<' -ForegroundColor Green
  Write-Host ''
  Write-Host '      真想修本机（管理员 PowerShell，改完重启系统，先记下原值）：' -ForegroundColor Yellow
  Write-Host '        Set-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders" -Name SecurityProviders -Value "credssp.dll, schannel.dll, msapsspc.dll, digest.dll, msnsspc.dll"' -ForegroundColor Yellow
  Write-Host ''
}

try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    try {
      $client.ReceiveTimeout = 10000
      $stream = $client.GetStream()
      $req = Read-Request $stream
      if ($null -eq $req) { continue }
      $logPath = $req.path
      if ($logPath.Length -gt 60) { $logPath = $logPath.Substring(0, 60) + "..." }
      Write-Log "info" ("{0} {1}" -f $req.method, $logPath)

      $path = ($req.path -split '\?')[0]
      $query = @{}
      if ($req.path -match '\?(.*)$') {
        foreach ($kv in ($Matches[1] -split '&')) {
          if ($kv -match '^([^=]+)=(.*)$') { $query[[uri]::UnescapeDataString($Matches[1])] = [uri]::UnescapeDataString($Matches[2]) }
        }
      }

      if ($req.method -eq 'OPTIONS') { Send-Response $stream '{}'; continue }
      if ($req.method -eq 'HEAD') { Send-Head $stream; continue }

      if ($path -eq '/' -or $path -eq '/health') {
        Send-Response $stream (@{ ok = $true; service = 'deepseek-tiku-gateway-ps'; model = $(if ($Mock) { 'mock' } else { $Model }); cacheSize = $script:Cache.Count } | ConvertTo-Json -Compress)
        continue
      }
      if ($path -eq '/stats') {
        Send-Response $stream (@{ cacheSize = $script:Cache.Count; model = $Model; mock = [bool]$Mock; engine = 'powershell' } | ConvertTo-Json -Compress)
        continue
      }
      if ($path -eq '/shutdown') {
        Send-Response $stream '{"ok":true}'
        $client.Close()
        break
      }
      if ($path -eq '/tiku' -or $path -eq '/search' -or $path -eq '/api/tiku') {
        $payload = @{}
        if ($req.method -eq 'GET') {
          $payload.title = $query['title']; $payload.options = $query['options']; $payload.type = $query['type']
        } else {
          $raw = $req.body
          if ($raw -and $raw.TrimStart().StartsWith('{')) {
            try { $o = $raw | ConvertFrom-Json; $payload.title = $o.title; $payload.question = $o.question; $payload.options = $o.options; $payload.type = $o.type } catch { }
          } elseif ($raw) {
            foreach ($kv in ($raw -split '&')) {
              if ($kv -match '^([^=]+)=(.*)$') { $payload[[uri]::UnescapeDataString($Matches[1])] = [uri]::UnescapeDataString($Matches[2]) }
            }
          }
        }
        if (-not $payload.title -and -not $payload.question) {
          Send-Response $stream '{"code":0,"question":"","answer":"","msg":"缺少 title"}'
          continue
        }
        $result = Resolve-Question $payload
        Send-Response $stream ($result | ConvertTo-Json -Depth 6 -Compress)
        continue
      }

      Send-Response $stream '{"code":0,"msg":"not found"}'
    } catch {
      Write-Log 'error' "$($_.Exception.Message)"
    } finally {
      try { $client.Close() } catch { }
    }
  }
} finally {
  $listener.Stop()
  Write-Log 'warn' '服务已停止'
}