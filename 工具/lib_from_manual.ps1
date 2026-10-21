# =============================================================================
#  lib_from_manual.ps1 —— 从《手册指令表.json》生成"手册推导版"指令库
#
#  产物：引擎\lib\instructions_manual.json
#
#  ⚠ 定位与边界（很重要，别误解这份产物）：
#    这里生成的每一条都标 verify="手册" —— 引脚名/方向/类型是从【西门子官方手册】
#    的参数表和 SCL 签名推导出来的，**没有在本机 TIA 上实测过**。手册不写
#    Part 名字符串、不写 Version、不写哪些脚是"必需接线"。所以：
#      · 它的作用是"让引擎认识这条指令、并给出一份靠谱的起点"
#      · 第一次在真机用某条指令，请用 工具\collect_instruction.ps1 对账
#      · 引擎在编译用到 verify≠实测 的指令时会【打印警告】，提醒你对账
#    精确到脚的官方原文在 指令资料\手册指令总表.md（每条都带 PDF 页码）。
#
#  分层与优先级（引擎 ladc.ps1 按这个顺序解析）：
#    1. 引擎\lib\instructions_collected.json  实测采集（collect_instruction.ps1 -Merge 写）
#    2. 引擎\lib\instructions.json             人工整理/已实测（57 条，不动它）
#    3. 引擎\lib\instructions_manual.json      本脚本生成（全量，手册推导）
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File lib_from_manual.ps1 `
#        -Catalog "..\指令资料\手册指令表.json" `
#        -Curated "..\引擎\lib\instructions.json" `
#        -Out     "..\引擎\lib\instructions_manual.json"
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Catalog,
    [Parameter(Mandatory = $true)][string]$Curated,
    [Parameter(Mandatory = $true)][string]$Out,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# 0) 标题里出现、但【不是指令名】的大写词
#    （模块名、协议名、SCL 语句、编程语言名……）
# ---------------------------------------------------------------------------
$notInstr = @(
    'LAD', 'FBD', 'SCL', 'STL', 'DB', 'CPU', 'IO', 'PLC', 'HMI', 'LED', 'IP', 'MAC',
    'TCP', 'UDP', 'RTU', 'ASCII', 'API', 'AS', 'CM', 'CP', 'DP', 'GSM', 'GPRS', 'LTE',
    'HTML', 'ID', 'ISO', 'DNS', 'CB', 'GSD', 'IRC', 'CSV', 'XML', 'JSON', 'WEB',
    'PROFINET', 'PROFIBUS', 'MODBUS', 'CAN', 'HSC', 'PWM', 'PTO', 'RTD', 'TC', 'SM',
    'SB', 'DC', 'AC', 'PSU', 'RAM', 'ROM', 'MM', 'RSS', 'HTTPS', 'OPC', 'UA', 'TIA',
    'STEP', 'PID', 'TO', 'MC', 'PO', 'S7', 'PLC', 'OPEN', 'USER', 'RT', 'ARRAY',
    # SCL 语句（只能在 SCL 里用，LAD 里没有对应的框）
    'IF', 'THEN', 'ELSE', 'ELSIF', 'CASE', 'FOR', 'WHILE', 'DO', 'REPEAT', 'UNTIL',
    'CONTINUE', 'EXIT', 'GOTO', 'RETURN', 'END', 'BEGIN', 'VAR', 'TYPE', 'OF', 'NOT',
    'TRUE', 'FALSE', 'AND', 'OR', 'XOR', 'MOD'
)

# 已知需要背景 DB（FB）的指令名模式
$fbPatterns = @(
    '^MC_', '^PID_', '^TON$', '^TOF$', '^TP$', '^TONR$', '^RTM$',
    '^CTU$', '^CTD$', '^CTUD$', '^RDREC$', '^WRREC$', '^RALRM$',
    '^GET$', '^PUT$', '^TSEND', '^TRCV', '^TCON', '^TDISCON', '^T_DIAG$',
    '^USS_', '^MB_', '^Modbus', '^RCV_PTP$', '^SEND_PTP$', '^PORT_CFG$',
    '^CTRL_', '^TM_', '^ATTACH$', '^DETACH$', '^CREATE_DB$', '^DELETE_DB$',
    '^READ_DBL$', '^WRIT_DBL$', '^ATTR_DB$', '^Gen_UsrMsg$'
)

# ---------------------------------------------------------------------------
# 0.1) 引脚类型（欠账 B）
#   手册的「参数的数据类型」表里【本来就有每个脚的数据类型】，manual_catalog.ps1 已经把
#   它抽成了 catalog[].pins[].type。以前的生成器把这些类型全丢了、统一写成 in:Any，
#   后果：① 字面量操作数拿不到正确的 ConstantType（例如 Word 脚上写 3 会被当 Int）
#         ② 引擎推 TemplateValue 时，"库里引脚类型不是 Any"这条兜底路径失效
#   现在：只要手册给的类型是【合法 IEC 类型名】就用它，否则仍然退回 Any。
#   ⚠ 手册的抽取结果有噪声（有的行把整段说明当成"类型"），所以必须用白名单过滤，
#     不能见到什么写什么。
# ---------------------------------------------------------------------------
$validTypes = @(
    'Bool', 'Byte', 'SInt', 'USInt', 'Int', 'UInt', 'DInt', 'UDInt', 'LInt', 'ULInt',
    'Word', 'DWord', 'LWord', 'Char', 'WChar', 'Real', 'LReal',
    'Time', 'LTime', 'Date', 'Time_Of_Day', 'Date_And_Time', 'DTL', 'S5Time',
    'String', 'WString', 'Variant', 'Any', 'Pointer', 'Void'
)
# 手册里的大小写/写法归一化（例如 UDINT → UDInt）
$typeNormalize = @{
    'UDINT' = 'UDInt'; 'USINT' = 'USInt'; 'UINT' = 'UInt'; 'DINT' = 'DInt'
    'LINT' = 'LInt'; 'ULINT' = 'ULInt'; 'SINT' = 'SInt'; 'LREAL' = 'LReal'
    'WSTRING' = 'WString'; 'LDATE' = 'LDate'; 'LTIME' = 'LTime'
    'TIME_OF_DAY' = 'Time_Of_Day'; 'DATE_AND_TIME' = 'Date_And_Time'
    'S5TIME' = 'S5Time'; 'DTL' = 'DTL'; 'BOOL' = 'Bool'; 'BYTE' = 'Byte'
    'WORD' = 'Word'; 'DWORD' = 'DWord'; 'LWORD' = 'LWord'; 'CHAR' = 'Char'
    'WCHAR' = 'WChar'; 'STRING' = 'String'; 'REAL' = 'Real'; 'TIME' = 'Time'
    'DATE' = 'Date'; 'INT' = 'Int'; 'DINT_T' = 'DInt'
}

# 把一个"手册里抽出来的类型字符串"归一化成合法 IEC 类型名；不是就返回 $null
function Get-CleanType([string]$raw) {
    if (-not $raw) { return $null }
    $t = $raw.Trim()
    if ($t -eq '') { return $null }
    # 手册里只出现一次的类型名（去掉首尾标点/空白）
    $t = $t.Trim(' ', '.', '，', '。', ',', ';', '：', ':')
    if ($t -eq '') { return $null }
    if ($validTypes -contains $t) { return $t }
    $u = $t.ToUpperInvariant()
    if ($typeNormalize.ContainsKey($u)) { return $typeNormalize[$u] }
    return $null
}

# 少数真实指令名不带下划线也不是全大写（手册第 9.2.5 / 9.7 章那些），单独列出来。
# ⚠ 注意：PowerShell 的 -match 默认【大小写不敏感】，判断大小写必须用 -cmatch。
#   这里踩过一次：本想用 '^[A-Z][a-z]' 滤掉驼峰英文单词，结果 ABS / CONCAT 这些
#   全被判成驼峰滤掉了 —— 554 个小节最后只剩 8 条。
$camelKnown = @(
    'DeviceStates', 'ModuleStates', 'GetSymbolName', 'GetSymbolPath', 'GetInstanceName',
    'GetInstancePath', 'GetBlockName', 'GetStationInfo', 'Get_Name', 'Get_IM_Data',
    'Gen_UsrMsg', 'T_RESET', 'T_DIAG'
)

# MC_*/PID_* 里在 TIA 中本来就是"可选"的输入脚（不接就用默认值）。
# 这些脚如果都标成 req，写运动控制/PID 程序会被迫给每个脚塞值，完全没法用。
$optionalPins = @(
    'STARTMODE', 'STOPMODE', 'DIRECTION', 'POSITIONCONTROLLED', 'BUFFERMODE',
    'ACCELERATION', 'DECELERATION', 'JERK', 'DYNAMICMODE',
    'MANUALENABLE', 'MANUALVALUE', 'DISTURBANCE', 'SETPOINTLIMIT_H', 'SETPOINTLIMIT_L',
    'INPUTWARNING_H', 'INPUTWARNING_L', 'MODEACTIVATE', 'ERRORACK'
)

# 引脚排序：主键 = 手册参数表里的行序，次键 = 原始序号（保证确定性）
# ⚠ PS 5.1 的 Sort-Object 不稳定，键全相同时会打乱顺序，所以必须带次键。
function Sort-Pins($list, $ordMap) {
    $tmp = @()
    $i = 0
    foreach ($p in @($list)) {
        $k = ([string]$p).ToUpperInvariant()
        $o = 9999
        if ($ordMap.ContainsKey($k)) { $o = [int]$ordMap[$k] }
        $tmp += [pscustomobject]@{ n = $p; o = $o; i = $i }
        $i++
    }
    return @($tmp | Sort-Object -Property @{ Expression = { $_.o } }, @{ Expression = { $_.i } } | ForEach-Object { $_.n })
}

# 章节号 → 分类
function Get-Category([string]$sec) {
    $p = $sec -split '\.'
    $a = $p[0]; $b = ''
    if ($p.Count -gt 1) { $b = $p[1] }
    if ($a -eq '8') {
        switch ($b) {
            '1' { return '位逻辑' } '2' { return '定时器' } '3' { return '计数器' }
            '4' { return '比较' } '5' { return '数学' } '6' { return '移动' }
            '7' { return '转换' } '8' { return '程序控制' } '9' { return '字逻辑' }
            default { return '基本指令' }
        }
    }
    if ($a -eq '9') {
        switch ($b) {
            '1' { return '日期时间' } '2' { return '字符串' } '3' { return '分布式IO' }
            '4' { return '中断' } '5' { return '中断' } '6' { return '报警' }
            '7' { return '诊断' } '8' { return '脉冲' } '9' { return '配方数据日志' }
            '10' { return '数据块控制' } '11' { return '地址处理' }
            default { return '扩展指令' }
        }
    }
    if ($a -eq '10') {
        if ($b -eq '1') { return '高速计数' }
        if ($b -eq '2') { return 'PID控制' }
        if ($b -eq '3') { return '运动控制' }
        return '工艺指令'
    }
    if ($a -eq '11') { return '通信' }
    if ($a -eq '13') { return '点对点串口' }
    return '其它'
}

# ---------------------------------------------------------------------------
# 0.2) 【不是 LAD 指令】黑名单（2026-10-10 加）
#   手册抽取会把【小节标题 / 数据类型名 / 选型名 / 协议名】也当成指令，生成一条
#   "只有 en/eno 两个脚"的假条目。真机 TIA 对这些一律报
#     An instruction with the name 'PEEK' cannot be found
#   名单放在 引擎\lib\not_lad_instructions.json（数据文件，可人工增删）；
#   这里读它、生成时剔掉。引擎 引擎\ladc.ps1 也读同一份，用户写错时给可执行的答复。
# ---------------------------------------------------------------------------
$notLad = New-Object System.Collections.ArrayList
$notLadFile = Join-Path (Split-Path -Parent $Out) 'not_lad_instructions.json'
if (Test-Path -LiteralPath $notLadFile) {
    try {
        $nlDoc = [IO.File]::ReadAllText($notLadFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($r in @($nlDoc.rules)) { if ($r.match) { [void]$notLad.Add([string]$r.match) } }
        Write-Output ('  [黑名单] 读入 ' + $notLad.Count + ' 条规则 ← ' + $notLadFile)
    } catch {
        Write-Output ('  [黑名单] 读取失败（忽略）：' + $_.Exception.Message)
    }
} else {
    Write-Output ('  [黑名单] 没有 ' + $notLadFile + '（跳过）')
}
function Test-NotLad([string]$n) {
    foreach ($re in $notLad) { if ($n -match $re) { return $true } }
    return $false
}

# ---------------------------------------------------------------------------
# 1) 读入
# ---------------------------------------------------------------------------
$cat = [IO.File]::ReadAllText($Catalog, [Text.Encoding]::UTF8) | ConvertFrom-Json
$cur = $null
if (Test-Path -LiteralPath $Curated) { $cur = [IO.File]::ReadAllText($Curated, [Text.Encoding]::UTF8) | ConvertFrom-Json }

$curatedNames = @{}
if ($cur -and $cur.instructions) {
    foreach ($p in $cur.instructions.PSObject.Properties) {
        if ($p.Name -like '_*') { continue }
        $curatedNames[$p.Name] = $true
        $al = $null
        try { $al = $p.Value.aliases } catch { }
        if ($al) { foreach ($x in @($al)) { $curatedNames["$x"] = $true } }
    }
}

# ---------------------------------------------------------------------------
# 2) 第一遍：把每个指令名在所有小节里的"证据"收集起来
#    ⚠ 为什么要分两遍：同一条指令在手册里会出现好几次（概览节 + 详细节），
#      概览节往往一个引脚都抽不到。按"第一次出现"就定稿的话，PID_Compact
#      会只剩下一个 en。所以一个名字要收集所有候选，最后挑引脚最全的那份。
# ---------------------------------------------------------------------------
$cands = @{}     # name -> list of candidate

foreach ($rec in $cat.catalog) {
    # --- 指令名：① 标题里的大写标识符 ---
    $names = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches([string]$rec.title, '(?<![\w])([A-Za-z][A-Za-z0-9_]{1,40})(?![\w])')) {
        $n = $m.Groups[1].Value
        if ($n -cnotmatch '^[A-Z]') { continue }                  # 必须以大写字母开头（-c = 大小写敏感）
        if ($n.Length -lt 3) { continue }
        if ($notInstr -contains $n.ToUpperInvariant()) { continue }
        # 只接受"像指令名"的：全大写（ABS/CONCAT/TONR）或带下划线（MC_Power/CTRL_HSC_EXT/RD_SINFO）
        $looksLikeInstr = ($n -cmatch '^[A-Z][A-Z0-9_]*$') -or ($n -cmatch '_') -or ($camelKnown -contains $n)
        if (-not $looksLikeInstr) { continue }
        if (-not $names.Contains($n)) { [void]$names.Add($n) }
    }

    # --- 引脚证据：SCL 签名 ---
    $sigIn = New-Object System.Collections.ArrayList
    $sigOut = New-Object System.Collections.ArrayList
    foreach ($sp in @($rec.sigPins)) {
        if (-not $sp.name) { continue }
        if ($sp.dir -eq 'inout') { continue }
        if ($sp.dir -eq 'in') { if (-not $sigIn.Contains($sp.name)) { [void]$sigIn.Add($sp.name) } }
        elseif ($sp.dir -eq 'out') { if (-not $sigOut.Contains($sp.name)) { [void]$sigOut.Add($sp.name) } }
    }

    # --- 引脚证据：参数表。同时拿到【手册里的原始大小写】和【手册里的排列顺序】
    #     ⚠ 大小写这条很关键：SCL 签名里写的是小写 req/record，
    #       而 TIA 的 LAD 引脚是大写 REQ/RECORD。引脚名大小写敏感，写错了会
    #       报 "The connection with the name 'REQ' is not connected"。
    $order = @{}
    $orig = @{}
    $idx = 0
    foreach ($pt in @($rec.paramTables)) {
        foreach ($row in @($pt.rows)) {
            if (-not $row.param) { continue }
            foreach ($nm in @([regex]::Matches($row.param, '[A-Za-z_][A-Za-z0-9_]*') | ForEach-Object { $_.Value })) {
                $k = $nm.ToUpperInvariant()
                if (-not $order.ContainsKey($k)) { $order[$k] = $idx; $idx++ }
                # 参数表里的写法优先（它就是 LAD 框上的字）
                if (-not $orig.ContainsKey($k)) { $orig[$k] = $nm }
            }
        }
    }

    # --- 引脚类型（欠账 B）：从 catalog 的 pins[] 里取"这个脚是什么数据类型" ---
    #     catalog[].pins[] 是 manual_catalog.ps1 从「参数的数据类型」表还原出来的，
    #     形如 { name:"IN1/IN2", names:["IN1","IN2"], dir:"in", type:"Bool" }。
    #     同名的多个来源取【第一个合法的】—— 手册表格顺序就是权威顺序。
    $types = @{}
    foreach ($cp in @($rec.pins)) {
        $ct = Get-CleanType ([string]$cp.type)
        if (-not $ct) { continue }
        foreach ($nm in @($cp.names)) {
            if (-not $nm) { continue }
            $k = ([string]$nm).ToUpperInvariant()
            if (-not $types.ContainsKey($k)) { $types[$k] = $ct }
        }
        if (-not $cp.names -and $cp.name) {
            $k = ([string]$cp.name).ToUpperInvariant()
            if (-not $types.ContainsKey($k)) { $types[$k] = $ct }
        }
    }

    # --- 指令名②：从指令表的 FB 调用写法 `"DB".NAME(` 里补（有些小节标题里没有名字）---
    $rawAll = ''
    foreach ($it in @($rec.instrTables)) { $rawAll += (($it.raw) -join "`n") }
    foreach ($m in [regex]::Matches($rawAll, '"[^"]+"\s*\.\s*([A-Za-z_][A-Za-z0-9_]{2,40})\s*\(')) {
        $n = $m.Groups[1].Value
        if ($notInstr -contains $n.ToUpperInvariant()) { continue }
        if (-not $names.Contains($n)) { [void]$names.Add($n) }
    }

    if ($names.Count -eq 0) { continue }

    $isFb = $false
    foreach ($n in $names) {
        if ($rawAll -match ('"[^"]+"\s*\.\s*' + [regex]::Escape($n) + '\s*\(')) { $isFb = $true }
        foreach ($pat in $fbPatterns) { if ($n -match $pat) { $isFb = $true } }
    }

    foreach ($name in $names) {
        if (-not $cands.ContainsKey($name)) { $cands[$name] = New-Object System.Collections.ArrayList }
        [void]$cands[$name].Add(@{
                sec = $rec.sec; page = $rec.page; title = $rec.title
                sigIn = @($sigIn); sigOut = @($sigOut)
                order = $order; orig = $orig; isFb = $isFb; types = $types
            })
    }
}

# 查一个引脚的声明类型：手册参数表里有就用它，没有就退回 Any（保持原来的保守行为）。
# 引脚名大小写以 normIn/normOut 里的写法为准，查表统一按大写匹配。
function Get-PinType([string]$pin, $typeMap) {
    if ($typeMap) {
        $k = $pin.ToUpperInvariant()
        if ($typeMap.ContainsKey($k)) { return $typeMap[$k] }
    }
    return 'Any'
}

# ---------------------------------------------------------------------------
# 3) 第二遍：每个名字挑引脚最全的候选，生成条目
# ---------------------------------------------------------------------------
$entries = [ordered]@{}
$skipped = New-Object System.Collections.ArrayList
$notLadHit = New-Object System.Collections.ArrayList

foreach ($name in ($cands.Keys | Sort-Object)) {
    if ($curatedNames.ContainsKey($name)) { [void]$skipped.Add($name); continue }
    # 黑名单：不是 LAD 指令的（小节标题 / 数据类型 / 选型名 / 协议名）直接不生成条目
    if (Test-NotLad $name) { [void]$notLadHit.Add($name); continue }
    $best = $null; $bestScore = -1
    foreach ($c in $cands[$name]) {
        $score = @($c.sigIn).Count + @($c.sigOut).Count
        if ($score -gt $bestScore) { $bestScore = $score; $best = $c }
    }
    if ($null -eq $best) { continue }
    $rec = $best

    # 引脚名统一用"手册参数表的写法"（它就是 LAD 框上的字），拿不到才退回签名写法
    $normIn = New-Object System.Collections.ArrayList
    $normOut = New-Object System.Collections.ArrayList
    foreach ($p in @($rec.sigIn)) {
        $k = $p.ToUpperInvariant()
        $nm = $(if ($rec.orig.ContainsKey($k)) { $rec.orig[$k] } else { $p })
        if (-not $normIn.Contains($nm)) { [void]$normIn.Add($nm) }
    }
    foreach ($p in @($rec.sigOut)) {
        $k = $p.ToUpperInvariant()
        $nm = $(if ($rec.orig.ContainsKey($k)) { $rec.orig[$k] } else { $p })
        if (-not $normOut.Contains($nm)) { [void]$normOut.Add($nm) }
    }
    # 按手册参数表的行序排列（那基本就是 LAD 框上从上到下的顺序）。
    # ⚠ PS 5.1 的 Sort-Object 【不稳定】：如果所有排序键都相同，顺序会被打乱。
    #   所以键里必须再带一个"原始序号"兜底，保证结果确定。
    $normIn = Sort-Pins $normIn $rec.order
    $normOut = Sort-Pins $normOut $rec.order

    # ⚠ 大小写修正：手册的 SCL 签名大小写不敏感，很多通信/分布式 IO 功能块写成了
    #   全小写（req / mlen / record / done），而 TIA 的 LAD 引脚是【大写】
    #   （REQ / MLEN / RECORD / DONE）。引脚名大小写敏感，写错就是
    #   "The connection with the name 'REQ' is not connected"。
    #   判据：功能块 + 引脚里出现了"全小写开头的名字"，但【没有】出现驼峰式名字
    #   （Axis / Enable / JogForward 这种）→ 说明这个块本来就是大写风格，统一转大写。
    #   这样 MC_*/PID_* 那些混合大小写的块不会被误伤。
    $hasLowerStart = $false
    $hasTitleCase = $false
    foreach ($p in (@($normIn) + @($normOut))) {
        if ($p -cmatch '^[a-z]') { $hasLowerStart = $true }
        elseif ($p -cmatch '^[A-Z][a-z]') { $hasTitleCase = $true }
    }
    if ($rec.isFb -and $hasLowerStart -and -not $hasTitleCase) {
        $normIn = @($normIn | ForEach-Object { $_.ToUpperInvariant() })
        $normOut = @($normOut | ForEach-Object { $_.ToUpperInvariant() })
    }

    $pins = New-Object System.Collections.ArrayList
    [void]$pins.Add('en   in:Bool:req')
    foreach ($pin in $normIn) {
        if ($pin -match '^(?i)en$') { continue }
        # 默认标 req：宁可让写 IR 的人多接一根线，也不要生成缺连线的 XML
        # 让博图报 "The connection with the name 'X' is not connected"。
        # 例外：MC_*/PID_* 的这几个脚在 TIA 里本来就是可选的（不接就用默认值），
        # 全标 req 的话运动控制/PID 程序会变得完全没法写。
        $flag = ':req'
        if ($optionalPins -contains $pin.ToUpperInvariant()) { $flag = ':opt' }
        [void]$pins.Add(($pin.PadRight(14) + ' in:' + (Get-PinType $pin $rec.types) + $flag))
    }
    foreach ($pin in $normOut) {
        if ($pin -match '^(?i)eno$') { continue }
        [void]$pins.Add(($pin.PadRight(14) + ' out:' + (Get-PinType $pin $rec.types)))
    }
    $hasEno = -not ($name -match '^(?i)(MC_|PID_)')
    if ($hasEno) { [void]$pins.Add('eno  out:Bool') }

    # --- chain：串联条件默认接到哪个脚 ---
    # ⚠ 别用「脚本块 + & 调用」放在 -and 两边：& 的实参边界会和 -and 打架，
    #   结果不可预期（踩过：LEN 的 chain.use 莫名变成了 IN）。
    #   老老实实用哈希表 + ContainsKey。
    $pinSet = @{}
    foreach ($p in (@($normIn) + @($normOut))) { $pinSet[$p.ToUpperInvariant()] = $true }
    $isTimer = ($name -match '^(?i)(TON|TOF|TP|TONR)$')
    if ($name -match '^(?i)MC_' -and $pinSet.ContainsKey('EXECUTE')) {
        $chain = @{ 'in' = 'en'; 'out' = ''; 'use' = 'Execute' }
    } elseif ($pinSet.ContainsKey('REQ')) {
        $chain = @{ 'in' = 'en'; 'out' = 'eno'; 'use' = 'REQ' }
    } elseif ($isTimer -and $pinSet.ContainsKey('IN')) {
        $chain = @{ 'in' = 'en'; 'out' = 'eno'; 'use' = 'IN' }
    } elseif ($pinSet.ContainsKey('CU')) {
        $chain = @{ 'in' = 'en'; 'out' = 'eno'; 'use' = 'CU' }
    } else {
        $chain = @{ 'in' = 'en'; 'out' = 'eno'; 'use' = 'en' }
    }
    if (-not $hasEno) { $chain['out'] = '' }

    $e = [ordered]@{
        part     = $name
        kind     = $(if ($rec.isFb) { 'fb' } else { 'fc' })
        verify   = '手册'
        category = (Get-Category $rec.sec)
        pins     = @($pins)
        chain    = $chain
        source   = ('S7-1200系统手册V4.4 §' + $rec.sec + ' p' + $rec.page)
        notes    = ('引脚由官方手册的参数表/SCL 签名推导，【未在本机 TIA 实测】。' +
                    '手册原文见 指令资料\手册指令总表.md 的 §' + $rec.sec + '。' +
                    '第一次在真机用这条指令前，请用 工具\collect_instruction.ps1 对账。')
    }
    if ($rec.isFb) { $e['inst'] = $true; $e['netLimit'] = 1 }
    # 前置条件【不】写在这里：指令库是三层合并的，同名条目会被高优先级那层遮住
    # （实测：collected 层就遮掉了 MC_Power/MC_Home/… 这几条），写进被遮住的层等于没写。
    # 统一由 引擎\lib\prerequisites.json 按指令名匹配，引擎在编译期打印。见欠账 D。
    $entries[$name] = $e
}

# ---------------------------------------------------------------------------
# 3) 落盘
# ---------------------------------------------------------------------------
$doc = [ordered]@{
    '_说明'    = ('本文件由 工具\lib_from_manual.ps1 自动生成，别手改。' +
                  '来源：S7-1200系统手册 V4.4（官方）。每一条都标 verify="手册"，' +
                  '表示引脚是从官方手册推导、未在 TIA 实测。' +
                  '优先级最低：同名条目若存在于 instructions_collected.json（实测）或 ' +
                  'instructions.json（人工整理），以那两份为准。')
    '_生成时间' = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    '_条数'    = $entries.Count
    '_覆盖率说明' = ('S7-1200 手册第 8/9/10/11/13 章的指令都在这里；' +
                     '手册里没有 LAD 框的（纯 SCL 语句）不收。')
    instructions = $entries
}

$json = $doc | ConvertTo-Json -Depth 12
[IO.File]::WriteAllText($Out, $json, (New-Object Text.UTF8Encoding($false)))

if (-not $Quiet) {
    Write-Output ('生成条目：' + $entries.Count + ' 条')
    Write-Output ('因【不是 LAD 指令】被黑名单剔掉：' + $notLadHit.Count + ' 条' + $(if ($notLadHit.Count -gt 0) { '（' + (($notLadHit | Sort-Object) -join ', ') + '）' } else { '' }))
    Write-Output ('因已在人工库里而跳过：' + $skipped.Count + ' 条' + $(if ($skipped.Count -gt 0) { '（' + (($skipped | Sort-Object) -join ', ') + '）' } else { '' }))
    Write-Output ('写出：' + (Resolve-Path -LiteralPath $Out).Path)
}
Write-Output 'lib_from_manual.ps1 DONE'
