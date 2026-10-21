# =============================================================================
#  ladc.ps1 —— LAD 编译器（IR/JSON  →  SimaticML XML）
#
#  用途：把"程序意图"（program.json）编译成能直接导入 TIA Portal 的块 XML。
#        引擎负责所有结构性的东西：UId 分配、<Parts> 排序、线内引用顺序、
#        电源轨、OpenCon 补空、CompileUnit 编号…… 也就是 LAD 铁律 1-13。
#        写 IR 的人（或 AI）只需要描述"逻辑长什么样"。
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File ladc.ps1 -In 程序.json
#    可选： -OutDir <输出目录>  -ProfilePath <profile.json>  -Quiet
#
#  退出码：0 = 全部生成且自检通过；1 = 有错误（**不要拿去导入**）
#
#  ⚠ 本文件必须存成 UTF-8 with BOM（PS 5.1 否则按 GBK 读，中文全乱）
#  ⚠ 必须用 powershell.exe 运行，不要用 pwsh
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$In,
    [string]$OutDir = '',
    [string]$ProfilePath = '',
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$script:EngineDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:PkgRoot = Split-Path -Parent $script:EngineDir
if (-not $ProfilePath) { $ProfilePath = Join-Path $script:PkgRoot '配置\profile.json' }
$script:LibPath = Join-Path $script:EngineDir 'lib\instructions.json'
# 指令库是【分层】的，按下面的优先级合并（同名以靠前的为准）：
#   ① instructions_collected.json  在装 TIA 的机器上跑 工具\collect_instruction.ps1 -Merge 采集到的"实测"条目
#   ② instructions.json            人工整理/已实测的 57 条（本文件就是它的旧名，保持不变）
#   ③ instructions_manual.json     从西门子官方手册自动推导的全量条目（verify="手册"，未实测）
$script:LibLayerPaths = @(
    (Join-Path $script:EngineDir 'lib\instructions_collected.json'),
    $script:LibPath,
    (Join-Path $script:EngineDir 'lib\instructions_manual.json')
)

# 记日志（收集到数组，最后统一输出；-Quiet 只输出错误与结论）
$script:Log = New-Object System.Collections.ArrayList
$script:Problems = New-Object System.Collections.ArrayList
$script:Warnings = New-Object System.Collections.ArrayList

function Say([string]$s) { [void]$script:Log.Add($s) }
function Err([string]$s) { [void]$script:Problems.Add($s) }
function Warn([string]$s) { [void]$script:Warnings.Add($s) }

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
function Read-JsonFile([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { throw "找不到文件：$p" }
    $raw = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
    try { return ($raw | ConvertFrom-Json) }
    catch { throw "JSON 解析失败：$p`n  $($_.Exception.Message)" }
}

function Write-Utf8([string]$path, [string]$text, [bool]$withBom) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $enc = New-Object Text.UTF8Encoding($withBom)
    [IO.File]::WriteAllText($path, $text, $enc)
}

function XmlEsc($s) {
    if ($null -eq $s) { return '' }
    $t = [string]$s
    $t = $t.Replace('&', '&amp;')
    $t = $t.Replace('<', '&lt;')
    $t = $t.Replace('>', '&gt;')
    $t = $t.Replace('"', '&quot;')
    return $t
}

# 安全取属性：对象上没这个键就返回默认值（不用 Set-StrictMode，避免误伤）
function Prop($obj, [string]$name, $default) {
    if ($null -eq $obj) { return $default }
    $p = $obj.PSObject.Properties[$name]
    if ($null -ne $p) { return $p.Value }
    return $default
}
function HasProp($obj, [string]$name) {
    if ($null -eq $obj) { return $false }
    return ($null -ne $obj.PSObject.Properties[$name])
}

# PowerShell 的数字类型判断
function Is-Number($v) {
    if ($null -eq $v) { return $false }
    return ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal] -or $v -is [single])
}

# 把值格式化成 SimaticML 的 <ConstantValue>
function Format-Literal($v, [string]$type) {
    if ($null -eq $v) { return '0' }
    switch ($type) {
        'Bool' {
            $s = ([string]$v).ToLowerInvariant()
            if ($s -eq 'true' -or $s -eq '1') { return 'true' } else { return 'false' }
        }
        'Real' {
            $s = ([string]$v).Trim()
            if ($s -notmatch '[.eE]') { $s = $s + '.0' }
            return $s
        }
        'LReal' {
            $s = ([string]$v).Trim()
            if ($s -notmatch '[.eE]') { $s = $s + '.0' }
            return $s
        }
        default { return ([string]$v) }
    }
}

# 数据类型兼容性判断（用于 lint：比较两边的类型对不对得上）
function Type-Family([string]$t) {
    if (-not $t) { return 'Unknown' }
    switch -Regex ($t) {
        '^(Bool)$' { return 'Bool' }
        '^(USInt|UInt|UDInt|ULInt|SInt|Int|DInt|LInt|Byte|Word|DWord|LWord|Char)$' { return 'Int' }
        '^(Real|LReal)$' { return 'Float' }
        '^(Time|LTime|Date|Time_Of_Day|Date_And_Time|DTL|S5Time|Time_of_Day)$' { return 'Time' }
        '^(String|WString)' { return 'String' }
        '^TO_' { return 'TO' }
        '^(Any|Variant)$' { return 'Any' }
        default { return $t }
    }
}
# 数值家族之间可隐式比较（Int vs Real 在 TIA 里其实不允许，这条留作告警而非错误）
function Type-Comparable([string]$a, [string]$b) {
    if (-not $a -or -not $b) { return $true }
    if ($a -eq $b) { return $true }
    $fa = Type-Family $a; $fb = Type-Family $b
    if ($fa -eq $fb) { return $true }
    if ($fa -eq 'Any' -or $fb -eq 'Any') { return $true }
    return $false
}

# ---------------------------------------------------------------------------
# 载入配置 / 指令库
# ---------------------------------------------------------------------------
$script:Profile = Read-JsonFile $ProfilePath

# ---- 分层合并指令库 ----
# 合并成【一个】PSCustomObject，键名大小写保持原样（TIA 的指令名大小写敏感）。
$script:LibMerged = New-Object PSObject
$script:LibStats = New-Object System.Collections.ArrayList
foreach ($lp in $script:LibLayerPaths) {
    if (-not (Test-Path -LiteralPath $lp)) { continue }
    $one = Read-JsonFile $lp
    if (-not (HasProp $one 'instructions')) { continue }
    $added = 0; $kept = 0
    foreach ($e in $one.instructions.PSObject.Properties) {
        if ($e.Name -like '_*') { continue }
        if ($script:LibMerged.PSObject.Properties[$e.Name]) { $kept++; continue }   # 优先级高的已经占了
        Add-Member -InputObject $script:LibMerged -NotePropertyName $e.Name -NotePropertyValue $e.Value
        $added++
    }
    [void]$script:LibStats.Add(@{ file = (Split-Path -Leaf $lp); added = $added; shadowed = $kept })
}
$script:Lib = [pscustomobject]@{ instructions = $script:LibMerged }
if (-not $script:LibMerged.PSObject.Properties['Move'] -and -not $script:LibMerged.PSObject.Properties['TON']) {
    throw "指令库没加载成功：请检查 $script:LibPath 是否存在、格式是否为 { `"instructions`": { ... } }"
}
$script:LibInstructions = $script:Lib.instructions

# ---- 把三层指令库的加载情况报出来（欠账 F②）----
# 以前 LibStats 收了统计却从没打印，出了问题（"某条指令怎么没生效"）看不出是哪一层
# 被谁遮住了。现在第一行就报清楚：每层加了几条、被更高优先级遮掉几条、合计多少条。
$libTotal = 0
foreach ($p in $script:LibMerged.PSObject.Properties) { if ($p.Name -notlike '_*') { $libTotal++ } }
$libLine = '指令库（三层合并，同名靠前的优先）：'
foreach ($st in $script:LibStats) {
    $libLine += ' ' + $st.file + '(' + $st.added + ' 条'
    if ($st.shadowed -gt 0) { $libLine += '，被遮 ' + $st.shadowed + ' 条' }
    $libLine += ')'
}
$libLine += '  → 合计 ' + $libTotal + ' 条'
Say $libLine

$script:EngVersion = Prop $script:Profile 'tia' $null | ForEach-Object { Prop $_ 'engineeringVersion' 'V18' }
if (-not $script:EngVersion) { $script:EngVersion = 'V18' }
$script:GenCfg = Prop $script:Profile 'generate' $null
$script:Culture = Prop $script:GenCfg 'culture' 'zh-CN'

# ---- 前置条件表（欠账 D）----
# 单独放一份、按【指令名正则】匹配，跟"哪一层指令库最终生效"无关。
# 为什么不写进库条目：指令库是三层合并的，同名条目会被高优先级那层遮住
#   （实测：collected 层的 MC_Power/MC_Home/... 就把人工层同名条目遮掉了），
#   前置条件写进被遮住的那层等于没写。
# 文件不存在就跳过（旧版工具包没有这个文件，照样能跑）。
$script:PrereqRules = @()
$prereqPath = Join-Path $script:EngineDir 'lib\prerequisites.json'
if (Test-Path -LiteralPath $prereqPath) {
    try {
        $pdoc = Read-JsonFile $prereqPath
        foreach ($r in @(Prop $pdoc 'rules' @())) {
            $re = Prop $r 'match' $null
            $tx = Prop $r 'text' $null
            if ($re -and $tx) { $script:PrereqRules += @{ re = $re; text = $tx } }
        }
    } catch {
        Warn ('前置条件表 引擎\lib\prerequisites.json 读取失败（忽略，不影响生成）：' + $_.Exception.Message)
    }
}
# 查一条指令的前置条件：库里条目自己写了就用它的（优先），否则按正则表匹配。
function Get-Prereq([string]$name, $lib) {
    $own = [string](Prop $lib 'prereq' '')
    if ($own) { return $own }
    foreach ($r in $script:PrereqRules) {
        if ($name -match $r.re) { return $r.text }
    }
    return ''
}

# ---- 引擎【暂不支持】的指令（欠账 C）----
# 宁可直接报错，也【不要凭空造一个部件】—— 造出来的 XML 本地自检照样"通过"，
# 到博图才炸，而且报错完全看不出根因。这正是当年 13 轮 LAD 报错的老路。
#
# JMP / JMPN / LABEL 的语义手册写得很清楚（§8.8.1 p306：RLO=1 / RLO=0 时跳转到指定标签；
# 标签在块内唯一；可以前后跳；不能跨块），但【SimaticML 里到底怎么写】——
# 标签是 <Part> 的子节点，还是块级 ObjectList 里的对象？—— 本工具包里【没有任何真机导出
# 可以对照】：参考\报错标本\ 的 31 个标本、参考\种子实例DB\ 的 12 个、以及真机 V18 导出的
# PLC知识库\09_参考程序\环形检测demo_导出\，一处 JMP/Label 都没有。
# 所以这里【不生成】，只拦住 + 给出"一次就能采到"的办法。
$script:UnsupportedRules = @(
    @{
        # ⚠ 为什么 SWITCH 也必须在这里（2026-10-09 实测发现的漏洞）：
        #   SWITCH（手册 §8.8.3 p308）是【跳转分配器】，它的 DEST0/DESTn/ELSE 脚是"程序标签"，
        #   不是普通操作数。护栏原来漏了它，而手册抽取又只拿到 en/eno 两个脚 —— 于是 IR 里写
        #   `{ "box": "SWITCH" }`（不给引脚）会【静默生成】<Part Name="SWITCH"></Part>，
        #   本地自检报"全部通过"，到博图才炸。正是下面 why 里说的那种坑。
        #   ⇒ 必须按【指令名】拦住它，不能指望引脚表挡得住。
        #   （注：-match 默认大小写不敏感 —— 所以这里【不要】再写 Label/label 这类大小写变体，
        #     一条 LABEL 就覆盖 Label/label 了。原来写成 '...|LABEL|Label' 纯属冗余，2026-10-09 清掉。
        #     踩过的相关坑见 AGENTS.md §7：想按大小写判断必须用 -cmatch / -creplace。）
        re  = '^(JMP|JMPN|JMP_LIST|SWITCH|LABEL)$'
        why = ("跳转/跳转分配指令(JMP/JMPN/LABEL/JMP_LIST/SWITCH)的 SimaticML 写法在本工具包里" +
               "【没有真机导出可对照】，所以引擎【拒绝凭空生成】—— 猜出来的部件本地自检会'通过'，到博图才炸。" +
               "补上它只要一次采集(在装 TIA 的机器上，约 2 分钟)：`n" +
               "      ① 博图里新建一个空的 FC，把 JMP 线圈、JMPN 线圈、LABEL 各拖到一个程序段，" +
               "给 JMP/JMPN 填个标签名(比如 L1)，LABEL 的标签名也填 L1；`n" +
               "         (要采 JMP_LIST / SWITCH 就再各拖一个框，按手册 §8.8.2 / §8.8.3 接好标签)`n" +
               "      ② 右键该块 → 导出为 XML(比如 jmp.xml)；`n" +
               "      ③ powershell.exe -NoProfile -ExecutionPolicy Bypass -File 工具\collect_instruction.ps1 -In jmp.xml -Verify`n" +
               "         → 这一步能看清 <Label> 子节点到底挂在哪、标签名怎么写；`n" +
               "      ④ 把导出的 XML 和 -Verify 的输出发回来，引擎按它实现。`n" +
               "    在此之前：请用【步号 + 比较】的状态机代替跳转（更安全，也是本工具包推荐的写法）。")
    }
)

function Get-Unsupported([string]$name) {
    foreach ($r in $script:UnsupportedRules) {
        if ($name -match $r.re) { return $r.why }
    }
    return ''
}

# ---- 另一份"不是 LAD 指令"的名单（2026-10-10 加）----
# 引擎\lib\not_lad_instructions.json 里放的是【手册抽取把小节标题/数据类型名/选型名
# 当成指令】的那些名字（PEEK / RS422 / DB_ANY / TO_CommandTable_PTO …）。
# 真机 TIA V18 对它们一律报 `An instruction with the name 'X' cannot be found`。
# 生成器 工具\lib_from_manual.ps1 读同一份文件把它们剔出指令库 —— 所以用户写
# "box": "PEEK" 会撞上『指令库里没有 PEEK』这句【容易把人引去查拼写】的错。
# 这里也读它，改成给一句说得清的答复（承认不是指令 + 该用什么代替）。
$notLadPath = Join-Path $script:EngineDir 'lib\not_lad_instructions.json'
if (Test-Path -LiteralPath $notLadPath) {
    try {
        $nl = Read-JsonFile $notLadPath
        foreach ($r in @(Prop $nl 'rules' @())) {
            $re = Prop $r 'match' $null
            $tx = Prop $r 'text' $null
            if ($re -and $tx) {
                $script:UnsupportedRules += @{ re = $re; why = ("这不是一条能用的 LAD 指令。" + $tx +
                    "`n    （依据：真机 TIA V18 体检，工具\audit_instructions.ps1；名单在 引擎\lib\not_lad_instructions.json，" +
                    "完整记录见 ../docs/internal/指令库体检报告.md）") }
            }
        }
    } catch {
        Warn ('not_lad_instructions.json 读取失败（忽略，不影响生成）：' + $_.Exception.Message)
    }
}

# 本项目自定义的 FB/FC（从 program.json 里建），调用它们时不需要查指令库 ——
# 引脚由被调块的接口自动生成。
$script:UserBlocks = @{}

# 已经提醒过"未实测"的指令名（每条只提醒一次，免得刷屏）
$script:VerifyWarned = @{}
# 已经提醒过"前置条件"的指令名（欠账 D；同样每条只提醒一次）
$script:PrereqWarned = @{}

function New-UserCallEntry($blk) {
    $bname = Prop $blk 'name' $null
    $btype = (Prop $blk 'type' 'FC').ToUpperInvariant()
    $pinList = New-Object System.Collections.ArrayList
    $iface = Prop $blk 'interface' $null
    if ($iface) {
        foreach ($p in $iface.PSObject.Properties) {
            $key = $p.Name.ToLowerInvariant()
            $dir = ''
            if ($key -eq 'input') { $dir = 'in' }
            elseif ($key -eq 'output') { $dir = 'out' }
            elseif ($key -eq 'inout') { $dir = 'in' }
            if (-not $dir) { continue }   # static/temp/constant 不是调用引脚
            foreach ($mem in @($p.Value)) {
                $mn = Prop $mem 'name' $null
                # 用 Resolve-Datatype：结构/数组成员没有 type 字段，但照样是合法的调用引脚
                $mt = Resolve-Datatype $mem
                if ($mn -and $mt) {
                    # 输入脚一律标 opt：调用一个块时，引脚可以悬空（不需要全部赋值）
                    $flag = ''
                    if ($dir -eq 'in') { $flag = ':opt' }
                    [void]$pinList.Add(($mn + '  ' + $dir + ':' + $mt + $flag))
                }
            }
        }
        if ($btype -eq 'FC') {
            $ret = Prop $iface 'return' $null
            foreach ($mem in @($ret)) {
                $mt = Prop $mem 'type' $null
                if ($mt) { [void]$pinList.Add('RET_VAL  out:' + $mt); break }
            }
        }
    }
    [void]$pinList.Insert(0, 'en   in:Bool:req')
    [void]$pinList.Add('eno  out:Bool')
    return [pscustomobject]@{
        part     = $bname
        kind     = $(if ($btype -eq 'FB') { 'fb' } else { 'fc' })
        verify   = '本项目自定义块'
        category = '自定义块'
        pins     = @($pinList)
        chain    = [pscustomobject]@{ 'in' = 'en'; 'out' = 'eno'; 'use' = 'en' }
        notes    = '本项目里的自定义块。引脚由它的 interface 自动生成；输入脚都可以不接。'
    }
}

# 解析指令库条目（处理 sameAs 继承）
$script:LibResolved = @{}
function Get-Instr([string]$name) {
    if ($script:LibResolved.ContainsKey($name)) { return $script:LibResolved[$name] }
    $p = $script:LibInstructions.PSObject.Properties[$name]
    if ($null -eq $p) {
        # 别名查找
        foreach ($q in $script:LibInstructions.PSObject.Properties) {
            if ($q.Name -like '_*') { continue }
            $al = Prop $q.Value 'aliases' $null
            if ($al -and (@($al) -contains $name)) { $script:LibResolved[$name] = (Get-Instr $q.Name); return $script:LibResolved[$name] }
        }
        # 本项目自定义的 FB/FC
        if ($script:UserBlocks.ContainsKey($name)) {
            $e = New-UserCallEntry $script:UserBlocks[$name]
            $script:LibResolved[$name] = $e
            return $e
        }
        return $null
    }
    $entry = $p.Value
    $same = Prop $entry 'sameAs' $null
    if ($same) {
        $base = Get-Instr $same
        if (-not $base) { throw "指令库 '$name' 的 sameAs 指向不存在的 '$same'" }
        $merged = @{}
        foreach ($bp in $base.PSObject.Properties) { $merged[$bp.Name] = $bp.Value }
        foreach ($ep in $entry.PSObject.Properties) { $merged[$ep.Name] = $ep.Value }
        $script:LibResolved[$name] = [pscustomobject]$merged
    } else {
        $script:LibResolved[$name] = $entry
    }
    return $script:LibResolved[$name]
}

# 解析引脚声明 "方向:类型[:req|:opt]"
function Parse-PinSpec($spec) {
    $parts = ([string]$spec) -split ':'
    return @{
        dir  = if ($parts.Count -gt 0) { $parts[0] } else { 'in' }
        type = if ($parts.Count -gt 1) { $parts[1] } else { 'Bool' }
        flag = if ($parts.Count -gt 2) { $parts[2] } else { '' }
    }
}

# 把指令库里的引脚【数组】解析成有序列表。数组元素形如 "Axis  in:TO_Axis:req"
# （用数组而不是对象：PS 5.1 的 ConvertFrom-Json 键名大小写不敏感，会撞掉 en/EN 这类引脚）
function Get-PinList($lib) {
    $out = New-Object System.Collections.ArrayList
    $arr = @(Prop $lib 'pins' @())
    foreach ($s in $arr) {
        if ($null -eq $s -or "$s" -eq '') { continue }
        $m = [regex]::Match([string]$s, '^\s*(\S+)\s+(\S+)\s*$')
        if (-not $m.Success) {
            throw "指令库引脚格式不对：'$s'（应为 '<引脚名> <方向>:<类型>[:req|:opt]'，例如 'Axis  in:TO_Axis:req'）"
        }
        $ps = Parse-PinSpec $m.Groups[2].Value
        [void]$out.Add(@{ name = $m.Groups[1].Value; dir = $ps.dir; type = $ps.type; flag = $ps.flag })
    }
    return @($out)
}

# 大小写敏感的引脚名集合（TIA 的引脚名大小写敏感）
function New-PinSet { return ([System.Collections.Generic.Dictionary[string,bool]]::new([System.StringComparer]::Ordinal)) }

# 把 chain 里的引脚名按 pins 里的【真名】纠正大小写。
# ⚠ 为什么必须做：chain 里的名字和 pins 里的名字不一致时，引擎会接出两根线接到【物理上同一个脚】，
#   TIA 报的是很难看懂的
#     The connection named 'req' at the part with UId '8' is used multiple times at the cables.
#   2026-10-10 全覆盖真机导入踩到：手册层 ENDIS_PW 的 chain.use 是 "REQ"（官方手册的 SCL 签名），
#   而 pins 里是参数表里的 "req"。
function Resolve-ChainPin([string]$want, $pinList) {
    if (-not $want -or $want -eq '') { return $want }
    foreach ($lp in $pinList) { if ($lp.name -ceq $want) { return $lp.name } }
    foreach ($lp in $pinList) { if ($lp.name -ieq $want) { return $lp.name } }
    return $want   # pins 里根本没有这个脚 —— 保持原样，让后面的报错继续说清楚
}

# 指令的版本号：库里写了就用库里的，否则用 profile 的覆盖表
function Get-InstrVersion($lib, [string]$name) {
    $v = Prop $lib 'version' $null
    if ($v) { return $v }
    $iv = Prop $script:Profile 'instructionVersion' $null
    $ovr = Prop $iv 'overrides' $null
    $o = Prop $ovr $name $null
    if ($o) { return $o }
    return $null
}

# ---------------------------------------------------------------------------
# 符号类型表（从 tags / 全局DB / 块接口 建起来，供类型推导与 lint 用）
# ---------------------------------------------------------------------------
$script:SymbolTypes = @{}
function Add-SymbolType([string]$name, [string]$type) {
    if ($name -and $type) { $script:SymbolTypes[$name] = $type }
}

# 从 "Array[0..9] of Int" 里取出元素类型 "Int"；不是数组就返回 $null。
# 用于：① 写 IR 时不用手写"数组元素是什么类型" ② 校验下标访问的类型 ③ lint。
function Get-ArrayElemType([string]$t) {
    if (-not $t) { return $null }
    $m = [regex]::Match($t, '^Array\s*\[[^\]]*\]\s*of\s+(.+)$')
    if (-not $m.Success) { return $null }
    $e = $m.Groups[1].Value.Trim()
    # 数组的数组（多维写成 "Array[a..b] of Array[c..d] of X"）→ 递归剥一层
    return $e
}

function Get-SymbolType([string]$name) {
    if (-not $name) { return $null }
    if ($script:SymbolTypes.ContainsKey($name)) { return $script:SymbolTypes[$name] }
    # 带下标的引用：DB.数组[3] / DB.数组[3].字段 —— 符号表里登记的是不带下标的名字。
    # 先试"把下标剥掉"，再试"把数组类型换成元素类型"。
    if ($name -match '\[') {
        $basis = $name -replace '\[[^\]]*\]', ''
        if ($script:SymbolTypes.ContainsKey($basis)) {
            $bt = $script:SymbolTypes[$basis]
            $et = Get-ArrayElemType $bt
            if ($et) { return $et }
            return $bt
        }
    }
    return $null
}

# ===========================================================================
#  编译器
# ===========================================================================
$script:U = 0
$script:Parts = $null
$script:Wires = $null
$script:WireIndex = $null
$script:EnoParts = $null      # 记录带 eno 的部件，事后决定是否加 DisabledENO
$script:NetBoxes = $null      # 本段用到的指令框，用来查铁律 8
$script:BlockInstances = @{}  # 本块用到的背景 DB，用来查铁律 11
$script:CurBlock = ''
$script:CurBlockLocals = @{}  # 当前 FB/FC 的接口成员名 → 引用时用 LocalVariable 作用域
$script:NetNo = 0
$script:NetTitle = ''

function NewUid { $script:U++; return $script:U }

function Init-Network {
    $script:U = 0
    $script:Parts = New-Object System.Collections.ArrayList
    $script:Wires = New-Object System.Collections.ArrayList
    $script:WireIndex = @{}
    $script:EnoParts = New-Object System.Collections.ArrayList
    $script:NetBoxes = New-Object System.Collections.ArrayList
    # 电源轨线固定占第 0 位
    $railUid = NewUid
    [void]$script:Wires.Add(@{
        key     = 'RAIL'
        uid     = $railUid
        head    = '<Powerrail />'
        targets = (New-Object System.Collections.ArrayList)
    })
    $script:WireIndex['RAIL'] = 0
}

function Add-PartRaw([int]$uid, [string]$xml) {
    [void]$script:Parts.Add(@{ uid = $uid; xml = $xml })
}

# 把 "DB_参数.数组[3].字段" 拆成 @('DB_参数','数组[3]','字段')
#   ⚠ 不能直接 -split '\.'：下标的方括号里也可能出现点，直接按点切会把下标切碎。
function Split-SymbolPath([string]$symbol) {
    $parts = New-Object System.Collections.ArrayList
    $cur = New-Object Text.StringBuilder
    $depth = 0
    foreach ($ch in $symbol.ToCharArray()) {
        if ($ch -eq '[') { $depth++ }
        elseif ($ch -eq ']') { if ($depth -gt 0) { $depth-- } }
        if ($ch -eq '.' -and $depth -eq 0) {
            [void]$parts.Add($cur.ToString()); [void]$cur.Clear()
        } else {
            [void]$cur.Append($ch)
        }
    }
    [void]$parts.Add($cur.ToString())
    return @($parts)
}

# 符号引用：DB_参数.步号  →  <Access Scope="GlobalVariable"><Symbol>…
#   ⚠ 在 FB/FC 里引用【本块接口成员】时，Scope 必须是 LocalVariable，不能用 GlobalVariable。
#     （DB_参数.步号 这种带点的、以及全局变量表的符号，才是 GlobalVariable。）
#
#     ⚠ 判据是【第一个部件名】，不是"整串有没有点"：
#       接口里的【结构成员】天然就是点号路径（配方.长度、配方.限位.正向），
#       在 FB/FC 里它必须是 LocalVariable。早先的实现要求"整串不含点"才算局部变量，
#       于是 配方.长度 被当成全局符号 —— TIA 会去找一个叫"配方"的全局变量，编译必报错。
#       欠账 A 让结构接口成员变得可写之后，这个坑就变得很容易踩，所以这里修掉。
#
#   数组下标（欠账 A）——写法按【真机 V18 导出的对账结果】来：
#     PLC知识库\09_参考程序\环形检测demo_导出\block_Moons_PN.xml 里有 71 处数组访问，
#     全部是这一种形态，且【都是常量下标】：
#       <Component Name="M" AccessModifier="Array">
#         <Access Scope="LiteralConstant">
#           <Constant><ConstantType>DInt</ConstantType><ConstantValue>2</ConstantValue></Constant>
#         </Access>
#       </Component>
#     ⚠ 这个内嵌的 <Access>【没有 UId】，也【不是】<Parts> 里的部件 —— 千万别给它分配 UId，
#       否则会多出一个没被连线引用的部件，自检会报错、TIA 也会报。
function New-SymbolAccess([string]$symbol) {
    $uid = NewUid
    $comps = @(Split-SymbolPath $symbol)
    $scope = 'GlobalVariable'
    # 本块接口成员的引用用 LocalVariable；判据是"第一个部件名（去掉下标）"命中接口成员表。
    # ⚠ 不能用"整串不含点"当判据 —— 结构成员（配方.长度）也是接口成员。
    $firstBase = ($comps[0] -replace '\[[^\]]*\]', '')
    if ($script:CurBlockLocals -and $script:CurBlockLocals.ContainsKey($firstBase)) {
        $scope = 'LocalVariable'
    }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('<Access Scope="' + $scope + '" UId="' + $uid + '"><Symbol>')
    foreach ($c in $comps) {
        $m = [regex]::Match($c, '^([^\[\]]+)\[([^\]]+)\]$')
        if ($m.Success) {
            $base = $m.Groups[1].Value
            [void]$sb.Append('<Component Name="' + (XmlEsc $base) + '" AccessModifier="Array">')
            foreach ($ix in @($m.Groups[2].Value -split ',')) {
                $iv = $ix.Trim()
                if ($iv -match '^-?\d+$') {
                    [void]$sb.Append('<Access Scope="LiteralConstant"><Constant><ConstantType>DInt</ConstantType>' +
                                     '<ConstantValue>' + (XmlEsc $iv) + '</ConstantValue></Constant></Access>')
                } else {
                    Err ("符号 '$symbol' 的下标 '$iv' 不是常量整数。本引擎只支持【常量下标】的数组访问" +
                         "（这一形态是拿真机 V18 导出对过账的）。变量下标请先用 工具\collect_instruction.ps1 " +
                         "采一份真机导出的写法，再来扩引擎 —— 不要凭空猜。")
                }
            }
            [void]$sb.Append('</Component>')
        } else {
            [void]$sb.Append('<Component Name="' + (XmlEsc $c) + '" />')
        }
    }
    [void]$sb.Append('</Symbol></Access>')
    Add-PartRaw $uid $sb.ToString()
    return $uid
}

function New-Literal($value, [string]$type) {
    if (-not $type) { $type = 'Int' }
    $uid = NewUid
    $cv = Format-Literal $value $type

    # ⚠ 时间/日期类常量必须用 Scope="TypedConstant" 且【不带 <ConstantType>】。
    #   依据（真机 V18 导出 block_Main.xml，TON 的 PT 就是这么写的）：
    #     <Access Scope="TypedConstant" UId="24"><Constant><ConstantValue>T#2S</ConstantValue></Constant></Access>
    #   而普通常量（Int/Word/Real…）用的是：
    #     <Access Scope="LiteralConstant" UId="30"><Constant><ConstantType>Word</ConstantType><ConstantValue>16#0C7F</ConstantValue></Constant></Access>
    #   写成 LiteralConstant + ConstantType=Time 时 TIA 会报：
    #     "The value 'T#1S' cannot be set for the parameter of the type 'Time'"
    #   —— 因为 T#/D# 前缀本身就是类型标记，再给 ConstantType 就重复了，TIA 按
    #      普通字面量规则去解析这个值就失败。2026-10-09 写十字交通灯时踩到。
    if ($type -match '^(Time|LTime|Date|Time_Of_Day|Date_And_Time|DTL|S5Time|Time_of_Day)$') {
        Add-PartRaw $uid ('<Access Scope="TypedConstant" UId="' + $uid + '"><Constant><ConstantValue>' +
            (XmlEsc $cv) + '</ConstantValue></Constant></Access>')
        return $uid
    }

    Add-PartRaw $uid ('<Access Scope="LiteralConstant" UId="' + $uid + '"><Constant><ConstantType>' +
        (XmlEsc $type) + '</ConstantType><ConstantValue>' + (XmlEsc $cv) + '</ConstantValue></Constant></Access>')
    return $uid
}

function NC([int]$uid, [string]$pin) { return '<NameCon UId="' + $uid + '" Name="' + $pin + '" />' }
function IC([int]$uid) { return '<IdentCon UId="' + $uid + '" />' }

# 核心：按"源"归并线。同一个源引脚的多个去向合并成【一根 Wire】（铁律 3）；
# 不同源汇到同一个目标则各自一根 Wire（也是铁律 3）。线的位置=第一次出现的次序（铁律 7）。
function WireAdd([string]$key, [string]$head, [string]$targetXml) {
    if ($script:WireIndex.ContainsKey($key)) {
        $idx = $script:WireIndex[$key]
        [void]$script:Wires[$idx].targets.Add($targetXml)
    } else {
        $wuid = NewUid
        $obj = @{
            key     = $key
            uid     = $wuid
            head    = $head
            targets = (New-Object System.Collections.ArrayList)
        }
        [void]$obj.targets.Add($targetXml)
        [void]$script:Wires.Add($obj)
        $script:WireIndex[$key] = $script:Wires.Count - 1
    }
}

function Wire-Rail([int]$uid, [string]$pin) { WireAdd 'RAIL' '<Powerrail />' (NC $uid $pin) }
function Wire-Pin([int]$suid, [string]$spin, [int]$duid, [string]$dpin) {
    WireAdd ("P|$suid|$spin") (NC $suid $spin) (NC $duid $dpin)
}
function Wire-Value([int]$vuid, [int]$duid, [string]$dpin) {
    WireAdd ("V|$vuid") (IC $vuid) (NC $duid $dpin)
}
function Wire-Out([int]$suid, [string]$spin, [int]$vuid) {
    WireAdd ("P|$suid|$spin") (NC $suid $spin) (IC $vuid)
}
function Wire-Open([int]$uid, [string]$pin) {
    $o = NewUid
    WireAdd ("OPEN|$uid|$pin") ('<OpenCon UId="' + $o + '" />') (NC $uid $pin)
}
function Has-Wire([int]$uid, [string]$pin) {
    return $script:WireIndex.ContainsKey("P|$uid|$pin")
}

# $cur 是 'RAIL' 或 @(@{uid;pin}, ...)  —— 把它接到目标的 inputPin
function Wire-From($cur, [int]$duid, [string]$dpin) {
    if ($cur -eq 'RAIL') { Wire-Rail $duid $dpin; return }
    foreach ($r in $cur) { Wire-Pin $r.uid $r.pin $duid $dpin }
}

# ---------------------------------------------------------------------------
# 值 → Access（符号 / 字面量）
# ---------------------------------------------------------------------------
function New-Value($v, [string]$typeHint) {
    if ($null -eq $v) { throw '值的不能是 null（找不到操作数？）' }
    if ($v -is [bool]) { return @{ uid = (New-Literal $v 'Bool'); type = 'Bool' } }
    if (Is-Number $v) {
        $t = $typeHint
        if (-not $t -or $t -eq 'Any') {
            if ($v -is [double] -or $v -is [single] -or $v -is [decimal]) { $t = 'Real' } else { $t = 'Int' }
        }
        return @{ uid = (New-Literal $v $t); type = $t }
    }
    if ($v -is [string]) {
        if ($v -eq '<rail>') { throw '<rail> 只能用在 box 的 use 字段，不能当引脚值' }
        $t = Get-SymbolType $v
        return @{ uid = (New-SymbolAccess $v); type = $t }
    }
    # 显式字面量 {lit:..., type:...} / {const:...}
    if (HasProp $v 'lit') { $t = Prop $v 'type' $typeHint; if (-not $t -or $t -eq 'Any') { $t = 'Int' }; return @{ uid = (New-Literal (Prop $v 'lit' 0) $t); type = $t } }
    if (HasProp $v 'const') { $t = Prop $v 'type' $typeHint; if (-not $t -or $t -eq 'Any') { $t = 'Int' }; return @{ uid = (New-Literal (Prop $v 'const' 0) $t); type = $t } }
    if (HasProp $v 'sym') { $s = Prop $v 'sym' ''; return @{ uid = (New-SymbolAccess $s); type = (Get-SymbolType $s) } }
    throw "无法识别的操作数：$($v | ConvertTo-Json -Compress)"
}

# ===========================================================================
#  节点编译
# ===========================================================================
# 每个 Compile-* 返回： 新的 $cur（'RAIL' 或 引用数组）
# 引用 = @{ uid = <部件UId>; pin = <该部件的输出脚名> }

# （原 Get-EntryPin 已删除 —— 欠账 I）
#   2026-10-09 确认：全工具包只有【定义处】一处命中，从来没有被调用过。
#   它想解决的事（"某个节点该接到下游的哪个脚"）现在由指令库的 lib.chain.use 负责，
#   实现见 Compile-Box；规则也与 AGENTS.md §3.3 写的一致（MC_* 接 Execute、
#   定时器接 IN、普通框接 en；比较/触点走 pre/in）。
#   留这段说明，是怕后人又照老样子抄一份回来。

# ---- 触点 ----
function Compile-Contact($node, $cur) {
    $sym = Prop $node 'contact' $null
    if (-not $sym) { throw '触点缺少 contact 字段（符号名）' }
    $neg = [bool](Prop $node 'negated' $false)
    $edge = Prop $node 'edge' $null
    $acc = New-SymbolAccess $sym

    if ($edge) {
        $partName = 'PContact'
        if ($edge -eq 'N') { $partName = 'NContact' }
        elseif ($edge -ne 'P') { throw "触点的 edge 只能是 'P' 或 'N'，收到 '$edge'" }
        $bitSym = Prop $node 'edgeBit' $null
        if (-not $bitSym) { throw "触点 '$sym' 用了边沿检测（edge=$edge）但没有 edgeBit（边沿存储位）" }
        $bit = New-SymbolAccess $bitSym
        $uid = NewUid
        Add-PartRaw $uid ('<Part Name="' + $partName + '" UId="' + $uid + '" />')
        Wire-From $cur $uid 'pre'
        Wire-Value $acc $uid 'operand'
        Wire-Value $bit $uid 'bit'
        return @(@{ uid = $uid; pin = 'out' })
    }

    $uid = NewUid
    if ($neg) {
        Add-PartRaw $uid ('<Part Name="Contact" UId="' + $uid + '"><Negated Name="operand" /></Part>')
    } else {
        Add-PartRaw $uid ('<Part Name="Contact" UId="' + $uid + '" />')
    }
    Wire-From $cur $uid 'in'
    Wire-Value $acc $uid 'operand'
    return @(@{ uid = $uid; pin = 'out' })
}

# ---- 线圈 ----
function Compile-Coil($coil, $cur) {
    $sym = Prop $coil 'operand' $null
    if (-not $sym) { throw '线圈缺少 operand 字段（符号名）' }
    $ty = Prop $coil 'type' 'normal'
    $neg = [bool](Prop $coil 'negated' $false)
    $pn = 'Coil'
    if ($ty -eq 'S' -or $ty -eq 'Set') { $pn = 'SCoil' }
    elseif ($ty -eq 'R' -or $ty -eq 'Reset') { $pn = 'RCoil' }
    elseif ($ty -ne 'normal' -and $ty -ne 'Coil') { throw "线圈 type 只能是 normal/S/R，收到 '$ty'" }

    $acc = New-SymbolAccess $sym
    $uid = NewUid
    if ($neg) {
        Add-PartRaw $uid ('<Part Name="' + $pn + '" UId="' + $uid + '"><Negated Name="operand" /></Part>')
    } else {
        Add-PartRaw $uid ('<Part Name="' + $pn + '" UId="' + $uid + '" />')
    }
    if ($cur -ne 'RAIL' -and @($cur).Count -eq 0) {
        Err ("第 $script:NetNo 段「$script:NetTitle」：线圈 '$sym' 前面没有功率来源（上游最后一条指令不传递功率）")
    }
    Wire-From $cur $uid 'in'
    Wire-Value $acc $uid 'operand'
}

# ---- 比较（语法糖）----
function Compile-Compare($node, $cur) {
    $c = Prop $node 'compare' $null
    $op = Prop $c 'op' 'Eq'
    $ty = Prop $c 'type' $null
    $a = Prop $c 'a' $null
    $b = Prop $c 'b' $null

    # 类型：IR 没写就从操作数推
    if (-not $ty) {
        $ta = $null; $tb = $null
        if ($a -is [string]) { $ta = Get-SymbolType $a }
        if ($b -is [string]) { $tb = Get-SymbolType $b }
        $ty = $ta
        if (-not $ty) { $ty = $tb }
        if (-not $ty) { $ty = 'Int'; Warn "第 $script:NetNo 段：比较没写 type，按 Int 处理（操作数类型推不出来）" }
    }
    $typeMap = @{ '==' = 'Eq'; '=' = 'Eq'; '<>' = 'Ne'; '!=' = 'Ne'; '>' = 'Gt'; '>=' = 'Ge'; '<' = 'Lt'; '<=' = 'Le' }
    if ($typeMap.ContainsKey($op)) { $op = $typeMap[$op] }
    $lib = Get-Instr $op
    if (-not $lib) { throw "比较指令 '$op' 不在指令库里" }

    $va = New-Value $a $ty
    $vb = New-Value $b $ty
    $ta = $va.type; $tb = $vb.type
    if ($ta -and $tb -and -not (Type-Comparable $ta $tb)) {
        Err "第 $script:NetNo 段「$script:NetTitle」：比较两边类型不一致（$ta vs $tb），会编译报错"
    }

    $partName = Prop $lib 'part' $op
    $uid = NewUid
    Add-PartRaw $uid ('<Part Name="' + $partName + '" UId="' + $uid + '"><TemplateValue Name="SrcType" Type="Type">' +
        (XmlEsc $ty) + '</TemplateValue></Part>')
    Wire-From $cur $uid 'pre'
    Wire-Value $va.uid $uid 'in1'
    Wire-Value $vb.uid $uid 'in2'
    return @(@{ uid = $uid; pin = 'out' })
}

# ---- 赋值（语法糖）----
function Compile-Move($node, $cur) {
    $m = Prop $node 'move' $null
    $from = Prop $m 'from' $null
    $to = Prop $m 'to' $null
    if ($null -eq $to) { throw "move 缺少 to（目标）" }
    $ty = Prop $m 'type' $null
    if (-not $ty) {
        if ($from -is [string]) { $ty = Get-SymbolType $from }
        if (-not $ty) { $ty = Get-SymbolType $to }
        if (-not $ty) { $ty = 'Int' }
    }
    $vin = New-Value $from $ty
    if (-not ($to -is [string])) { throw "move 的 to 必须是符号名（不能是常量）" }
    $vout = New-SymbolAccess $to

    $uid = NewUid
    $mvTv = '<TemplateValue Name="Card" Type="Cardinality">1</TemplateValue>'
    Add-PartRaw $uid ('<Part Name="Move" UId="' + $uid + '">' + $mvTv + '</Part>')
    # eno 若最终没被用上，收尾时会自动补 DisabledENO="true"（与已验证写法一致）
    [void]$script:EnoParts.Add(@{ uid = $uid; part = 'Move'; attr = ''; tv = $mvTv; inst = '' })
    Wire-From $cur $uid 'en'
    Wire-Value $vin.uid $uid 'in'
    Wire-Out $uid 'out1' $vout
    return @(@{ uid = $uid; pin = 'eno' })
}

# ---- 指令框（核心）----
function Compile-Box($node, $cur, [bool]$isSeriesEnd) {
    $boxName = Prop $node 'box' $null
    if (-not $boxName) { $boxName = Prop $node 'call' $null }

    # --- 欠账 C：暂不支持的指令，直接拦住（不要凭空造部件）---
    # ★ 必须放在 Get-Instr 【之前】，理由（2026-10-09 实测）：
    #   JMP / JMPN / JMP_LIST / SWITCH 都在指令库里，但 **LABEL 根本不在库里**。
    #   放在后面的话，用户写 "box": "LABEL" 会先撞上 Get-Instr 的
    #   "指令库里没有 'LABEL' … 请核对【指令名的拼写与大小写】" —— 把他引到错误方向
    #   （他会去查拼写，而实际上是引擎【故意】不做这条指令，并备好了采集办法）。
    #   提前之后，这五种跳转指令得到的是同一条可执行的答复（拦住 + 采集配方）。
    #   副作用：哪个项目恰好有个自定义 FB 叫 "JMP"，也会被拦 —— 这种名字本来就该改。
    $unsup = Get-Unsupported $boxName
    if ($unsup) {
        throw ("第 $script:NetNo 段「$script:NetTitle」：指令 '$boxName' 引擎【暂不支持生成】。`n" +
               "   原因：$unsup")
    }

    $lib = Get-Instr $boxName
    if (-not $lib) {
        throw ("指令库里没有 '$boxName'。指令库是【三层】合并的（同名以靠前的为准）：" +
               "① 引擎\lib\instructions_collected.json（在装 TIA 的机器上采集的实测条目）" +
               "② 引擎\lib\instructions.json（人工整理）" +
               "③ 引擎\lib\instructions_manual.json（从官方手册自动推导）" +
               "。→ 先用 指令资料\手册指令总表.md 核对【指令名的拼写与大小写】；" +
               "确认拼写没错但库里确实没有，就在装 TIA 的机器上用 工具\collect_instruction.ps1 采集（把该指令拖进一段空程序，脚本自动抽出规范写法）。")
    }
    $partName = Prop $lib 'part' $boxName
    $kind = Prop $lib 'kind' 'fc'
    $instName = Prop $node 'instance' $null

    # --- 未实测提醒 ---
    # 指令库是分层的：verify="手册" 的条目是从西门子官方手册推导出来的，引脚没在
    # 真机上对过账。这种指令不是不能用，但第一次导入博图前最好先采集对账一次。
    # 这里在【编译期】就提醒，正好是"你要用它的那一刻"，比事后翻文档管用。
    $vf = [string](Prop $lib 'verify' '')
    # 本项目自定义块（FB_xxx / FC_xxx）不算"未实测的博图指令"，别误报。
    if ($vf -and $vf -notmatch '实测' -and $vf -notmatch '自定义块') {
        if (-not $script:VerifyWarned.ContainsKey($boxName)) {
            $script:VerifyWarned[$boxName] = $true
            $src = [string](Prop $lib 'source' '')
            $msg = "第 $script:NetNo 段「$script:NetTitle」：用到了【未在真机实测】的指令 '$boxName'（verify=$vf）。"
            if ($src) { $msg += "来源：$src。" }
            $msg += "第一次导入博图前，建议用 工具\collect_instruction.ps1 对账这条指令的引脚（详见 AGENTS.md 的指令覆盖说明）。"
            Warn $msg
        }
    }

    # --- 前置条件提醒（欠账 D）---
    # 通信类 / 工艺类指令不是拖出来就能跑的：PID 要先建工艺对象、TSEND_C 要先组态连接、
    # RDREC 要硬件标识符、CTRL_HSC 要先组态高速计数器……以前这些条目和普通指令长得一样，
    # 导入后才报一堆看不懂的错。现在编译期就把前置条件说出来（每条指令只提醒一次）。
    # 查表在 引擎\lib\prerequisites.json（单独一份，不受三层库遮挡影响）。
    $pq = Get-Prereq $boxName $lib
    if ($pq -and -not $script:PrereqWarned.ContainsKey($boxName)) {
        $script:PrereqWarned[$boxName] = $true
        Warn "第 $script:NetNo 段「$script:NetTitle」：指令 '$boxName' 【有前置条件，不做会编译不过】—— $pq"
    }

    if ($kind -eq 'fb' -and -not $instName) {
        throw ("'$boxName' 是 FB，必须写 instance（背景 DB 名）。例如：" + '{ "box": "' + $boxName + '", "instance": "我的定时器_DB" }')
    }

    $chain = Prop $lib 'chain' $null
    $chainIn = Prop $chain 'in' $null
    $chainOut = Prop $chain 'out' $null
    $chainUse = Prop $chain 'use' $null
    $useOv = Prop $node 'use' $null
    if ($useOv -and $useOv -ne '<rail>') { $chainUse = $useOv }
    if (-not $chainUse) { $chainUse = $chainIn }

    # chain 里的引脚名按 pins 里的真名纠正大小写（详见 Resolve-ChainPin 的注释）。
    # 必须在【这里】做：TemplateValue 的 Card 计算（from:"inputs"）也要用到纠正后的 chainUse。
    $pinListEarly = Get-PinList $lib
    $chainIn = Resolve-ChainPin $chainIn $pinListEarly
    $chainOut = Resolve-ChainPin $chainOut $pinListEarly
    $chainUse = Resolve-ChainPin $chainUse $pinListEarly
    if ($chainOut -eq '') { $chainOut = $null }

    # --- 建 Part ---
    $uid = NewUid
    $instXml = ''
    if ($kind -eq 'fb') {
        $iu = NewUid
        # ★ 背景实例的【作用域】不一定是 GlobalVariable：
        #   · 默认（引用一个独立的背景 DB）→ GlobalVariable
        #   · 但如果这个实例名是【当前块的接口成员】（典型：FB 的静态成员 T1 : TON_TIME）
        #     → 必须用 LocalVariable。
        #   依据：真机 V18 导出 LAD_计时测试.xml —— FB 里的 IEC 定时器就是
        #     <Instance Scope="LocalVariable"><Component Name="T1" /></Instance>
        #     类型由接口里的静态成员 T1 : TON_TIME 提供。
        #   ⚠ 对 IEC 定时器来说这不是"变通"，而是【唯一能自动化的写法】：
        #     定时器的全局背景 DB 属于【系统块】，而系统块组合在 Openness 里是只读的
        #     （'Create' is not supported by type 'PlcBlockComposition' —— 见 Openness 文档 p518），
        #     脚本根本创建不出来。详见 ../docs/internal/进度存档.md。
        #   （$script:CurBlockLocals 是普通 hashtable，键比较【不区分大小写】，
        #     与 Register-LocalsRecursive 写入时一致。）
        $iscope = 'GlobalVariable'
        if ($instName -and $script:CurBlockLocals -and $script:CurBlockLocals.ContainsKey([string]$instName)) {
            $iscope = 'LocalVariable'
        }
        # ★ instance 支持【点号路径】（2026-10-10 新增，为 IEC 定时器/计数器的全局背景 DB 铺路）：
        #   instance = "定时器_DB.T1"  →  <Instance Scope="GlobalVariable">
        #                                   <Component Name="定时器_DB" /><Component Name="T1" />
        #                                 </Instance>
        #   为什么需要：定时器/计数器的背景 DB 是【系统块】，Openness 建不出来（见上）。
        #   但我们可以在自己的【普通全局 DB】里声明一个成员 T1 : TON_TIME，让框调用它 —— 
        #   这样 OB 里也能用定时器，不必被迫用 FB。写法与真机导出里"访问 DB 成员"的
        #   <Component> 序列一致（见 参考\种子实例DB、PLC知识库\09_参考程序）。
        $compXml = ''
        foreach ($seg in @(Split-SymbolPath ([string]$instName))) {
            if ($seg) { $compXml += '<Component Name="' + (XmlEsc $seg) + '" />' }
        }
        $instXml = '<Instance Scope="' + $iscope + '" UId="' + $iu + '">' + $compXml + '</Instance>'
    }
    $ver = Get-InstrVersion $lib $boxName
    $attr = ''
    if ($ver) { $attr = ' Version="' + (XmlEsc $ver) + '"' }

    # --- TemplateValue ---
    $tvXml = ''
    $tvDef = Prop $lib 'tv' $null
    if ($tvDef) {
        foreach ($tp in $tvDef.PSObject.Properties) {
            $tvName = $tp.Name
            $spec = $tp.Value
            $tvType = Prop $spec 'type' 'Type'
            $tvVal = $null
            $nodeTypes = Prop $node 'types' $null
            if (HasProp $nodeTypes $tvName) {
                $tvVal = Prop $nodeTypes $tvName $null
            } elseif (HasProp $spec 'value') {
                $tvVal = Prop $spec 'value' $null
            } else {
                $fromPin = Prop $spec 'from' $null
                if ($fromPin -eq 'inputs') {
                    # ⚠ Card（输入个数）必须是【这个框最终会有几个输入脚】，不能只数 IR 里 pins 写的那几个。
                    #   2026-10-10 全覆盖真机导入踩到：A 框（与）只写了 in2（in1 由上游条件接进来），
                    #   这里数出 Card=1 → TIA 只给这个框建了 in1 一个脚，于是它报
                    #   「Wire with UId '8' references a connection named 'in2', at part with UId '5', which does not exist」。
                    #   所以要把 chain.use（当它本身是 inN 脚时，例如 A/O 的 in1）也算进去。
                    $seen = @{}
                    $nodePins = Prop $node 'pins' $null
                    if ($nodePins) { foreach ($pp in $nodePins.PSObject.Properties) { if ($pp.Name -match '^in\d+$') { $seen[$pp.Name] = $true } } }
                    if ($chainUse -and $chainUse -match '^in\d+$') { $seen[$chainUse] = $true }
                    $tvVal = [string]$seen.Count
                } elseif ($fromPin) {
                    $nodePins = Prop $node 'pins' $null
                    if (HasProp $nodePins $fromPin) {
                        $vv = Prop $nodePins $fromPin $null
                        if ($vv -is [string]) { $tvVal = Get-SymbolType $vv }
                        elseif ($vv -is [bool]) { $tvVal = 'Bool' }
                        elseif (Is-Number $vv) { if ($vv -is [double]) { $tvVal = 'Real' } else { $tvVal = 'Int' } }
                        elseif (HasProp $vv 'type') { $tvVal = Prop $vv 'type' $null }
                    }
                    if (-not $tvVal) {
                        foreach ($lp in (Get-PinList $lib)) {
                            if ($lp.name -ceq $fromPin -and $lp.type -ne 'Any') { $tvVal = $lp.type; break }
                        }
                    }
                }
            }
            if (-not $tvVal) {
                # 欠账 B：把"为什么推不出来 + 到底该写什么"讲清楚，别只丢一句"推不出值"。
                # 三种常见成因而对应的改法都列出来，省得来回试。
                $spec2 = Prop $tvDef $tvName $null
                $fromPin2 = Prop $spec2 'from' $null
                $cands = @()
                foreach ($lp in (Get-PinList $lib)) {
                    if ($lp.type -and $lp.type -ne 'Any') { $cands += ($lp.name + ':' + $lp.type) }
                }
                $hint = ''
                if ($fromPin2) {
                    $hint = "它要从引脚 '$fromPin2' 的值推出来，但那个值推不出类型" +
                            "（是没在 tags/DB 里登记过的符号？还是空值？）。"
                } else {
                    $hint = "它的取值规则库里没写清楚。"
                }
                $libTypes = ''
                if ($cands.Count -gt 0) { $libTypes = "库里这条指令已知类型的脚：" + (($cands | Select-Object -First 8) -join ', ') + "。" }
                $src2 = [string](Prop $lib 'source' '')
                $srcHint = ''
                if ($src2) { $srcHint = "来源：$src2（引脚/类型的官方原文见 指令资料\手册指令总表.md）。" }
                Err ("第 $script:NetNo 段「$script:NetTitle」：指令 '$boxName' 的 TemplateValue '$tvName' 推不出值。" +
                     $hint + $libTypes + $srcHint +
                     "→ 最省事的改法：在 IR 的 box 里显式指定，例如 `"types`": { `"$tvName`": `"Int`" }（把 Int 换成该脚真正的数据类型）。" +
                     "也可把用到的符号先登记进 tags 或 dataBlocks，引擎就能自动推。")
                $tvVal = 'Int'
            }
            $tvXml += '<TemplateValue Name="' + $tvName + '" Type="' + $tvType + '">' + (XmlEsc $tvVal) + '</TemplateValue>'
        }
    }
    # ⚠ <Part> 里子元素【顺序】是强制的：Instance 必须在 TemplateValue 之前！
    #   真机 V18 导出的 TON 长这样：
    #     <Part Name="TON" Version="1.0" UId="27"><Instance ...><Component Name="IEC_Timer_0_DB"/></Instance>
    #       <TemplateValue Name="time_type" Type="Type">Time</TemplateValue></Part>
    #   原来这里是 $tvXml + $instXml（顺序反了）。以前从没暴露，是因为【没有一条指令
    #   同时有 Instance 和 TemplateValue】—— 给 TON 补上 time_type 之后才踩到。TIA 报：
    #     元素 "Part" 的子元素 "Instance" 无效。应为可能元素的列表:
    #     "TemplateValue, AutomaticTyped, Invisible, Negated, Comment"
    Add-PartRaw $uid ('<Part Name="' + (XmlEsc $partName) + '"' + $attr + ' UId="' + $uid + '">' + $instXml + $tvXml + '</Part>')

    # --- 记录：铁律 8（一段一个引脚多的块）/ 铁律 11（一个 MC 框一个独立背景 DB）---
    $nl = Prop $lib 'netLimit' $null
    [void]$script:NetBoxes.Add(@{ name = $boxName; limit = $nl })
    if ($kind -eq 'fb' -and $instName) {
        if ($script:BlockInstances.ContainsKey($instName)) {
            $prevNet = $script:BlockInstances[$instName].net
            if ($prevNet -ne $script:NetNo) {
                Err ("块 '$script:CurBlock'：背景 DB '$instName' 在第 $prevNet 段和第 $script:NetNo 段被调用了两次。" +
                     "同一个背景 DB 在一个扫描周期里被调用两次会出错（铁律 11）——给每一处调用【各建一个独立背景 DB】。")
            }
        } else {
            $script:BlockInstances[$instName] = @{ net = $script:NetNo; box = $boxName }
        }
    }

    # --- 引脚 ---
    $wired = New-PinSet
    $libPinList = Get-PinList $lib

    if ($chainIn) {
        if ($cur -eq 'RAIL') {
            Wire-Rail $uid $chainIn; $wired[$chainIn] = $true
        } elseif ($chainUse -ceq $chainIn) {
            # ⚠ 必须用 -ceq，不能用 -eq！PowerShell 的 -eq 对字符串【大小写不敏感】，
            #   于是 'EN' -eq 'en' 会判成 true。RTM 这条指令同时有 en 和 EN 两个脚，
            #   2026-10-10 全覆盖冒烟测到：写成 -eq 时走的是这一支，只接了 en，
            #   EN 从来没接上 → 引擎报"必需引脚 'EN' 没接线"，RTM 直接不可用。
            Wire-From $cur $uid $chainIn; $wired[$chainIn] = $true
        } else {
            Wire-From $cur $uid $chainUse; $wired[$chainUse] = $true
            Wire-Rail $uid $chainIn; $wired[$chainIn] = $true
        }
    } elseif ($chainUse) {
        Wire-From $cur $uid $chainUse; $wired[$chainUse] = $true
    }

    $nodePins = Prop $node 'pins' $null
    $nodeOuts = Prop $node 'outs' $null

    foreach ($lp in $libPinList) {
        $pinName = $lp.name
        if ($wired.ContainsKey($pinName)) { continue }

        $hasVal = HasProp $nodePins $pinName
        $hasOut = HasProp $nodeOuts $pinName
        if ($hasOut) {
            $acc = New-SymbolAccess (Prop $nodeOuts $pinName $null)
            Wire-Out $uid $pinName $acc; $wired[$pinName] = $true
        } elseif ($hasVal) {
            $v = Prop $nodePins $pinName $null
            if (HasProp $v 'open') { Wire-Open $uid $pinName }
            else {
                $val = New-Value $v $lp.type
                Wire-Value $val.uid $uid $pinName
            }
            $wired[$pinName] = $true
        } else {
            # ⚠ chain.out（也就是 eno）：【不要】补 OpenCon。
            #   它是"向下游传递功率"的脚，由收尾逻辑决定：
            #   没人用它 → 加 DisabledENO="true"（当年实测通过的就是这个写法）。
            #   若这里补了 OpenCon，Has-Wire 查的是 "P|" 键、查不到 "OPEN|" 键，
            #   收尾逻辑会误判成"没接线"→ 同时出现 DisabledENO 和 eno 连线，矛盾。
            if ($chainOut -ne '' -and $pinName -ceq $chainOut) { continue }
            if ($lp.dir -eq 'out' -or $lp.flag -eq 'opt') {
                Wire-Open $uid $pinName; $wired[$pinName] = $true
            } else {
                Err "第 $script:NetNo 段「$script:NetTitle」：指令 '$boxName' 的必需引脚 '$pinName' 没接线。" +
                    "→ 在 box 的 `"pins`" 里给它一个值，或把库里的该脚标成 ':opt'"
            }
        }
    }

    # --- 动态引脚（如 O 的 in3/in4…）---
    $rep = Prop $lib 'repeat' $null
    if ($rep -and $nodePins) {
        $prefix = Prop $rep 'prefix' 'in'
        $rType = Prop $rep 'type' 'Bool'
        foreach ($pp in $nodePins.PSObject.Properties) {
            $pinName = $pp.Name
            if ($wired.ContainsKey($pinName)) { continue }
            if ($pinName -notmatch ('^' + [regex]::Escape($prefix) + '\d+$')) { continue }
            $val = New-Value (Prop $nodePins $pinName $null) $rType
            Wire-Value $val.uid $uid $pinName
            $wired[$pinName] = $true
        }
    }
    if ($nodePins) {
        foreach ($pp in $nodePins.PSObject.Properties) {
            $pinName = $pp.Name
            if ($wired.ContainsKey($pinName)) { continue }
            $known = $false
            foreach ($lp in $libPinList) { if ($lp.name -ceq $pinName) { $known = $true; break } }
            if (-not $known -and $chainIn -and $pinName -ceq $chainIn) { $known = $true }
            if (-not $known -and $rep) { if ($pinName -match ('^' + [regex]::Escape((Prop $rep 'prefix' 'in')) + '\d+$')) { $known = $true } }
            if (-not $known) {
                $names = ($libPinList | ForEach-Object { $_.name }) -join ', '
                Err "第 $script:NetNo 段「$script:NetTitle」：指令 '$boxName' 没有引脚 '$pinName'（拼错了？还是库里漏了？）。该指令可用引脚：$names"
            }
        }
    }

    if ($chainOut -ceq 'eno') {
        # noEno：这类指令【不允许】禁用 ENO（真机实测：TIA 报
        #   "ENO cannot be deactivated for the 'TON' instruction"）。
        #   所以它们的 eno 即使没往下一级接，也不能补 DisabledENO="true"。
        #   库里用 "noDisabledEno": true 标记（见 instructions.json 的 TON）。
        [void]$script:EnoParts.Add(@{ uid = $uid; part = $partName; attr = $attr; tv = $tvXml; inst = $instXml;
                                      noEno = [bool](Prop $lib 'noDisabledEno' $false) })
    }
    if ($chainOut) { return @(@{ uid = $uid; pin = $chainOut }) }
    if (-not $isSeriesEnd) {
        Err "第 $script:NetNo 段「$script:NetTitle」：指令 '$boxName' 不传递功率，只能放在串联支路的最后（它后面还有别的部件）"
    }
    return @()
}

# ---- 并联 ----
function Compile-Parallel($node, $cur) {
    $branches = @(Prop $node 'parallel' $null)
    if ($branches.Count -lt 2) { Warn "第 $script:NetNo 段：parallel 只有 $($branches.Count) 条支路，没必要并联" }
    $outs = New-Object System.Collections.ArrayList
    $bi = 0
    foreach ($br in $branches) {
        $bi++
        $nodes = @($br)
        if ($nodes.Count -eq 0) { Err "第 $script:NetNo 段：parallel 的第 $bi 条支路是空的"; continue }
        $r = Compile-Series $nodes $cur $false
        foreach ($x in @($r)) { [void]$outs.Add($x) }
    }
    return @($outs)
}

# ---- 串联 ----
function Compile-Series($nodes, $cur, [bool]$branchIsEnd) {
    $list = @($nodes)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $node = $list[$i]
        $isLast = ($i -eq $list.Count - 1)
        $cur = Compile-Node $node $cur $isLast
    }
    return $cur
}

function Compile-Node($node, $cur, [bool]$isSeriesEnd) {
    # 每个节点独立容错：一处写错不会中断整轮编译，所有错一次报全。
    try {
        if ($null -eq $node) { throw '节点是 null（IR 里多了个逗号？）' }
        if (HasProp $node 'contact') { return Compile-Contact $node $cur }
        if (HasProp $node 'compare') { return Compile-Compare $node $cur }
        if (HasProp $node 'move') { return Compile-Move $node $cur }
        if (HasProp $node 'parallel') { return Compile-Parallel $node $cur }
        if ((HasProp $node 'box') -or (HasProp $node 'call')) { return Compile-Box $node $cur $isSeriesEnd }
        if (HasProp $node 'coil') { throw '线圈要写在 rung 的 coils 数组里，不能混在 series 中' }
        throw "无法识别的节点（键名应为 contact/compare/move/parallel/box 之一）：$($node | ConvertTo-Json -Compress -Depth 5)"
    } catch {
        Err ("第 $script:NetNo 段「$script:NetTitle」：这一段里有个部件编译失败 → " + $_.Exception.Message)
        return @()
    }
}

# ---------------------------------------------------------------------------
# 网络组装
# ---------------------------------------------------------------------------
function Normalize-Flg([string]$frag) {
    # 铁律 5 + 铁律 6 的归一化（与已验证的 gen_simple 的 TidyFlg 同逻辑）
    $ns = 'http://www.siemens.com/automation/Openness/SW/NetworkSource/FlgNet/v4'
    $wrap = '<FlgNet xmlns="' + $ns + '">' + $frag + '</FlgNet>'
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($wrap)
    $nsm = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $nsm.AddNamespace('f', $ns)
    $parts = $doc.SelectSingleNode('/f:FlgNet/f:Parts', $nsm)
    if ($parts) {
        $kids = @($parts.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })
        $sorted = @($kids | Sort-Object { [int]$_.GetAttribute('UId') })
        foreach ($k in $kids) { [void]$parts.RemoveChild($k) }
        foreach ($k in $sorted) { [void]$parts.AppendChild($k) }
    }
    foreach ($w in $doc.SelectNodes('/f:FlgNet/f:Wires/f:Wire', $nsm)) {
        $kids = @($w.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })
        if ($kids.Count -lt 3) { continue }
        if (@($kids | Where-Object { $_.LocalName -ne 'NameCon' }).Count -gt 0) { continue }
        $first = $kids[0]
        $rest = @($kids[1..($kids.Count - 1)] | Sort-Object { [int]$_.GetAttribute('UId') })
        foreach ($k in $kids) { [void]$w.RemoveChild($k) }
        [void]$w.AppendChild($first)
        foreach ($k in $rest) { [void]$w.AppendChild($k) }
    }
    return $doc.DocumentElement.InnerXml
}

function Compile-Network($net, [int]$netNo) {
    $script:NetNo = $netNo
    $title = Prop $net 'title' ("程序段 $netNo")
    $script:NetTitle = $title
    $comment = Prop $net 'comment' ''

    Init-Network

    $rungs = @(Prop $net 'rungs' $null)
    if ($rungs.Count -eq 0) {
        # 允许"整段就是一个框"
        $one = Prop $net 'box' $null
        if ($one) {
            $rungs = @(@{ series = @(@{ box = $one; instance = (Prop $net 'instance' $null); pins = (Prop $net 'pins' $null); outs = (Prop $net 'outs' $null) }); coils = @() })
        }
    }
    if ($rungs.Count -eq 0) { Err "第 $netNo 段「$title}」：没有任何 rungs（这一段是空的）" }

    foreach ($rung in $rungs) {
        $series = @(Prop $rung 'series' @())
        $coils = @(Prop $rung 'coils' @())
        $cur = 'RAIL'
        if ($series.Count -gt 0) { $cur = Compile-Series $series 'RAIL' ($coils.Count -eq 0) }
        # 末端可以是：
        #   ① 线圈 {operand,type}                  → 终结这一路
        #   ② 一个节点（比如 move）                 → 与别的末端【并联】共用上游的同一个输出
        #      （一个源 → 多个目标写成一根线，这正是铁律 3/12 允许、而且原工程在用的写法：
        #        "R 运行中" 和 "步号:=0" 并联挂在同一个触点后面）
        foreach ($c in $coils) {
            if (HasProp $c 'operand') { Compile-Coil $c $cur }
            else { [void](Compile-Series @($c) $cur $true) }
        }
        $rc = Prop $rung 'comment' $null
        if ($rc) { }   # 支路级注释暂不进 XML（TIA 的 LAD 只支持段标题/段注释）
    }

    # 事后决定 Move 之类是否加 DisabledENO
    foreach ($ep in $script:EnoParts) {
        if ($ep.noEno) { continue }   # TON/TOF/TP/TONR 等不允许禁用 ENO
        if (-not (Has-Wire $ep.uid 'eno')) {
            foreach ($p in $script:Parts) {
                if ($p.uid -eq $ep.uid) {
                    $p.xml = $p.xml.Replace('<Part Name="' + $ep.part + '"', '<Part Name="' + $ep.part + '" DisabledENO="true"')
                    break
                }
            }
        }
    }

    # 铁律 8：一个程序段里只能放一个"引脚很多"的块
    foreach ($grp in ($script:NetBoxes | Where-Object { $_.limit } | Group-Object { $_.name })) {
        $lim = $grp.Group[0].limit
        if ($grp.Count -gt $lim) {
            Err ("第 $script:NetNo 段「$script:NetTitle」：'$($grp.Name)' 出现了 $($grp.Count) 次，但一段最多只能放 $lim 个（铁律 8）。" +
                 "→ 报错原文是「部件列表中的部件、电源线的连接以及包含两个以上 I/O 的其它所有程序段都必需位于同一个序列中」。把它拆到不同的程序段里。")
        }
    }

    # 组装
    $partsXml = ''
    foreach ($p in $script:Parts) { $partsXml += $p.xml }
    $wiresXml = ''
    $first = $true
    foreach ($w in $script:Wires) {
        if ($w.targets.Count -eq 0) { continue }
        if (-not $first) { $wiresXml += "`r`n    " }
        $first = $false
        $wiresXml += '<Wire UId="' + $w.uid + '">' + $w.head
        foreach ($t in $w.targets) { $wiresXml += $t }
        $wiresXml += '</Wire>'
    }
    $frag = "  <Parts>" + $partsXml + "</Parts>`r`n  <Wires>`r`n    " + $wiresXml + "`r`n  </Wires>"
    return Normalize-Flg $frag
}

# ---------------------------------------------------------------------------
# 网络 → CompileUnit XML
# ---------------------------------------------------------------------------
function Net-ToCompileUnit([string]$flg, [string]$title, [string]$comment, [int]$cuId) {
    $t = $cuId + 1; $tc = $cuId + 2; $m = $cuId + 3; $mc = $cuId + 4
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('      <SW.Blocks.CompileUnit ID="' + $cuId + '" CompositionName="CompileUnits">')
    [void]$sb.AppendLine('        <AttributeList>')
    [void]$sb.AppendLine('          <NetworkSource><FlgNet xmlns="http://www.siemens.com/automation/Openness/SW/NetworkSource/FlgNet/v4">')
    [void]$sb.AppendLine($flg)
    [void]$sb.AppendLine('</FlgNet></NetworkSource>')
    [void]$sb.AppendLine('          <ProgrammingLanguage>LAD</ProgrammingLanguage>')
    [void]$sb.AppendLine('        </AttributeList>')
    [void]$sb.AppendLine('        <ObjectList>')
    [void]$sb.AppendLine('          <MultilingualText ID="' + $t + '" CompositionName="Title"><ObjectList>')
    [void]$sb.AppendLine('            <MultilingualTextItem ID="' + $tc + '" CompositionName="Items"><AttributeList>')
    [void]$sb.AppendLine('              <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
    [void]$sb.AppendLine('              <Text>' + (XmlEsc $title) + '</Text>')
    [void]$sb.AppendLine('            </AttributeList></MultilingualTextItem>')
    [void]$sb.AppendLine('          </ObjectList></MultilingualText>')
    [void]$sb.AppendLine('          <MultilingualText ID="' + $m + '" CompositionName="Comment"><ObjectList>')
    [void]$sb.AppendLine('            <MultilingualTextItem ID="' + $mc + '" CompositionName="Items"><AttributeList>')
    [void]$sb.AppendLine('              <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
    [void]$sb.AppendLine('              <Text>' + (XmlEsc $comment) + '</Text>')
    [void]$sb.AppendLine('            </AttributeList></MultilingualTextItem>')
    [void]$sb.AppendLine('          </ObjectList></MultilingualText>')
    [void]$sb.AppendLine('        </ObjectList>')
    [void]$sb.Append('      </SW.Blocks.CompileUnit>')
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# 块 XML：OB / FB / FC / GlobalDB / 变量表
# ---------------------------------------------------------------------------
$script:SecMap = @{
    'input' = 'Input'; 'output' = 'Output'; 'inout' = 'InOut'
    'temp' = 'Temp'; 'constant' = 'Constant'; 'static' = 'Static'; 'return' = 'Return'
}

# 每种块要写哪几个接口段、按什么顺序。
# ⚠ OB 的 Input/Temp/Constant 是【实测确认】的（旧工程生成的 OB1 导入编译通过）。
#   FB/FC 的段清单来自 TIA 接口编辑器的标准顺序，标为【待实测】——
#   如果你那台机器上 FB/FC 导入报接口相关的错，改 配置\profile.json 的
#   blocks.sections.FB / .FC 覆盖即可（参见 参考\完整工作流.md）。
function Get-Sections($block, [string]$blockType) {
    $defaults = @{
        'OB' = @('Input', 'Temp', 'Constant')
        'FB' = @('Input', 'Output', 'InOut', 'Static', 'Temp', 'Constant')
        'FC' = @('Input', 'Output', 'InOut', 'Temp', 'Constant', 'Return')
    }
    $list = @($defaults[$blockType])

    # profile 覆盖
    $bcfg = Prop (Prop $script:Profile 'blocks' $null) 'sections' $null
    $ovr = Prop $bcfg $blockType $null
    if ($ovr) { $list = @($ovr) }

    # IR 里额外声明的段，追加到末尾
    $iface = Prop $block 'interface' $null
    if ($iface) {
        foreach ($ip in $iface.PSObject.Properties) {
            $sec = $script:SecMap[$ip.Name.ToLowerInvariant()]
            if ($sec -and ($list -notcontains $sec)) { $list += $sec }
        }
    }
    return $list
}

# ---------------------------------------------------------------------------
# 成员（Member）XML —— 欠账 A：数组 / STRUCT 嵌套
# ---------------------------------------------------------------------------
# 一条成员能长成三种样子：
#   ① 扁平标量  { "name":"速度", "type":"Real" }
#   ② 数组      { "name":"计数", "type":"Int", "array": { "from":0, "to":9 } }
#                 → Datatype="Array[0..9] of Int"
#      也可以直接写 { "name":"计数", "type":"Array[0..9] of Int" }（原样透传，等效）
#   ③ 结构      { "name":"配方", "members":[ {"name":"长度","type":"Real"}, … ] }
#                 → Datatype="Struct" + 子 <Sections>
#      结构与数组可组合：{ "name":"工位", "type":"\"工位UDT\"", "array":{…}, "members":[…] }
#
# 写法依据 —— 【真机 V18 导出的对账结果，不是猜的】：
#   PLC知识库\09_参考程序\环形检测demo_导出\block_Moons_PN_DB.xml
#   PLC知识库\09_参考程序\环形检测demo_导出\udt_Moons_PN_Input.xml
#     · 数组成员 = Datatype 里就是字符串 "Array[0..4] of Int"，外在形态跟标量成员一样：
#         <Member Name="Count" Datatype="Array[0..4] of Int" Remanence="NonRetain" Accessibility="Public"> + <AttributeList>
#     · 结构成员 = 在 <AttributeList> 之后加 <Sections><Section Name="None">…</Section></Sections>：
#         <Member Name="Ton" Datatype="Array[0..4] of IEC_TIMER" Remanence="NonRetain" Accessibility="Public">
#           <AttributeList>…</AttributeList>
#           <Sections><Section Name="None"><Member Name="PT" Datatype="Time" />…</Section></Sections>
#         </Member>
#     · ⚠【嵌套层的成员用最简形态】<Member Name="X" Datatype="Y" /> —— 真机导出里子成员
#       【没有】Remanence、也【没有】<AttributeList>。所以嵌套层别照抄顶层的四连属性。
# 已声明的 UDT 名字（从 program.json 的 dataTypes 建起来）→ 成员名 → 成员定义
$script:DataTypes = @{}

# UDT / 自定义类型引用要不要加引号？
#   【真机 V18 实测】引用自定义类型必须带双引号：Datatype="&quot;UDT_配方&quot;"；
#   基本类型（Int/Real/…）则【不能】带。这里按"是不是已声明的 dataTypes 名字"自动加，
#   所以 IR 里直接写 "type": "UDT_配方" 就行，不用手写转义引号。
function Format-UdtRef([string]$t) {
    if (-not $t) { return $t }
    $s = $t.Trim()
    if ($s.StartsWith('"')) { return $s }                       # 已带引号，原样透传
    if ($script:DataTypes.ContainsKey($s)) { return '"' + $s + '"' }
    return $s
}

# 成员的数据类型。返回 $null 表示"缺类型"，由 Get-MemberDatatype 负责报错。
#
# ⚠【真机 V18 证否的一条】（很重要，别再走回头路）：
#   匿名的内联结构【写不出来】。8 种候选写法让 TIA 逐个裁判，结论：
#     · Datatype 是 <Member> 的【必需】属性 —— 不写连导入都过不去
#       （"Member: 缺少必需的特性 Datatype"）
#     · 而 Datatype="Struct" / "Array[1..3] of Struct" 能导入，但编译必报
#       "A structure without components is not allowed"
#   所以"给 members 就当结构"这条老路是错的。嵌套结构必须【先定义命名 UDT】，
#   再用 "type": "UDT名" 引用（真机编译通过）。
#   证据与完整裁判表：../docs/internal/真机验证记录.md §2
function Resolve-Datatype($mem) {
    $ty = Prop $mem 'type' $null
    $arr = Prop $mem 'array' $null
    if ($arr) {
        $from = Prop $arr 'from' $null
        $to = Prop $arr 'to' $null
        if ($null -eq $from -or $null -eq $to) { return $null }
        if (-not $ty) { return $null }      # 数组元素类型必须明确给
        return ('Array[' + $from + '..' + $to + '] of ' + (Format-UdtRef $ty))
    }
    if (-not $ty) { return $null }
    return (Format-UdtRef $ty)
}

# 报错版：生成阶段用（会通过 Err 收集成"哪一块/哪个成员"的错）
function Get-MemberDatatype($mem, [string]$owner, [string]$mn) {
    $t = Resolve-Datatype $mem
    if ($t) { return $t }
    $arr = Prop $mem 'array' $null
    if ($arr -and ($null -eq (Prop $arr 'from' $null) -or $null -eq (Prop $arr 'to' $null))) {
        Err "$owner 的成员 '$mn' 的 array 要同时给 from 和 to（写成 { `"from`": 0, `"to`": 9 }）"
    } elseif ($arr) {
        Err ("$owner 的成员 '$mn' 是数组但没给元素类型。" +
             "→ 加 `"type`": `"Int`" 这样的元素类型；元素是自定义结构时，" +
             "先在 dataTypes 里定义 UDT，再写 `"type`": `"UDT名`"")
    } else {
        Err ("$owner 的成员 '$mn' 缺 type。" +
             "⚠ 匿名内联结构【写不出来】：真机 V18 实测 Datatype=`"Struct`" 会报 " +
             "'A structure without components is not allowed'（8 种候选写法全被证否）。" +
             "→ 请在 program.json 的 dataTypes 里把它定义成 UDT，再用 `"type`": `"UDT名`" 引用它。")
    }
    return $null
}

# 子成员定义（只用于 dataTypes 里的 UDT）—— 不再允许出现在 DB/FB/FC 的成员上
if (-not (Get-Variable -Name 'membersWarned' -Scope script -ErrorAction SilentlyContinue)) {
    $script:membersWarned = @{}
}
function Test-NoInlineMembers($mem, [string]$owner, [string]$mn) {
    $children = @(Prop $mem 'members' @())
    if ($children.Count -eq 0) { return $true }
    if (HasProp $mem 'type') {
        Warn ("$owner 的成员 '$mn' 既有 type 又有子成员 —— 子成员定义被【忽略】。" +
              "成员类型由 type 决定；要改结构就去改那个 UDT。")
        return $true
    }
    Err ("$owner 的成员 '$mn' 用 [子成员] 直接描述了结构，但匿名内联结构【写不出来】：" +
         "真机 V18 实测 Datatype=`"Struct`" 会报 'A structure without components is not allowed'。" +
         "→ 请在 program.json 的 dataTypes 里定义成 UDT（例如 `"name`": `"UDT_$mn`"），" +
         "然后把这个成员改成 `"type`": `"UDT_$mn`"。")
    return $false
}

# 把一条成员（含结构里的子成员）登记进一张"名字 → $true"的表（用于局部变量识别）
function Register-LocalsRecursive($mem, $table) {
    $mn = Prop $mem 'name' $null
    if ($mn) { $table[$mn] = $true }
    foreach ($sub in @(Prop $mem 'members' @())) { Register-LocalsRecursive $sub $table }
}

# 把成员登记进符号类型表（键名 "DB名.成员"）。
#   · 成员类型是已声明的 UDT → 继续把该 UDT 的子成员登记成 "DB名.成员.子成员"，
#     这样引用 DB_参数.配方.长度 时引擎能推出类型（否则 compare/move 会说推不出来）。
#   · 成员本身还带 members（老写法）→ 也登记（虽然生成阶段会报错，但登记不影响）。
function Register-MemberTypes($prefix, $members, [string]$ownerLabel) {
    foreach ($m in @($members)) {
        $mn = Prop $m 'name' $null
        if (-not $mn) { continue }
        $mt = Resolve-Datatype $m
        $full = $prefix + '.' + $mn
        if ($mt) { Add-SymbolType $full $mt }
        # 引用 UDT：把 UDT 的成员也登记进来（一层就够 —— 嵌套的 UDT 在它自己那层展开）
        $refName = $null
        if ($mt) {
            $probe = $mt
            $e = Get-ArrayElemType $probe
            if ($e) { $probe = $e }
            $probe = $probe.Trim().Trim('"')
            if ($script:DataTypes.ContainsKey($probe)) { $refName = $probe }
        }
        if ($refName) {
            Register-MemberTypes $full @(Prop $script:DataTypes[$refName] 'members' @()) $ownerLabel
            continue
        }
        $subs = @(Prop $m 'members' @())
        if ($subs.Count -gt 0) { Register-MemberTypes $full $subs $ownerLabel }
    }
}

# UDT（SW.Types.PlcStruct）里的一个成员。
# ⚠ 形态照【真机导出】+【真机编译通过】的写法：
#     <Member Name="长度" Datatype="Real">
#       <AttributeList> …四连… </AttributeList>
#     </Member>
#   注意：UDT 成员【没有】Remanence、也【没有】Accessibility —— 与 DB 顶层成员不同。
#   依据：PLC知识库\09_参考程序\环形检测demo_导出\udt_Moons_PN_Input.xml
function New-UdtMemberXml($mem, [string]$owner, [string]$indent) {
    $mn = Prop $mem 'name' $null
    if (-not $mn) { Err "$owner 有成员缺 name"; return '' }
    $mt = Get-MemberDatatype $mem $owner $mn
    if (-not $mt) { return '' }
    if (HasProp $mem 'start') { Warn "$owner 的成员 '$mn' 的 start 没写进 XML（UDT 成员起始值未对账），已忽略。" }
    $cm = Prop $mem 'comment' $null
    $x = $indent + '<Member Name="' + (XmlEsc $mn) + '" Datatype="' + (XmlEsc $mt) + '">' + "`r`n"
    $x += $indent + "  <AttributeList>`r`n"
    $x += $indent + '    <BooleanAttribute Name="ExternalAccessible" SystemDefined="true">true</BooleanAttribute>' + "`r`n"
    $x += $indent + '    <BooleanAttribute Name="ExternalVisible" SystemDefined="true">true</BooleanAttribute>' + "`r`n"
    $x += $indent + '    <BooleanAttribute Name="ExternalWritable" SystemDefined="true">true</BooleanAttribute>' + "`r`n"
    $x += $indent + '    <BooleanAttribute Name="SetPoint" SystemDefined="true">false</BooleanAttribute>' + "`r`n"
    $x += $indent + "  </AttributeList>`r`n"
    if ($cm) { $x += $indent + '  <Comment><MultiLanguageText Lang="' + (XmlEsc $script:Culture) + '">' + (XmlEsc $cm) + '</MultiLanguageText></Comment>' + "`r`n" }
    $x += $indent + '</Member>'
    return $x
}

# UDT（PLC 数据类型）→ SW.Types.PlcStruct XML。
# 【真机 V18 验证通过】：这个形态导进工程后 TIA 报
#   "The data type was successfully updated. | Path=UDT_配方 (UDT)"，
#   并且引用它的 DB 与 OB 都编译通过。
function Build-DataType($dt) {
    $name = Prop $dt 'name' $null
    if (-not $name) { Err '有 UDT 缺 name'; return '' }
    $comment = Prop $dt 'comment' ''
    $members = @(Prop $dt 'members' @())
    if ($members.Count -eq 0) { Err "UDT '$name' 一个成员都没有（TIA 会报 A structure without components is not allowed）" }

    $mems = ''
    foreach ($m in $members) {
        $x = New-UdtMemberXml $m ("UDT '$name'") '    '
        if ($x) { $mems += $x + "`r`n" }
    }
    if ($mems.EndsWith("`r`n")) { $mems = $mems.Substring(0, $mems.Length - 2) }

    $nl = "`r`n"
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.AppendLine('<Document>')
    [void]$sb.AppendLine('  <Engineering version="' + (XmlEsc $script:EngVersion) + '" />')
    [void]$sb.AppendLine('  <SW.Types.PlcStruct ID="0">')
    [void]$sb.AppendLine('    <AttributeList>')
    [void]$sb.AppendLine('      <Interface><Sections xmlns="http://www.siemens.com/automation/Openness/SW/Interface/v5">')
    [void]$sb.AppendLine('  <Section Name="None">')
    [void]$sb.AppendLine($mems)
    [void]$sb.AppendLine('  </Section>')
    [void]$sb.AppendLine('</Sections></Interface>')
    [void]$sb.AppendLine('      <Name>' + (XmlEsc $name) + '</Name>')
    [void]$sb.AppendLine('      <Namespace />')
    [void]$sb.AppendLine('    </AttributeList>')
    [void]$sb.AppendLine('    <ObjectList>')
    [void]$sb.AppendLine('      <MultilingualText ID="1" CompositionName="Comment"><ObjectList>')
    [void]$sb.AppendLine('        <MultilingualTextItem ID="2" CompositionName="Items"><AttributeList>')
    [void]$sb.AppendLine('          <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
    [void]$sb.AppendLine('          <Text>' + (XmlEsc $comment) + '</Text>')
    [void]$sb.AppendLine('        </AttributeList></MultilingualTextItem>')
    [void]$sb.AppendLine('      </ObjectList></MultilingualText>')
    [void]$sb.AppendLine('    </ObjectList>')
    [void]$sb.AppendLine('  </SW.Types.PlcStruct>')
    [void]$sb.Append('</Document>')
    return $sb.ToString()
}

# 全局DB 顶层的成员：多行形态，带 Remanence + 四连 AttributeList。
# ⚠ 扁平成员的输出必须与改造前【逐字节一致】（16 段回归 / DB_循环 11 项比对依赖它）。
function New-DbMemberXml($mem, [string]$dbName, [bool]$memberComments, [string]$indent) {
    $mn = Prop $mem 'name' $null
    if (-not $mn) { Err "数据块 '$dbName' 有成员缺 name"; return '' }
    if (-not (Test-NoInlineMembers $mem "数据块 '$dbName'" $mn)) { return '' }
    $mt = Get-MemberDatatype $mem $dbName $mn
    if (-not $mt) { return '' }   # 具体原因 Get-MemberDatatype 已经报过了，别重复报
    $sv = Prop $mem 'start' $null
    $mc = Prop $mem 'comment' $null
    $remanence = Prop $mem 'remanence' 'NonRetain'
    # 引用 UDT/数组时，"起始值"是整块字面量，形态未对账 → 忽略并告警
    if ($sv -ne $null -and "$sv" -ne '' -and ($mt -match '^(Array\s*\[|")')) {
        Warn "数据块 '$dbName' 的成员 '$mn' 是 UDT/数组，start 起始值未对账，已忽略。"
        $sv = $null
    }
    $x = $indent + '<Member Name="' + (XmlEsc $mn) + '" Datatype="' + (XmlEsc $mt) + '" Remanence="' + (XmlEsc $remanence) + '" Accessibility="Public">' + "`r`n"
    $x += $indent + "  <AttributeList>`r`n"
    $x += $indent + '    <BooleanAttribute Name="ExternalAccessible" SystemDefined="true">true</BooleanAttribute>' + "`r`n"
    $x += $indent + '    <BooleanAttribute Name="ExternalVisible" SystemDefined="true">true</BooleanAttribute>' + "`r`n"
    $x += $indent + '    <BooleanAttribute Name="ExternalWritable" SystemDefined="true">true</BooleanAttribute>' + "`r`n"
    $x += $indent + '    <BooleanAttribute Name="SetPoint" SystemDefined="true">false</BooleanAttribute>' + "`r`n"
    $x += $indent + "  </AttributeList>`r`n"
    if ($mc -and $memberComments) {
        $x += $indent + '  <Comment><MultiLanguageText Lang="' + (XmlEsc $script:Culture) + '">' + (XmlEsc $mc) + '</MultiLanguageText></Comment>' + "`r`n"
    }
    if ($sv -ne $null -and "$sv" -ne '') { $x += $indent + '  <StartValue>' + (XmlEsc (Format-Literal $sv $mt)) + '</StartValue>' + "`r`n" }
    $x += $indent + '</Member>'
    return $x
}

# FB/FC 接口成员。扁平成员保持【单行】形态（与原实现逐字节一致）；
# 结构成员只能多行。
# 返回值约定：第一行【不带】缩进（调用方 AppendLine('    ' + $mm) 会补上），
#             后续行带【绝对】缩进。
function New-IfaceMemberXml($mem, [string]$blockName, [string]$sec, [bool]$wantComment, [string]$indent) {
    $mn = Prop $mem 'name' $null
    if (-not $mn) { Err "块 '$blockName' 的接口里有成员缺 name"; return '' }
    if (-not (Test-NoInlineMembers $mem "块 '$blockName'" $mn)) { return '' }
    $mt = Get-MemberDatatype $mem $blockName $mn
    if (-not $mt) { return '' }   # 具体原因 Get-MemberDatatype 已经报过了，别重复报
    $cm = Prop $mem 'comment' $null
    $sv = $null
    if (HasProp $mem 'start') { $sv = Prop $mem 'start' $null }
    # 引用 UDT/数组时起始值未对账 → 忽略
    if ($sv -ne $null -and ($mt -match '^(Array\s*\[|")')) {
        Warn "块 '$blockName' 的成员 '$mn' 是 UDT/数组，start 起始值未对账，已忽略。"
        $sv = $null
    }
    # 扁平单行形态（与原实现逐字节一致）
    $mm = '<Member Name="' + (XmlEsc $mn) + '" Datatype="' + (XmlEsc $mt) + '" Accessibility="Public"'
    if ($sv -ne $null -and $sec -eq 'Static') { $mm += ' Remanence="NonRetain"' }
    $inner = ''
    if ($cm) { $inner += '<Comment><MultiLanguageText Lang="' + (XmlEsc $script:Culture) + '">' + (XmlEsc $cm) + '</MultiLanguageText></Comment>' }
    if ($sv -ne $null) { $inner += '<StartValue>' + (XmlEsc (Format-Literal $sv $mt)) + '</StartValue>' }
    if ($inner) { return ($mm + '>' + $inner + '</Member>') }
    return ($mm + ' />')
}

function Build-Interface($block, [string]$blockType, [bool]$isOB) {
    $sectionList = Get-Sections $block $blockType
    $secs = @{}
    foreach ($s in $sectionList) { $secs[$s] = New-Object System.Collections.ArrayList }

    if ($isOB) {
        [void]$secs['Input'].Add('<Member Name="Initial_Call" Datatype="Bool" Accessibility="Public" Informative="true" />')
        [void]$secs['Input'].Add('<Member Name="Remanence" Datatype="Bool" Accessibility="Public" Informative="true" />')
    }
    $iface = Prop $block 'interface' $null
    if ($iface) {
        foreach ($ip in $iface.PSObject.Properties) {
            $key = $ip.Name.ToLowerInvariant()
            if (-not $script:SecMap.ContainsKey($key)) { Warn "块 '$($block.name)' 的 interface 里有不认识的段 '$($ip.Name)'（应为 input/output/inOut/temp/constant/static/return）"; continue }
            $sec = $script:SecMap[$key]
            if (-not $secs.ContainsKey($sec)) { $secs[$sec] = New-Object System.Collections.ArrayList }
            foreach ($mem in @($ip.Value)) {
                # 接口成员的注释一直是写的（与改造前一致），所以 wantComment = $true
                $mm = New-IfaceMemberXml $mem $block.name $sec $true '    '
                if ($mm) { [void]$secs[$sec].Add($mm) }
            }
        }
    }

    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('<Interface><Sections xmlns="http://www.siemens.com/automation/Openness/SW/Interface/v5">')
    foreach ($s in $sectionList) {
        if (-not $secs.ContainsKey($s)) { continue }
        if ($secs[$s].Count -eq 0) {
            [void]$sb.AppendLine('  <Section Name="' + $s + '" />')
        } else {
            [void]$sb.AppendLine('  <Section Name="' + $s + '">')
            foreach ($mm in $secs[$s]) { [void]$sb.AppendLine('    ' + $mm) }
            [void]$sb.AppendLine('  </Section>')
        }
    }
    [void]$sb.Append('</Sections></Interface>')
    return $sb.ToString()
}

function Build-LadBlock($block) {
    $name = Prop $block 'name' $null
    $type = (Prop $block 'type' 'OB').ToUpperInvariant()
    $number = Prop $block 'number' 0
    $comment = Prop $block 'comment' ''
    $nets = @(Prop $block 'networks' @())

    # 网络
    $script:BlockInstances = @{}   # 每个块重新记背景 DB（铁律 11 是按块查的）
    $script:CurBlock = $name
    # 本块的接口成员（局部变量）—— 引用它们时要用 LocalVariable 作用域
    $script:CurBlockLocals = @{}
    $ifaceL = Prop $block 'interface' $null
    if ($ifaceL) {
        foreach ($ipL in $ifaceL.PSObject.Properties) {
            $keyL = $ipL.Name.ToLowerInvariant()
            if ($keyL -eq 'static' -or $keyL -eq 'temp' -or $keyL -eq 'input' -or $keyL -eq 'output' -or $keyL -eq 'inout' -or $keyL -eq 'constant' -or $keyL -eq 'return') {
                foreach ($memL in @($ipL.Value)) {
                    Register-LocalsRecursive $memL $script:CurBlockLocals
                }
            }
        }
    }
    $body = ''
    $cuId = 3
    $netNo = 0
    foreach ($net in $nets) {
        $netNo++
        $flg = Compile-Network $net $netNo
        $body += (Net-ToCompileUnit $flg (Prop $net 'title' ("程序段 $netNo")) (Prop $net 'comment' '') $cuId) + "`r`n"
        $cuId += 5
    }

    $nodeName = 'SW.Blocks.' + $type
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.AppendLine('<Document>')
    [void]$sb.AppendLine('  <Engineering version="' + (XmlEsc $script:EngVersion) + '" />')
    [void]$sb.AppendLine('  <' + $nodeName + ' ID="0">')
    [void]$sb.AppendLine('    <AttributeList>')
    [void]$sb.AppendLine('      <AutoNumber>true</AutoNumber>')
    [void]$sb.AppendLine('      <HeaderAuthor /><HeaderFamily /><HeaderName /><HeaderVersion>0.1</HeaderVersion>')
    [void]$sb.AppendLine('      ' + (Build-Interface $block $type ($type -eq 'OB')))
    [void]$sb.AppendLine('      <IsIECCheckEnabled>false</IsIECCheckEnabled>')
    [void]$sb.AppendLine('      <MemoryLayout>Optimized</MemoryLayout>')
    [void]$sb.AppendLine('      <Name>' + (XmlEsc $name) + '</Name>')
    [void]$sb.AppendLine('      <Namespace />')
    [void]$sb.AppendLine('      <Number>' + $number + '</Number>')
    [void]$sb.AppendLine('      <ProgrammingLanguage>LAD</ProgrammingLanguage>')
    if ($type -eq 'OB') {
        [void]$sb.AppendLine('      <SecondaryType>' + (XmlEsc (Prop $block 'secondaryType' 'ProgramCycle')) + '</SecondaryType>')
        [void]$sb.AppendLine('      <SetENOAutomatically>false</SetENOAutomatically>')
    }
    [void]$sb.AppendLine('    </AttributeList>')
    [void]$sb.AppendLine('    <ObjectList>')
    [void]$sb.AppendLine('      <MultilingualText ID="1" CompositionName="Comment"><ObjectList>')
    [void]$sb.AppendLine('        <MultilingualTextItem ID="2" CompositionName="Items"><AttributeList>')
    [void]$sb.AppendLine('          <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
    [void]$sb.AppendLine('          <Text>' + (XmlEsc $comment) + '</Text>')
    [void]$sb.AppendLine('        </AttributeList></MultilingualTextItem>')
    [void]$sb.AppendLine('      </ObjectList></MultilingualText>')
    if ($body) { [void]$sb.Append($body) }
    [void]$sb.AppendLine('    </ObjectList>')
    [void]$sb.Append('  </' + $nodeName + '>')
    [void]$sb.AppendLine()
    [void]$sb.Append('</Document>')
    return $sb.ToString()
}

function Build-GlobalDb($db) {
    $name = Prop $db 'name' $null
    $number = Prop $db 'number' 0
    $comment = Prop $db 'comment' ''
    $layout = Prop $db 'layout' 'Standard'
    $members = @(Prop $db 'members' @())
    $memberComments = [bool](Prop $script:GenCfg 'memberComments' $false)

    $mems = ''
    foreach ($m in $members) {
        $x = New-DbMemberXml $m $name $memberComments '    '
        if ($x) { $mems += $x + "`r`n" }
    }
    if ($mems.EndsWith("`r`n")) { $mems = $mems.Substring(0, $mems.Length - 2) }

    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.AppendLine('<Document>')
    [void]$sb.AppendLine('  <Engineering version="' + (XmlEsc $script:EngVersion) + '" />')
    [void]$sb.AppendLine('  <SW.Blocks.GlobalDB ID="0">')
    [void]$sb.AppendLine('    <AttributeList>')
    [void]$sb.AppendLine('      <AutoNumber>true</AutoNumber>')
    [void]$sb.AppendLine('      <DBAccessibleFromOPCUA>true</DBAccessibleFromOPCUA>')
    [void]$sb.AppendLine('      <HeaderAuthor /><HeaderFamily /><HeaderName /><HeaderVersion>0.1</HeaderVersion>')
    [void]$sb.AppendLine('      <Interface><Sections xmlns="http://www.siemens.com/automation/Openness/SW/Interface/v5">')
    [void]$sb.AppendLine('  <Section Name="Static">')
    [void]$sb.AppendLine($mems)
    [void]$sb.AppendLine('  </Section>')
    [void]$sb.AppendLine('</Sections></Interface>')
    [void]$sb.AppendLine('      <IsOnlyStoredInLoadMemory>false</IsOnlyStoredInLoadMemory>')
    [void]$sb.AppendLine('      <IsWriteProtectedInAS>false</IsWriteProtectedInAS>')
    [void]$sb.AppendLine('      <MemoryLayout>' + (XmlEsc $layout) + '</MemoryLayout>')
    [void]$sb.AppendLine('      <Name>' + (XmlEsc $name) + '</Name>')
    [void]$sb.AppendLine('      <Namespace />')
    [void]$sb.AppendLine('      <Number>' + $number + '</Number>')
    [void]$sb.AppendLine('      <ProgrammingLanguage>DB</ProgrammingLanguage>')
    [void]$sb.AppendLine('    </AttributeList>')
    [void]$sb.AppendLine('    <ObjectList>')
    [void]$sb.AppendLine('      <MultilingualText ID="1" CompositionName="Comment"><ObjectList>')
    [void]$sb.AppendLine('        <MultilingualTextItem ID="2" CompositionName="Items"><AttributeList>')
    [void]$sb.AppendLine('          <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
    [void]$sb.AppendLine('          <Text>' + (XmlEsc $comment) + '</Text>')
    [void]$sb.AppendLine('        </AttributeList></MultilingualTextItem>')
    [void]$sb.AppendLine('      </ObjectList></MultilingualText>')
    [void]$sb.AppendLine('      <MultilingualText ID="3" CompositionName="Title"><ObjectList>')
    [void]$sb.AppendLine('        <MultilingualTextItem ID="4" CompositionName="Items"><AttributeList>')
    [void]$sb.AppendLine('          <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
    [void]$sb.AppendLine('          <Text />')
    [void]$sb.AppendLine('        </AttributeList></MultilingualTextItem>')
    [void]$sb.AppendLine('      </ObjectList></MultilingualText>')
    [void]$sb.AppendLine('    </ObjectList>')
    [void]$sb.AppendLine('  </SW.Blocks.GlobalDB>')
    [void]$sb.Append('</Document>')
    return $sb.ToString()
}

function Build-TagTable($tags) {
    $tableName = Prop $tags 'tableName' (Prop (Prop $script:Profile 'symbols' $null) 'defaultTableName' '默认变量表')
    $items = @(Prop $tags 'items' @())
    $sb = New-Object Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.AppendLine('<Document>')
    [void]$sb.AppendLine('  <Engineering version="' + (XmlEsc $script:EngVersion) + '" />')
    [void]$sb.AppendLine('  <SW.Tags.PlcTagTable ID="0">')
    [void]$sb.AppendLine('    <AttributeList>')
    [void]$sb.AppendLine('      <Name>' + (XmlEsc $tableName) + '</Name>')
    [void]$sb.AppendLine('    </AttributeList>')
    [void]$sb.AppendLine('    <ObjectList>')
    $id = 1
    foreach ($t in $items) {
        $tn = Prop $t 'name' $null
        $tt = Prop $t 'type' $null
        $ta = Prop $t 'address' $null
        $tc = Prop $t 'comment' ''
        if (-not $tn -or -not $tt) { Err "变量表 '$tableName' 有 tag 缺 name 或 type"; continue }
        if (-not $ta) { Err "变量表 tag '$tn' 缺 address（例如 %I0.0 / %M10.0 / %DB1.DBX0.0）"; continue }
        $idHex = $id.ToString('X')
        $idHex1 = ($id + 1).ToString('X')
        $idHex2 = ($id + 2).ToString('X')
        [void]$sb.AppendLine('      <SW.Tags.PlcTag ID="' + $idHex + '" CompositionName="Tags">')
        [void]$sb.AppendLine('        <AttributeList>')
        [void]$sb.AppendLine('          <DataTypeName>' + (XmlEsc $tt) + '</DataTypeName>')
        [void]$sb.AppendLine('          <ExternalAccessible>true</ExternalAccessible>')
        [void]$sb.AppendLine('          <ExternalVisible>true</ExternalVisible>')
        [void]$sb.AppendLine('          <ExternalWritable>true</ExternalWritable>')
        [void]$sb.AppendLine('          <LogicalAddress>' + (XmlEsc $ta) + '</LogicalAddress>')
        [void]$sb.AppendLine('          <Name>' + (XmlEsc $tn) + '</Name>')
        [void]$sb.AppendLine('        </AttributeList>')
        [void]$sb.AppendLine('        <ObjectList>')
        [void]$sb.AppendLine('          <MultilingualText ID="' + $idHex1 + '" CompositionName="Comment">')
        [void]$sb.AppendLine('            <ObjectList>')
        [void]$sb.AppendLine('              <MultilingualTextItem ID="' + $idHex2 + '" CompositionName="Items">')
        [void]$sb.AppendLine('                <AttributeList>')
        [void]$sb.AppendLine('                  <Culture>' + (XmlEsc $script:Culture) + '</Culture>')
        if ($tc) { [void]$sb.AppendLine('                  <Text>' + (XmlEsc $tc) + '</Text>') }
        else { [void]$sb.AppendLine('                  <Text />') }
        [void]$sb.AppendLine('                </AttributeList>')
        [void]$sb.AppendLine('              </MultilingualTextItem>')
        [void]$sb.AppendLine('            </ObjectList>')
        [void]$sb.AppendLine('          </MultilingualText>')
        [void]$sb.AppendLine('        </ObjectList>')
        [void]$sb.AppendLine('      </SW.Tags.PlcTag>')
        $id += 3
    }
    [void]$sb.AppendLine('    </ObjectList>')
    [void]$sb.AppendLine('  </SW.Tags.PlcTagTable>')
    [void]$sb.Append('</Document>')
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# 自检（结构层，等价于旧 lad_check.ps1 的 9 项）
# ---------------------------------------------------------------------------
function Check-XmlFile([string]$path, [string]$label) {
    $ok = $true
    try {
        $doc = New-Object System.Xml.XmlDocument
        $doc.Load($path)
    } catch {
        Err "[$label] XML 解析失败：$($_.Exception.Message)"
        return $false
    }
    $txt = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)

    $ids = [regex]::Matches($txt, '(?<=[^A-Za-z])ID="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
    $dup = $ids | Group-Object | Where-Object { $_.Count -gt 1 }
    if ($dup) { Err ("[$label] ID 重复：" + (($dup | ForEach-Object { $_.Name }) -join ',')); $ok = $false }

    if ($txt -match '<Component Name=""\s*/>') { Err "[$label] 有空 <Component Name=`"`"> （多半是符号名拼错或 IR 里漏了值）"; $ok = $false }
    if ($txt -match 'System\.Collections') { Err "[$label] XML 里混进了 System.Collections（变量名撞车，把哈希表当字符串了）"; $ok = $false }

    $n = 0
    foreach ($cu in $doc.SelectNodes('//*[local-name()="SW.Blocks.CompileUnit"]')) {
        $n++
        $titleNode = $cu.SelectSingleNode('.//*[local-name()="MultilingualText" and @CompositionName="Title"]//*[local-name()="Text"]')
        $ti = '?'
        if ($titleNode) { $ti = $titleNode.InnerText }

        # 这一段如果压根没编译出部件，说明它上面已经报过编译错误了 ——
        # 不要再叠一堆"电源轨 0 根/没有部件"的噪声，真正的错因在前面。
        $partsNodeChk = $cu.SelectSingleNode('.//*[local-name()="Parts"]')
        $hasAnyPart = $false
        if ($partsNodeChk) {
            foreach ($pn in $partsNodeChk.ChildNodes) { if ($pn.NodeType -eq 'Element') { $hasAnyPart = $true; break } }
        }
        if (-not $hasAnyPart) { continue }

        $rails = $cu.SelectNodes('.//*[local-name()="Powerrail"]').Count
        if ($rails -ne 1) { Err "[$label] 段 $n「$ti」：电源轨有 $rails 根（必须恰好 1 根，铁律 3）"; $ok = $false }

        $decl = @{}; $di = 0; $defs = @()
        $partsNode = $cu.SelectSingleNode('.//*[local-name()="Parts"]')
        foreach ($pn in $partsNode.ChildNodes) {
            if ($pn.NodeType -ne 'Element') { continue }
            if ($pn.HasAttribute('UId')) {
                $u = [int]$pn.GetAttribute('UId')
                if ($decl.ContainsKey($u)) { Err "[$label] 段 $n「$ti」：部件 UId $u 重复"; $ok = $false }
                $decl[$u] = $di; $di++
                $defs += $u
                if ($pn.GetAttribute('UId') -notmatch '^\d+$') { Err "[$label] 段 $n「$ti」：UId 不是十进制整数（铁律 1）"; $ok = $false }
            }
        }
        if ($di -eq 0) { Err "[$label] 段 $n「$ti」：一个部件都没有"; $ok = $false }

        $used = @{}
        foreach ($rn in $cu.SelectNodes('.//*[local-name()="Wires"]//*[@UId]')) {
            if ($rn.LocalName -eq 'NameCon' -or $rn.LocalName -eq 'IdentCon') { $used[[int]$rn.GetAttribute('UId')] = $true }
        }
        $miss = @($defs | Where-Object { -not $used.ContainsKey($_) })
        if ($miss.Count -gt 0) {
            Err "[$label] 段 $n「$ti」：有 $($miss.Count) 个部件没被任何连线引用（UId: $($miss -join ',')) —— 多半是漏写线；改动 IR 后请重跑生成"
            $ok = $false
        }
        foreach ($rn in $cu.SelectNodes('.//*[local-name()="Wires"]//*[@UId]')) {
            $u = [int]$rn.GetAttribute('UId')
            if (($rn.LocalName -eq 'NameCon' -or $rn.LocalName -eq 'IdentCon') -and -not $decl.ContainsKey($u)) {
                Err "[$label] 段 $n「$ti」：连线引用了没声明的 UId $u"; $ok = $false
            }
        }
        foreach ($wn in $cu.SelectNodes('.//*[local-name()="Wire"]')) {
            $wk = @($wn.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })
            if ($wk.Count -lt 3) { continue }
            if (@($wk | Where-Object { $_.LocalName -ne 'NameCon' }).Count -gt 0) { continue }
            $prev = -1; $bad = $false; $seq = @()
            foreach ($rn in $wk) {
                $u = [int]$rn.GetAttribute('UId')
                $seq += "$u@$($decl[$u])"
                if ($decl[$u] -lt $prev) { $bad = $true }
                $prev = $decl[$u]
            }
            if ($bad) {
                Err "[$label] 段 $n「$ti」：一根线里的引用顺序跟 <Parts> 声明顺序不一致（铁律 6）→ $($seq -join ' -> ')"
                $ok = $false
            }
        }
    }
    Say ("  [$label] 段数=$n  结构自检=" + $(if ($ok) { 'OK' } else { '有问题' }))
    return $ok
}

# ===========================================================================
#  需求确认门禁 —— 需求没问清楚，一律不许生成
# ===========================================================================
#  为什么写在【引擎】里而不是某份文档里：
#    "先问用户"写在文档里只是建议，换个 AI 就不读了；写在这里，谁走 build.ps1 都绕不过去。
#
#  program.json 顶层必须带一张【需求确认】表（就是用户在 参考\开工前问答.md 里答的那几条）：
#    PLC型号 / 固件 / 博图版本 / 输出类型 / 复杂档位 / 段预算 / IO分配
#
#  它顺带把"复杂度"变成可判定的：实际段数 > 段预算 → 警告；> 1.5 倍 → 直接报错。
function Test-RequirementCard($prog) {
    $problems = New-Object System.Collections.ArrayList
    $card = Prop $prog '需求确认' $null

    if ($null -eq $card) {
        $msg = @(
            'program.json 里没有【需求确认】—— 必须先把需求问清楚、把答案写进去，引擎才肯生成。',
            '怎么问：看 参考\开工前问答.md（A 设备 / B 接口 / C 动作 / D 风格复杂度）。',
            '最少要有这些字段（结构照抄，值换成用户的回答）：',
            '  "需求确认": {',
            '    "PLC型号": "S7-1200 1214C DC/DC/DC",   "固件": "V4.4",   "博图版本": "V18",',
            '    "输出类型": "晶体管",                   "复杂档位": "①最简", "段预算": 14,',
            '    "IO分配": [ { "接口": "启动SB1", "地址": "%I0.0", "接法": "常开" } ]',
            '  }'
        ) -join "`n"
        return @($msg)
    }

    # ---- 必填项 ----
    foreach ($k in @('PLC型号', '固件', '博图版本', '输出类型', '复杂档位')) {
        $v = Prop $card $k $null
        if (-not $v) { [void]$problems.Add("需求确认 缺『$k』（这条必须问用户，不许留空）") }
    }
    $outType = [string](Prop $card '输出类型' '')
    if ($outType -and ($outType -notmatch '继电|晶体')) {
        [void]$problems.Add("需求确认.输出类型 只能写『继电器』或『晶体管』，收到 '$outType'")
    }
    $tier = [string](Prop $card '复杂档位' '')
    if ($tier -and ($tier -notmatch '最简|推荐|教材|^[①②③]')) {
        [void]$problems.Add("需求确认.复杂档位 只能写『①最简』/『②推荐』/『③教材式』，收到 '$tier'")
    }

    # ---- IO 分配表（"接口对哪个接口"）----
    $io = @(Prop $card 'IO分配' @())
    if ($io.Count -eq 0) {
        [void]$problems.Add('需求确认.IO分配 是空的 —— 至少要把输入/输出点列出来（这张表就是"对象接口 → PLC 地址"）')
    }
    $declared = @{}
    foreach ($it in $io) {
        $iface = [string](Prop $it '接口' '')
        $addr = [string](Prop $it '地址' '')
        if (-not $iface) { [void]$problems.Add('IO分配 有一项缺『接口』（对象上的端子/器件名）'); continue }
        if (-not $addr) { [void]$problems.Add("IO分配 里『$iface』缺『地址』"); continue }
        if ($addr -notmatch '^%[IQM]') { [void]$problems.Add("IO分配 里『$iface』的地址 '$addr' 不像是 PLC 地址（应为 %I0.0 / %Q0.0 这种）") }
        $declared[$addr.ToUpper()] = $iface
    }

    # ---- 交叉校验：变量表里的 %I / %Q 必须都在 IO 分配表里 ----
    #      这一条是"接口对哪个地址"的机器检查：漏了就是没跟用户确认过。
    $tags = Prop $prog 'tags' $null
    if ($tags) {
        foreach ($t in @(Prop $tags 'items' @())) {
            $nm = [string](Prop $t 'name' '')
            $ad = [string](Prop $t 'address' '')
            if ($ad -notmatch '^%[IQ]') { continue }
            if (-not $declared.ContainsKey($ad.ToUpper())) {
                [void]$problems.Add("变量 '$nm' 的地址 $ad 不在【需求确认.IO分配】里 —— 这个点的接法没跟用户确认过")
            }
        }
    }

    # ---- 复杂度：实际段数 vs 用户选的段预算 ----
    $budget = Prop $card '段预算' $null
    $nets = 0
    foreach ($b in @(Prop $prog 'blocks' @())) { $nets += @(Prop $b 'networks' @()).Count }
    if ($null -ne $budget -and (Is-Number $budget) -and [int]$budget -gt 0) {
        $b = [int]$budget
        if ($nets -gt [math]::Ceiling($b * 1.5)) {
            [void]$problems.Add("实际 $nets 段，远超需求确认里的 段预算 $b 段（>1.5 倍）。要么按 §9.2 收掉，要么先跟用户改预算。")
        } elseif ($nets -gt $b) {
            Warn "实际 $nets 段，超过需求确认里的 段预算 $b 段 —— 多出来的段，能不能逐段说清『在等什么 / 对应哪个输出点』？（§9.2 S1）"
        }
    } else {
        [void]$problems.Add('需求确认 缺『段预算』（正整数）—— 这是防"写太大"的那道闸，必须填')
    }

    return $problems
}

# ===========================================================================
#  主流程
# ===========================================================================
try {
    $prog = Read-JsonFile $In

    # ---- 需求确认门禁：不通过就直接停，连一个 XML 都不生成 ----
    $rcProblems = @(Test-RequirementCard $prog)
    if ($rcProblems.Count -gt 0) {
        Write-Output ''
        Write-Output ('=== 拒绝生成：需求确认不完整（' + $rcProblems.Count + ' 项）===')
        foreach ($m in $rcProblems) { Write-Output ('  X ' + ($m -replace "`n", "`n    ")) }
        Write-Output ''
        Write-Output 'FAIL —— 先把 参考\开工前问答.md 的问题问完、答案写进 program.json 的【需求确认】，再生成。'
        exit 1
    }
    $progDir = Split-Path -Parent (Resolve-Path -LiteralPath $In).Path
    if (-not $OutDir) {
        # 文件名是通用的 program.json 时，用【它所在目录名】当输出目录名，
        # 否则两个不同项目都叫 program.json 会互相覆盖。
        $bname = [IO.Path]::GetFileNameWithoutExtension($In)
        if ($bname -ieq 'program') {
            $parent = Split-Path -Leaf (Split-Path -Parent (Resolve-Path -LiteralPath $In).Path)
            if ($parent) { $bname = $parent }
        }
        $OutDir = Join-Path $script:PkgRoot ('生成输出\' + $bname)
    }

    # ---- UDT（PLC 数据类型）：必须在其它任何东西之前登记 ----
    #  因为 Format-UdtRef 要靠 $script:DataTypes 才知道"这个名字是自定义类型、要加引号"。
    foreach ($dt in @(Prop $prog 'dataTypes' @())) {
        $dtn = Prop $dt 'name' $null
        if (-not $dtn) { Err '有 UDT（dataTypes）缺 name'; continue }
        if ($script:DataTypes.ContainsKey($dtn)) { Err "UDT 名字 '$dtn' 重复了"; continue }
        $script:DataTypes[$dtn] = $dt
    }

    # ---- 符号类型表 ----
    $tags = Prop $prog 'tags' $null
    if ($tags) {
        foreach ($t in @(Prop $tags 'items' @())) {
            $n = Prop $t 'name' $null; $ty = Prop $t 'type' $null
            Add-SymbolType $n $ty
        }
    }
    foreach ($db in @(Prop $prog 'dataBlocks' @())) {
        $dbn = Prop $db 'name' $null
        Register-MemberTypes $dbn @(Prop $db 'members' @()) ("数据块 '$dbn'")
    }
    foreach ($b in @(Prop $prog 'blocks' @())) {
        $bn = Prop $b 'name' $null
        $iface = Prop $b 'interface' $null
        if ($iface) {
            foreach ($ip in $iface.PSObject.Properties) {
                Register-MemberTypes $bn @($ip.Value) ("块 '$bn'")
            }
        }
        # 登记成本项目"可调用的块"，这样网络里 { "box": "FB_xxx" } 就能解析到
        $bt = (Prop $b 'type' 'OB').ToUpperInvariant()
        if (($bt -eq 'FB' -or $bt -eq 'FC') -and $bn) { $script:UserBlocks[$bn] = $b }
    }

    $files = New-Object System.Collections.ArrayList

    # ---- UDT（PLC 数据类型）----
    # 生成的 SW.Types.PlcStruct 形态已【真机 V18 验证】：导入后 TIA 报
    #   "The data type was successfully updated. | Path=UDT_xxx (UDT)"，且引用它的 DB/OB 编译通过。
    foreach ($dt in @(Prop $prog 'dataTypes' @())) {
        $dtn = Prop $dt 'name' $null
        if (-not $dtn) { continue }
        $xml = Build-DataType $dt
        # 文件名 = UDT 名（与块/DB 一致；别再额外加 UDT_ 前缀，否则会变成 UDT_UDT_xxx）
        $f = Join-Path $OutDir ($dtn + '.xml')
        Write-Utf8 $f $xml ([bool](Prop $script:GenCfg 'writeBom' $false))
        [void]$files.Add(@{ path = $f; label = $dtn; kind = 'UDT' })
        Say ("生成 $dtn.xml  (UDT, $(@(Prop $dt 'members' @()).Count) 个成员)")
    }


    # ---- 块 ----
    foreach ($b in @(Prop $prog 'blocks' @())) {
        $type = (Prop $b 'type' 'OB').ToUpperInvariant()
        $name = Prop $b 'name' $null
        if (-not $name) { Err '有块缺 name'; continue }
        if ($type -eq 'OB' -or $type -eq 'FB' -or $type -eq 'FC') {
            $xml = Build-LadBlock $b
        } elseif ($type -eq 'DB' -or $type -eq 'GLOBALDB') {
            $xml = Build-GlobalDb $b
        } else {
            Err "块 '$name' 的类型 '$type' 不支持（只支持 OB/FB/FC/DB）"; continue
        }
        $f = Join-Path $OutDir ($name + '.xml')
        Write-Utf8 $f $xml ([bool](Prop $script:GenCfg 'writeBom' $false))
        [void]$files.Add(@{ path = $f; label = $name; kind = $type })
        $nn = @(Prop $b 'networks' @()).Count
        Say ("生成 $name.xml  ($type, $nn 个程序段)")
    }

    # ---- 数据块 ----
    foreach ($db in @(Prop $prog 'dataBlocks' @())) {
        $name = Prop $db 'name' $null
        if (-not $name) { Err '有数据块缺 name'; continue }
        $xml = Build-GlobalDb $db
        $f = Join-Path $OutDir ($name + '.xml')
        Write-Utf8 $f $xml ([bool](Prop $script:GenCfg 'writeBom' $false))
        [void]$files.Add(@{ path = $f; label = $name; kind = 'DB' })
        Say ("生成 $name.xml  (全局DB, $(@(Prop $db 'members' @()).Count) 个成员)")
    }

    # ---- 变量表 ----
    if ($tags) {
        $xml = Build-TagTable $tags
        $tname = Prop $tags 'tableName' '默认变量表'
        $f = Join-Path $OutDir ('tags_' + $tname + '.xml')
        Write-Utf8 $f $xml ([bool](Prop $script:GenCfg 'writeBom' $false))
        [void]$files.Add(@{ path = $f; label = ('tags_' + $tname); kind = 'TAGS' })
        Say ("生成 tags_$tname.xml  ($(@(Prop $tags 'items' @()).Count) 个变量)")
    }

    # ---- 用途清单（给 deploy.ps1 用）----
    $manifest = @{
        source     = (Resolve-Path -LiteralPath $In).Path
        outputDir  = $OutDir
        profile    = $ProfilePath
        generated  = @($files | ForEach-Object { @{ file = $_.path; name = $_.label; kind = $_.kind } })
        instanceDbs = @()
    }
    $instList = New-Object System.Collections.ArrayList
    foreach ($b in @(Prop $prog 'blocks' @())) {
        foreach ($net in @(Prop $b 'networks' @())) {
            foreach ($rung in @(Prop $net 'rungs' @())) {
                foreach ($nd in @(Prop $rung 'series' @())) {
                    $bin = Prop $nd 'box' $null
                    $inst = Prop $nd 'instance' $null
                    if ($bin -and $inst) {
                        # ⚠ 背景 DB 的【类型名】不一定等于 IR 里的 box 名！
                        #   IEC 定时器的数据类型是 TON_TIME / TOF_TIME / TP_TIME / TONR_TIME，
                        #   【不是】TON。真机 2026-10-09 实测：拿 'TON' 去建背景 DB + 导带 TON 的块，
                        #   TIA 报「当前使用的 CPU 或库版本不支持块"TON"」；而且必须先让工程
                        #   【已经引入 IEC 定时器库】才行（前人的 SCL 引导块 `引导_定时器.scl` 就是
                        #   靠声明一个 TON_TIME 变量把库引进项目的，注释写着"这个块只是为了让博图
                        #   把 IEC 定时器指令库引入项目"）。
                        #   所以库里可以写 instanceType 覆盖，默认还是用 box 名。
                        $itype = $bin
                        $auto = $false
                        $libE = Get-Instr $bin
                        if ($libE) {
                            $it = Prop $libE 'instanceType' $null
                            if ($it) { $itype = [string]$it }
                            # systemInstance：背景 DB 是【博图自动生成的系统块】→ deploy【不建它】。
                            #   定时器就是靠这个把 IEC 定时器库引进工程；否则导含 TON 的块时
                            #   TIA 报「当前使用的 CPU 或库版本不支持块"TON"」。
                            #   ⚠ CreateInstanceDB 的【类型名】要用 TIA 库里的 FB 名（TON），
                            #     不能用数据类型名 TON_TIME —— 实测那样会报 Block 'TON_TIME' does not exist。
                            #   MC_* 不设这个标记：它们的 FB 类型来自项目里的块，必须导块之后再建。
                            $auto = [bool](Prop $libE 'systemInstance' $false)
                        }
                        [void]$instList.Add(@{ name = $inst; type = $itype; autoInstance = $auto })
                    }
                }
            }
        }
    }
    $manifest.instanceDbs = @($instList)
    $mf = Join-Path $OutDir '_manifest.json'
    Write-Utf8 $mf ($manifest | ConvertTo-Json -Depth 6) $false
    [void]$files.Add(@{ path = $mf; label = '_manifest'; kind = 'MANIFEST' })

    # ---- 自检 ----
    Say ''
    Say '--- 自检 ---'
    $allOk = $true
    foreach ($f in $files) {
        if ($f.kind -eq 'MANIFEST') {
            if (Test-Path -LiteralPath $f.path) { Say ("  [$($f.label)] OK") } else { Err "[$($f.label)] 没生成"; $allOk = $false }
            continue
        }
        if ($f.kind -eq 'TAGS' -or $f.kind -eq 'UDT') {
            # UDT 不是 LAD 块，没有 CompileUnit/FlgNet，只做 XML 合法性检查
            try { $d = New-Object System.Xml.XmlDocument; $d.Load($f.path); Say ("  [$($f.label)] XML OK") }
            catch { Err "[$($f.label)] XML 解析失败：$($_.Exception.Message)"; $allOk = $false }
            continue
        }
        $r = Check-XmlFile $f.path $f.label
        if (-not $r) { $allOk = $false }
    }

} catch {
    Err ('生成过程抛异常：' + $_.Exception.Message)
    Err ('  位置：' + $_.InvocationInfo.PositionMessage)
    $allOk = $false
}

# ===========================================================================
#  输出
# ===========================================================================
if (-not $Quiet) { foreach ($l in $script:Log) { Write-Output $l } }
if ($script:Warnings.Count -gt 0) {
    Write-Output ''
    Write-Output ('--- 警告 (' + $script:Warnings.Count + ') ---')
    foreach ($w in $script:Warnings) { Write-Output ('  ! ' + $w) }
}
if ($script:Problems.Count -gt 0) {
    Write-Output ''
    Write-Output ('--- 错误 (' + $script:Problems.Count + ') ---')
    foreach ($p in $script:Problems) { Write-Output ('  X ' + $p) }
    Write-Output ''
    Write-Output 'FAIL —— 有错误，不要拿去导入博图。'
    exit 1
}
Write-Output ''
Write-Output ('输出目录：' + $OutDir)
Write-Output 'DONE —— 生成完毕，结构自检全部通过。'
exit 0
