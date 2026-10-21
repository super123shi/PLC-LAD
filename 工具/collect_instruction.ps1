# =============================================================================
#  collect_instruction.ps1 —— 指令采集器：让工具包"学会"任意博图指令
#
#  这是"所有博图指令都能用"这条目标的【正解】：
#  不去猜 Part 名和引脚（猜错就是当年那 13 轮 LAD 报错的根源），而是
#  让 TIA 自己告诉你 —— 在博图里把指令拖一次、导出块，脚本把规范写法抽出来。
#
#  指令库分三层（引擎按这个优先级取用）：
#    instructions_collected.json  ← ⭐ 本脚本 -Merge 的产物（实测）    优先级最高
#    instructions.json            ← 人工整理 / 已实测 —— 本脚本【只读，绝不改】
#    instructions_manual.json     ← 从西门子手册推导（标注"手册"，未实测）【只读】
#
#  三种用法（都不需要联网、不依赖任何第三方资料）：
#
#   ① 从【块 XML】采集 + 安全合并（最可靠，离线可用）
#      在博图里：把要用的指令拖进一段程序（引脚红着没关系）→ 导出该块为 XML
#      然后：
#        powershell.exe ... -File collect_instruction.ps1 -In 导出的块.xml -Merge
#      脚本把每个 <Part> 的 名字 / Version / TemplateValue / 引脚 抽出来，
#      打印采集报告，再把条目【安全合并】进 引擎\lib\instructions_collected.json。
#
#   ② 批量： -In <目录>   扫描目录下所有 *.xml（含 参考\种子实例DB\ 里那 12 个）
#
#   ③ 对账： -Verify      把采集到的写法跟现有指令库逐条对比，报告差异（【只打印，不写库】）
#
#  ⭐ -Merge 的语义 = 【并集合并】，不是覆盖。为什么不能覆盖：
#     一次使用只暴露"接了线的脚" + "OpenCon 空置脚"，而且空置脚判不出方向，
#     直接覆盖会把必需脚弄丢。所以：
#       · 永远不删除已有引脚；原有引脚顺序保持，新引脚追加在后面
#       · 引脚方向用采集到的（pinsIn→in，pinsOut→out）；采集不到的脚保留原有声明
#       · 数据类型：原条目有就用原来的，没有就写 Any
#       · 原有标 req 的保持 req；新出现的输入脚默认标 req（宁可多接一根线，
#         也不要让 TIA 报"引脚没接"）；观察到是 OpenCon 的脚标 opt；输出脚不标
#       · chain 原条目有就保留，没有才按 Execute/REQ/IN 规则生成
#       · tv 原条目有就保留，新推的只在有把握时补（拿不准就不写）
#       · 写之前先把目标文件备份成 <目标文件>.bak
#       · 幂等：同样的输入跑两次，产物逐字节相同
#       · 【只写 instructions_collected.json，绝不动 instructions.json】
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File collect_instruction.ps1 -In <文件|目录> [-Merge] [-Verify] [-Quiet]
#
#  退出码：0 = 成功；1 = 有问题
#
#  ⚠ 本文件必须存成 UTF-8 with BOM，且必须用 powershell.exe（PS 5.1）跑。
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$In,
    [switch]$Merge,
    [switch]$Verify,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ToolDir
$LibDir  = Join-Path $PkgRoot '引擎\lib'
$LibPath          = Join-Path $LibDir 'instructions.json'            # 人工层：只读
$LibPathManual    = Join-Path $LibDir 'instructions_manual.json'     # 手册层：只读
$LibPathCollected = Join-Path $LibDir 'instructions_collected.json'  # 采集层：-Merge 的写入目标

# ===========================================================================
# 一、小工具：JSON 读 / 写（PS 5.1 兼容；UTF-8 无 BOM、2 空格缩进、中文不转义）
#     不用 ConvertTo-Json 的原因：PS 5.1 那个实现会把 "<>&" 之类转义成 \uXXXX、
#     缩进也不是 2 空格。自己拼最可控，而且能保证"幂等"（键顺序完全由我们定）。
# ===========================================================================

function Read-JsonOrNull([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $raw = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        if (-not $raw.Trim()) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        Write-Warning ('读不了这个 JSON，已当作不存在处理：' + $path + ' —— ' + $_.Exception.Message)
        return $null
    }
}

# 把一个 JSON 字符串变成 JSON 字面量（只转义必须转义的：引号、反斜杠、控制字符）
function ConvertTo-JsonStr([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    for ($i = 0; $i -lt $s.Length; $i++) {
        $code = [int]$s[$i]
        if ($code -eq 34) { [void]$sb.Append('\"') }
        elseif ($code -eq 92) { [void]$sb.Append('\\') }
        elseif ($code -eq 8) { [void]$sb.Append('\b') }
        elseif ($code -eq 12) { [void]$sb.Append('\f') }
        elseif ($code -eq 10) { [void]$sb.Append('\n') }
        elseif ($code -eq 13) { [void]$sb.Append('\r') }
        elseif ($code -eq 9) { [void]$sb.Append('\t') }
        elseif ($code -lt 32) { [void]$sb.Append('\u' + $code.ToString('x4')) }
        else { [void]$sb.Append($s[$i]) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-JsonText($Value, [int]$Depth) {
    $ind  = ('  ' * $Depth)
    $ind2 = ('  ' * ($Depth + 1))

    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [string]) { return (ConvertTo-JsonStr $Value) }

    if ($Value -is [System.Collections.IDictionary]) {
        $keys = @($Value.Keys)
        if ($keys.Count -eq 0) { return '{}' }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('{')
        $first = $true
        foreach ($k in $keys) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append("`r`n")
            [void]$sb.Append($ind2)
            [void]$sb.Append((ConvertTo-JsonStr ([string]$k)))
            [void]$sb.Append(': ')
            [void]$sb.Append((ConvertTo-JsonText $Value[$k] ($Depth + 1)))
        }
        [void]$sb.Append("`r`n")
        [void]$sb.Append($ind)
        [void]$sb.Append('}')
        return $sb.ToString()
    }

    if ($Value -is [System.Collections.IEnumerable]) {
        $items = @($Value)
        if ($items.Count -eq 0) { return '[]' }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('[')
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($i -gt 0) { [void]$sb.Append(',') }
            [void]$sb.Append("`r`n")
            [void]$sb.Append($ind2)
            [void]$sb.Append((ConvertTo-JsonText $items[$i] ($Depth + 1)))
        }
        [void]$sb.Append("`r`n")
        [void]$sb.Append($ind)
        [void]$sb.Append(']')
        return $sb.ToString()
    }

    return ([string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $Value))
}

# ConvertFrom-Json 出来的 PSCustomObject → 有序字典（保证键顺序 = 原文件顺序，幂等靠它）
function ConvertTo-OrderedValue($v) {
    if ($null -eq $v) { return $null }
    if ($v -is [System.Collections.IDictionary]) {
        $o = [ordered]@{}
        foreach ($k in @($v.Keys)) { $o[[string]$k] = (ConvertTo-OrderedValue $v[$k]) }
        return $o
    }
    if ($v -is [System.Management.Automation.PSCustomObject]) {
        $o = [ordered]@{}
        foreach ($p in $v.PSObject.Properties) { $o[$p.Name] = (ConvertTo-OrderedValue $p.Value) }
        return $o
    }
    if ($v -is [string]) { return $v }
    if ($v -is [System.Collections.IEnumerable]) {
        $l = New-Object System.Collections.ArrayList
        foreach ($i in $v) { [void]$l.Add((ConvertTo-OrderedValue $i)) }
        return , $l
    }
    return $v
}

# 大小写敏感的引脚名集合（TIA 的引脚名大小写敏感，比如 RTM 同时有 en 和 EN）
function New-PinSetOrdinal {
    return (New-Object 'System.Collections.Generic.Dictionary[string,bool]' ([System.StringComparer]::Ordinal))
}

# 路径显示：工具包内的写成相对路径（产物可读、可提交），外面的写绝对路径
function Get-ShortPath([string]$p) {
    $root = $PkgRoot.TrimEnd('\')
    if ($p.Length -gt $root.Length) {
        $head = $p.Substring(0, $root.Length + 1)
        if ($head.Equals($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $p.Substring($root.Length + 1)
        }
    }
    return $p
}

# ===========================================================================
# 二、三层指令库的查找（优先级：采集层 > 人工层 > 手册层）
# ===========================================================================

function Initialize-Layers {
    $script:Layers = New-Object System.Collections.ArrayList
    $defs = @(
        @{ name = 'instructions_collected.json'; file = $LibPathCollected },
        @{ name = 'instructions.json';           file = $LibPath },
        @{ name = 'instructions_manual.json';    file = $LibPathManual }
    )
    foreach ($d in $defs) {
        $d.data = Read-JsonOrNull $d.file
        [void]$script:Layers.Add($d)
    }
}

# 返回 @{ value = 条目; layer = 层文件名; key = 库里用的键名 } 或 $null
function Get-InstructionEntry([string]$name) {
    foreach ($L in $script:Layers) {
        if (-not $L.data) { continue }
        $ins = $L.data.instructions
        if (-not $ins) { continue }
        $p = $ins.PSObject.Properties[$name]
        if ($p) { return @{ value = $p.Value; layer = $L.name; key = $p.Name } }
    }
    return $null
}

# 这条指令在【人工层 / 手册层】里有没有？（刻意跳过采集层自己）
# 用途：判断"新增"还是"更新"。若把采集层也算成已有，第二次跑就会把
#       verify="实测(引脚可能不全)" 改成 "实测"、删掉缺脚提示，文件内容变了 → 幂等破功。
function Test-KnownInHumanLayer([string]$name) {
    foreach ($L in $script:Layers) {
        if ($L.name -ceq 'instructions_collected.json') { continue }
        if (-not $L.data) { continue }
        $ins = $L.data.instructions
        if (-not $ins) { continue }
        if ($ins.PSObject.Properties[$name]) { return $true }
    }
    return $false
}

# 跟引擎 ladc.ps1 的 Get-Instr 一样处理 sameAs 继承（照抄语义，保证预览与生成一致）
function Resolve-LibEntryValue($entry) {
    $cur = $entry
    $depth = 0
    while ($cur -and $depth -lt 8) {
        $same = $null
        $sp = $cur.PSObject.Properties['sameAs']
        if ($sp) { $same = $sp.Value }
        if (-not $same) { break }
        $baseLookup = Get-InstructionEntry ([string]$same)
        if (-not $baseLookup) { break }
        $merged = [ordered]@{}
        foreach ($p in $baseLookup.value.PSObject.Properties) { $merged[$p.Name] = $p.Value }
        foreach ($p in $cur.PSObject.Properties) {
            if ($p.Name -ceq 'sameAs') { continue }
            $merged[$p.Name] = $p.Value
        }
        $cur = [pscustomobject]$merged
        $depth++
    }
    return $cur
}

# ===========================================================================
# 三、合并规则（-Merge 的核心）
# ===========================================================================

# 合并引脚：原有引脚【保序】打底，新观察到的引脚【追加】在后面，一个都不删
# 输出：ArrayList，元素形如 @{ pnVerbatim; pnRaw; pnName; pnDir; pnType; pnFlag; pnObserved }
function Get-MergedPinSpecs($base, $fd) {
    $result = New-Object System.Collections.ArrayList

    $obsIn    = New-PinSetOrdinal
    $obsOut   = New-PinSetOrdinal
    $obsOpen  = New-PinSetOrdinal
    $obsWired = New-PinSetOrdinal
    foreach ($x in @($fd.pinsIn))  { $obsIn[[string]$x] = $true; $obsWired[[string]$x] = $true }
    foreach ($x in @($fd.pinsOut)) { $obsOut[[string]$x] = $true; $obsWired[[string]$x] = $true }
    foreach ($x in @($fd.pinsOpen)) {
        # 只把"确实没接线"的脚算成 OpenCon（同一个脚在别的样本里接过线 → 以接线为准）
        if (-not $obsWired.ContainsKey([string]$x)) { $obsOpen[[string]$x] = $true }
    }

    $seen = New-PinSetOrdinal

    # ---- 1) 原有引脚：保序，方向/类型/req-opt 按规则更新 ----
    if ($base) {
        foreach ($s in @($base.pins)) {
            if ($null -eq $s -or "$s" -eq '') { continue }
            $str = [string]$s
            $m = [regex]::Match($str, '^\s*(\S+)\s+(\S+)\s*$')
            if (-not $m.Success) {
                # 解析不动的（不该出现，但绝不丢）——原样保留
                [void]$result.Add(@{ pnVerbatim = $true; pnRaw = $str; pnName = ''; pnDir = ''; pnType = ''; pnFlag = ''; pnObserved = $false })
                continue
            }
            $pn = $m.Groups[1].Value
            $ps = @($m.Groups[2].Value -split ':')
            $dir = 'in'; $type = 'Bool'; $flag = ''
            if ($ps.Count -gt 0 -and $ps[0]) { $dir = $ps[0] }
            if ($ps.Count -gt 1 -and $ps[1]) { $type = $ps[1] }
            if ($ps.Count -gt 2 -and $ps[2]) { $flag = $ps[2] }

            $isObs = ($obsWired.ContainsKey($pn) -or $obsOpen.ContainsKey($pn))
            if ($obsIn.ContainsKey($pn)) { $dir = 'in' }         # 方向以采集到的为准
            elseif ($obsOut.ContainsKey($pn)) { $dir = 'out' }

            if ($flag -ceq 'req') { }
            elseif ($dir -ceq 'out') { }
            elseif ($obsOpen.ContainsKey($pn) -and -not $obsWired.ContainsKey($pn)) { $flag = 'opt' }
            elseif ($flag -ceq 'opt') { }
            elseif ($obsIn.ContainsKey($pn)) { $flag = 'req' }
            # 其余情况（原有脚本次没采到）原样保留原有声明

            if (-not $seen.ContainsKey($pn)) { $seen[$pn] = $true }
            [void]$result.Add(@{ pnVerbatim = $false; pnRaw = ''; pnName = $pn; pnDir = $dir; pnType = $type; pnFlag = $flag; pnObserved = $isObs })
        }
    }

    # ---- 2) 新观察到的引脚：按 XML 里出现的顺序追加 ----
    foreach ($x in @($fd.order)) {
        $pn = [string]$x
        if (-not $pn) { continue }
        if ($seen.ContainsKey($pn)) { continue }
        $seen[$pn] = $true

        $dir = 'in'
        $flag = 'req'
        if ($obsOut.ContainsKey($pn) -and -not $obsIn.ContainsKey($pn)) {
            $dir = 'out'; $flag = ''
        } elseif ($obsIn.ContainsKey($pn)) {
            $dir = 'in'; $flag = 'req'
        } elseif ($obsOpen.ContainsKey($pn)) {
            # 空置脚（OpenCon）判不出方向：按 in 记，标 opt —— 引擎会给 opt 补 OpenCon，
            # 跟 TIA 导出的一模一样，不会误报"必需脚没接"。
            $dir = 'in'; $flag = 'opt'
        } else {
            $dir = 'in'; $flag = 'opt'
        }
        # 新脚没有类型信息 → Any（宁缺勿错，别猜 Bool）
        [void]$result.Add(@{ pnVerbatim = $false; pnRaw = ''; pnName = $pn; pnDir = $dir; pnType = 'Any'; pnFlag = $flag; pnObserved = $true })
    }

    return , $result
}

# chain 默认规则（只有当引脚表里真的有那些脚时才用对应的写法）
function Get-DefaultChain($pins) {
    $set = New-PinSetOrdinal
    foreach ($p in $pins) {
        if ($p.pnVerbatim) { continue }
        $set[$p.pnName] = $true
    }
    $in = 'en'; $out = ''; $use = 'en'
    if ($set.ContainsKey('Execute')) {
        $use = 'Execute'
    } elseif ($set.ContainsKey('REQ')) {
        $use = 'REQ'
        if ($set.ContainsKey('eno')) { $out = 'eno' }
    } elseif ($set.ContainsKey('IN')) {
        $use = 'IN'
        if ($set.ContainsKey('eno')) { $out = 'eno' }
    }
    if (-not $set.ContainsKey('en')) { $in = 'en'; $out = ''; $use = 'en' }   # 退化写法
    return [ordered]@{ 'in' = $in; 'out' = $out; 'use' = $use }
}

# tv：从采集到的 TemplateValue 推（拿不准就不写）
function Get-ObservedTv($fd, $pins) {
    $tv = [ordered]@{}
    $firstAnyIn = ''
    $hasTyped = $false     # 引脚表里有没有【库里声明过的真实类型】
    foreach ($p in $pins) {
        if ($p.pnVerbatim) { continue }
        if ($p.pnType -cne 'Any') { $hasTyped = $true }
        if (-not $firstAnyIn -and $p.pnDir -ceq 'in' -and $p.pnType -ceq 'Any') { $firstAnyIn = $p.pnName }
    }
    # ⚠ 一条全新指令（库里没有）的脚全是 Any —— 这时"第一个 Any 输入脚"必然是最前面那个
    #   电源脚（en/pre），拿它当 SrcType 是错的，引擎也推不出值。这种"完全没有类型信息"
    #   的情况按【拿不准就不写 tv】处理，宁缺勿错。
    $canType = ($firstAnyIn -and $hasTyped)
    foreach ($x in @($fd.tvOrder)) {
        $tn = [string]$x
        if (-not $tn) { continue }
        if ($tv.Contains($tn)) { continue }
        $ty = ''
        if ($fd.tvTypes.ContainsKey($tn)) { $ty = [string]$fd.tvTypes[$tn] }
        if ($ty -ceq 'Cardinality') {
            $tv[$tn] = [ordered]@{ type = 'Cardinality'; from = 'inputs' }
        } elseif ($ty -ceq 'Type') {
            if ($canType) { $tv[$tn] = [ordered]@{ type = 'Type'; from = $firstAnyIn } }
        } elseif ($tn -ceq 'Card' -or $tn -ceq 'Cardinality') {
            $tv[$tn] = [ordered]@{ type = 'Cardinality'; from = 'inputs' }
        } elseif ($tn -ceq 'SrcType' -or $tn -match 'Type$') {
            if ($canType) { $tv[$tn] = [ordered]@{ type = 'Type'; from = $firstAnyIn } }
        }
        # 其它模板：不认识 → 不写（宁缺勿错）
    }
    return $tv
}

# 生成一条采集层条目
# 返回 @{ key = 写进 JSON 的键名; entry = 条目; layer = 基线来自哪一层 }
function New-CollectedEntry([string]$name, $fd, [bool]$known) {
    $lookup = Get-InstructionEntry $name
    $base = $null
    $baseLayer = ''
    $key = $name
    if ($lookup) {
        $base = Resolve-LibEntryValue $lookup.value
        $baseLayer = $lookup.layer
        $key = $lookup.key
    }

    $pins = Get-MergedPinSpecs $base $fd

    # 引脚串对齐（纯好看，顺序才是要紧的）
    $maxLen = 0
    foreach ($p in $pins) {
        if ($p.pnVerbatim) { continue }
        if ($p.pnName.Length -gt $maxLen) { $maxLen = $p.pnName.Length }
    }
    $pinLines = New-Object System.Collections.ArrayList
    foreach ($p in $pins) {
        if ($p.pnVerbatim) { [void]$pinLines.Add($p.pnRaw); continue }
        $flagPart = ''
        if ($p.pnFlag) { $flagPart = ':' + $p.pnFlag }
        [void]$pinLines.Add($p.pnName.PadRight($maxLen) + '  ' + $p.pnDir + ':' + $p.pnType + $flagPart)
    }

    # kind：观察到 <Instance> 就是 fb；否则沿用库里的声明（库里说是 fb 就别降级成 fc，
    #       否则引擎不建背景 DB，报错会很难懂）；库里也没有才写 fc。
    $kind = 'fc'
    if ($fd.hasInstance) { $kind = 'fb' }
    elseif ($base) {
        $kp = $base.PSObject.Properties['kind']
        if ($kp -and $kp.Value) { $kind = [string]$kp.Value }
    }

    # ---- 组装条目：先原样继承基线条目的全部字段（不丢 netLimit / repeat / part / inst …），再逐项覆盖 ----
    $entry = [ordered]@{}
    if ($base) {
        foreach ($p in $base.PSObject.Properties) { $entry[$p.Name] = (ConvertTo-OrderedValue $p.Value) }
    }

    $entry['part'] = $name
    $entry['kind'] = $kind
    if (-not $base -and $kind -ceq 'fb') {
        # 全新采集到的 FB：按 工具\lib_from_manual.ps1 的同一套约定补 inst / netLimit，
        # 让引擎知道它要背景 DB、且一个程序段只能放一个（铁律 8）。
        if (-not $entry.Contains('inst')) { $entry['inst'] = $true }
        if (-not $entry.Contains('netLimit')) { $entry['netLimit'] = 1 }
    }
    if ($fd.version) { $entry['version'] = [string]$fd.version }

    $cat = '采集'
    if ($base) {
        $cp = $base.PSObject.Properties['category']
        if ($cp -and $cp.Value) { $cat = [string]$cp.Value }   # 原有分类更有信息量，保留
    }
    $entry['category'] = $cat
    $entry['pins'] = $pinLines

    # chain：原有保留，没有才生成
    $chainVal = $null
    if ($base) {
        $chp = $base.PSObject.Properties['chain']
        if ($chp) { $chainVal = $chp.Value }
    }
    if (-not $chainVal) { $chainVal = Get-DefaultChain $pins }
    $entry['chain'] = ConvertTo-OrderedValue $chainVal

    # tv：原有保留，采集到的只在有把握时补齐（不覆盖原有键）
    $tvFinal = [ordered]@{}
    if ($base) {
        $tp = $base.PSObject.Properties['tv']
        if ($tp -and $tp.Value) {
            foreach ($k in $tp.Value.PSObject.Properties) { $tvFinal[$k.Name] = (ConvertTo-OrderedValue $k.Value) }
        }
    }
    $obsTv = Get-ObservedTv $fd $pins
    foreach ($k in @($obsTv.Keys)) {
        if (-not $tvFinal.Contains([string]$k)) { $tvFinal[[string]$k] = $obsTv[$k] }
    }
    if ($tvFinal.Count -gt 0) { $entry['tv'] = $tvFinal }

    # verify：库里（人工层/手册层）原本没有这条 = 新增 → 引脚可能不全
    #         注意【不能】把采集层自己算成"已有"，否则第二次跑就会把
    #         "实测(引脚可能不全)" 改成 "实测"，文件内容变了、幂等就破了。
    if ($known) { $entry['verify'] = '实测' } else { $entry['verify'] = '实测(引脚可能不全)' }

    $srcFiles = New-Object System.Collections.ArrayList
    foreach ($f in @($fd.files)) {
        $sp = Get-ShortPath ([string]$f)
        if (-not $srcFiles.Contains($sp)) { [void]$srcFiles.Add($sp) }
    }
    $srcText = '采集自 ' + ($srcFiles -join '、')
    $entry['source'] = $srcText

    if ($known) {
        $notes = ''
        if ($base) {
            $np = $base.PSObject.Properties['notes']
            if ($np -and $np.Value) { $notes = [string]$np.Value }
        }
        if (-not $notes) {
            $notes = '采集自 ' + ($srcFiles -join '、') + '。引脚做的是【并集合并】：原有声明一条都没删，只把新观察到的脚追加在后面。'
        }
        # 基线原本标"未实测"（多半来自 手册层）的，这里补一句"已采集对账"，
        # 免得 verify 已经写成"实测"、notes 还在说"未在本机 TIA 实测"自相矛盾。
        # ⚠ 只在基线【不是采集层自己】时才追加，并且用标记防重复 —— 这样第二次跑
        #    notes 从采集层原样继承、不再追加，幂等不会被打破。
        $baseVerify = ''
        if ($base) {
            $bv = $base.PSObject.Properties['verify']
            if ($bv -and $bv.Value) { $baseVerify = [string]$bv.Value }
        }
        if ($base -and $baseLayer -cne 'instructions_collected.json' -and $baseVerify -notmatch '实测' -and $notes -notmatch '本次采集已实测对账') {
            $notes = $notes + ' 【本次采集已实测对账（见 source）；未被观察到的脚仍沿用上面的声明。】'
        }
    } else {
        $wired = New-PinSetOrdinal
        foreach ($x in @($fd.pinsIn))  { $wired[[string]$x] = $true }
        foreach ($x in @($fd.pinsOut)) { $wired[[string]$x] = $true }
        $obsTotal = 0
        $all = New-PinSetOrdinal
        foreach ($x in @($fd.pinsIn))   { $all[[string]$x] = $true }
        foreach ($x in @($fd.pinsOut))  { $all[[string]$x] = $true }
        foreach ($x in @($fd.pinsOpen)) { $all[[string]$x] = $true }
        $obsTotal = $all.Count
        $notes = '⚠ 引脚可能不全（verify 已按此标注）：库里原本没有这条指令，本次只观察到 ' + $obsTotal +
                 ' 个脚，其中真的接了线的只有 ' + $wired.Count +
                 ' 个；其余是从 XML 的 OpenCon 空置脚里看出来的，判不出方向，暂按 in:Any:opt 记录（引擎会给它补 OpenCon，不会报"引脚没接"）。' +
                 '要补全：在博图里把该指令拖到一个【空程序段、不接任何线】，导出那个块，再用本脚本 -Merge 采集一次。'
    }
    $entry['notes'] = $notes

    return @{ key = $key; entry = $entry; layer = $baseLayer }
}

# ===========================================================================
# 四、扫描：从块 XML 里抽出每个 <Part> 的 名字/Version/TemplateValue/引脚
# ===========================================================================

$targets = New-Object System.Collections.ArrayList
if (Test-Path -LiteralPath $In -PathType Container) {
    foreach ($f in (Get-ChildItem -LiteralPath $In -Recurse -File -Filter '*.xml' -ErrorAction SilentlyContinue)) { [void]$targets.Add($f.FullName) }
} elseif (Test-Path -LiteralPath $In -PathType Leaf) {
    [void]$targets.Add((Resolve-Path -LiteralPath $In).Path)
}
if ($targets.Count -eq 0) { Write-Output ('没有匹配到 XML：' + $In); exit 1 }

# 排序：保证"同样的输入 → 同样的产物"（目录枚举顺序不保证稳定，会破坏幂等）
$targetsSorted = New-Object System.Collections.ArrayList
foreach ($t in (@($targets.ToArray()) | Sort-Object)) { [void]$targetsSorted.Add([string]$t) }
$targets = $targetsSorted

# 已知的引脚方向字典：从【本次采集到的连线】反推每个引脚是输入还是输出
#     TIA 导出时，<Part> 的引脚只出现在 <Wires> 里。同一根线里：
#       源侧（第一个元素）→ 该引脚是"输出"      目标侧 → 该引脚是"输入"
#     TIA 会给该部件的【每个】引脚都写一根线：
#       接了线的脚 = 输入脚 / 输出脚
#       没接线的脚 = <OpenCon/>（输入输出都长这样，所以【判不出方向】）
function New-Finding {
    return @{
        part        = ''
        version     = ''
        templates   = @{}
        tvTypes     = @{}
        tvOrder     = New-Object System.Collections.ArrayList
        pinsIn      = New-Object System.Collections.ArrayList
        pinsOut     = New-Object System.Collections.ArrayList
        pinsOpen    = New-Object System.Collections.ArrayList
        order       = New-Object System.Collections.ArrayList
        files       = New-Object System.Collections.ArrayList
        disabledEno = $false
        hasInstance = $false
        samples     = 0
    }
}

$found = @{}      # partName -> finding
$scanned = 0

# 引擎内置的部件：它们不是"指令库条目"（由引擎\ladc.ps1 直接生成），对账时不该报警
$builtinParts = @('Contact', 'Coil', 'SCoil', 'RCoil', 'PContact', 'NContact')

foreach ($file in $targets) {
    $doc = New-Object System.Xml.XmlDocument
    try { $doc.Load($file) } catch { continue }
    $cuNodes = $doc.SelectNodes('//*[local-name()="SW.Blocks.CompileUnit"]')
    if ($cuNodes.Count -eq 0) { continue }
    $scanned++

    foreach ($cu in $cuNodes) {
        # UId -> Part 信息
        $partByUid = @{}
        foreach ($pn in $cu.SelectNodes('.//*[local-name()="Parts"]/*')) {
            if (-not $pn.HasAttribute('UId')) { continue }
            $uid = $pn.GetAttribute('UId')
            if ($pn.LocalName -ne 'Part') { $partByUid[$uid] = @{ kind = 'other' }; continue }
            $nm = $pn.GetAttribute('Name')
            $ver = $pn.GetAttribute('Version')
            $dis = $pn.GetAttribute('DisabledENO')
            $inst = $pn.SelectSingleNode('.//*[local-name()="Instance"]')
            $tvs = @{}
            $tvTypes = @{}
            foreach ($tv in $pn.SelectNodes('.//*[local-name()="TemplateValue"]')) {
                $tvs[$tv.GetAttribute('Name')] = $tv.InnerText
                $tvTypes[$tv.GetAttribute('Name')] = $tv.GetAttribute('Type')
            }
            $partByUid[$uid] = @{
                kind = 'part'; name = $nm; version = $ver
                disabledEno = ($dis -eq 'true'); hasInstance = ($null -ne $inst); templates = $tvs
            }
            if (-not $found.ContainsKey($nm)) { $found[$nm] = New-Finding }
            $fd = $found[$nm]
            $fd.samples++
            if ($ver -and -not $fd.version) { $fd.version = $ver }
            if ($dis -eq 'true') { $fd.disabledEno = $true }
            if ($inst) { $fd.hasInstance = $true }
            foreach ($k in $tvs.Keys) {
                $fd.templates[$k] = $tvs[$k]
                $fd.tvTypes[$k] = $tvTypes[$k]
                if (-not $fd.tvOrder.Contains($k)) { [void]$fd.tvOrder.Add($k) }
            }
            if (-not $fd.files.Contains($file)) { [void]$fd.files.Add($file) }
        }

        # 连线 → 引脚方向
        foreach ($w in $cu.SelectNodes('.//*[local-name()="Wires"]/*[local-name()="Wire"]')) {
            $kids = @($w.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })
            if ($kids.Count -eq 0) { continue }
            # 判方向看【第一个元素是什么】：
            #   OpenCon 在前  → 后面的 NameCon 是"没接线的脚"（输入输出都可能，方向判不出）
            #   IdentCon 在前 → 后面的 NameCon 是"输入脚"（值→引脚）
            #   Powerrail 在前→ 后面的 NameCon 是"输入脚"（挂电源轨）
            #   NameCon 在前  → 这个脚是"源"，即【输出脚】
            $headKind = $kids[0].LocalName
            for ($k = 0; $k -lt $kids.Count; $k++) {
                $el = $kids[$k]
                if ($el.LocalName -ne 'NameCon') { continue }
                $uid = $el.GetAttribute('UId')
                if (-not $partByUid.ContainsKey($uid)) { continue }
                $info = $partByUid[$uid]
                if ($info.kind -ne 'part') { continue }
                $pin = $el.GetAttribute('Name')
                $fd = $found[$info.name]
                if ($pin -and -not $fd.order.Contains($pin)) { [void]$fd.order.Add($pin) }
                if ($k -eq 0) {
                    if (-not $fd.pinsOut.Contains($pin)) { [void]$fd.pinsOut.Add($pin) }
                } else {
                    if ($headKind -eq 'OpenCon') {
                        if (-not $fd.pinsOpen.Contains($pin)) { [void]$fd.pinsOpen.Add($pin) }
                    } else {
                        if (-not $fd.pinsIn.Contains($pin)) { [void]$fd.pinsIn.Add($pin) }
                    }
                }
            }
        }
    }
}

if ($found.Count -eq 0) {
    Write-Output ("扫描了 $scanned 个块，没找到任何 <Part>。")
    Write-Output '（这个 XML 里没有程序段，或者它不是 LAD 块。注意：实例 DB 导出的 XML 里没有程序段。）'
    exit 1
}

# --- 读现有三层库做对账 ---
Initialize-Layers

Write-Output ("扫描 $scanned 个块，采集到 " + $found.Count + " 种指令：")
Write-Output ''
$diff = 0
foreach ($name in ($found.Keys | Sort-Object)) {
    $fd = $found[$name]
    $lk = Get-InstructionEntry $name
    Write-Output ("── $name" + $(if ($fd.version) { "  Version=$($fd.version)" } else { '' }) +
                  $(if ($fd.hasInstance) { '  [需要背景DB]' } else { '' }) +
                  $(if ($fd.disabledEno) { '  [DisabledENO]' } else { '' }) +
                  "   出现 $($fd.samples) 次")
    $ins = @($fd.pinsIn) -join ', '
    $outs = @($fd.pinsOut) -join ', '
    $opens = @($fd.pinsOpen) -join ', '
    Write-Output ('     输入脚(接到别的部件): ' + $(if ($ins) { $ins } else { '(无)' }))
    Write-Output ('     输出脚(驱动别的部件): ' + $(if ($outs) { $outs } else { '(无)' }))
    Write-Output ('     空置脚(OpenCon):       ' + $(if ($opens) { $opens } else { '(无)' }))
    if ($fd.tvOrder.Count -gt 0) {
        $ts = @()
        foreach ($k in $fd.tvOrder) { $ts += ($k + '=' + $fd.templates[$k]) }
        Write-Output ('     TemplateValue:         ' + ($ts -join ', '))
    }

    if ($Verify -or $Merge) {
        if ($builtinParts -contains $name) {
            Write-Output ('     [引擎内置部件] 由 引擎\ladc.ps1 直接生成，不需要进指令库 —— 正常')
        } elseif (-not $lk) {
            Write-Output ('     [库里没有这条指令] ← 需要补进 引擎\lib\instructions.json')
            Write-Output ('     （或加 -Merge：会自动收进 instructions_collected.json，verify="实测(引脚可能不全)"）')
            if ($Verify) { $diff++ }
        } else {
            $libEntry = Resolve-LibEntryValue $lk.value
            if ($lk.layer -ne 'instructions.json') {
                Write-Output ('     （本条取自指令库层：' + $lk.layer + '）')
            }
            $libPins = @()
            foreach ($s in @($libEntry.pins)) {
                if ($null -eq $s -or "$s" -eq '') { continue }
                $m = [regex]::Match([string]$s, '^\s*(\S+)\s+(\S+)\s*$')
                if ($m.Success) { $libPins += $m.Groups[1].Value }
            }
            $observed = @()
            foreach ($x in @($fd.pinsIn)) { $observed += $x }
            foreach ($x in @($fd.pinsOut)) { $observed += $x }
            foreach ($x in @($fd.pinsOpen)) { $observed += $x }
            $missingInLib = @($observed | Where-Object { $libPins -notcontains $_ })
            $notSeen = @($libPins | Where-Object { $observed -notcontains $_ })
            if ($missingInLib.Count -gt 0) {
                Write-Output ('     [库里有差异] 实际出现但库里没有的脚: ' + ($missingInLib -join ', '))
                $diff++
            }
            if ($notSeen.Count -gt 0) {
                Write-Output ('     [提示] 库里声明了但本次没出现的脚（可能没接线，属正常）: ' + ($notSeen -join ', '))
            }
            $lv = [string]$libEntry.version
            if ($fd.version -and $lv -and $fd.version -ne $lv) {
                Write-Output ("     [库里有差异] Version: 库里=$lv  实际=$($fd.version)")
                $diff++
            }
        }
    }
    Write-Output ''
}

# ===========================================================================
# 五、-Merge：真正写库（只写采集层，绝不动 instructions.json）
# ===========================================================================
$mergeFailed = $false
if ($Merge) {
    $bakPath = $LibPathCollected + '.bak'
    $hadTarget = Test-Path -LiteralPath $LibPathCollected

    # 本次真正要合并的条目（引擎内置部件不进库）
    $entryMap = @{}          # 键名 -> 条目
    $added = 0; $updated = 0; $skipped = 0
    $actions = New-Object System.Collections.ArrayList

    foreach ($name in ($found.Keys | Sort-Object)) {
        $fd = $found[$name]
        if ($builtinParts -contains $name) {
            $skipped++
            [void]$actions.Add(@{ name = $name; action = 'SKIP' })
            continue
        }
        # "已有" 只认【人工层 / 手册层】——不含采集层自己，否则第二次跑会改掉
        # verify 字段、丢掉"引脚可能不全"的提示，文件内容就变了（幂等破功）。
        $known = Test-KnownInHumanLayer $name

        $r = New-CollectedEntry $name $fd $known
        $entryMap[$r.key] = $r.entry
        if ($known) { $updated++ } else { $added++ }
        [void]$actions.Add(@{ name = $name; action = $(if ($known) { 'UPDATE' } else { 'ADD' }) })
    }

    # 指令名只有大小写差别时 JSON 只能存一条 —— 宁可吵一声，也别把两条悄悄合成一条
    $collided = ($added + $updated) - $entryMap.Count
    if ($collided -gt 0) {
        Write-Output ('⚠ 有 ' + $collided + ' 条采集结果因为【指令名只有大小写差别】被并成了同一条，请人工确认。')
    }

    # 上一次采集进来、这次没扫到的条目：原样保留（合并 ≠ 覆盖）
    $carried = 0
    $prev = Read-JsonOrNull $LibPathCollected
    if ($prev -and $prev.instructions) {
        foreach ($p in $prev.instructions.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ($entryMap.ContainsKey($p.Name)) { continue }
            $entryMap[$p.Name] = ConvertTo-OrderedValue $p.Value
            $carried++
        }
    }

    # 键名排序（序数排序 → 任何机器上产物都一样）
    $keyList = New-Object System.Collections.ArrayList
    foreach ($k in $entryMap.Keys) { [void]$keyList.Add([string]$k) }
    $keyArr = $keyList.ToArray()
    [Array]::Sort($keyArr, [System.StringComparer]::Ordinal)

    $insObj = [ordered]@{}
    foreach ($k in $keyArr) { $insObj[$k] = $entryMap[$k] }

    $srcFiles = New-Object System.Collections.ArrayList
    foreach ($t in $targets) {
        $sp = Get-ShortPath ([string]$t)
        if (-not $srcFiles.Contains($sp)) { [void]$srcFiles.Add($sp) }
    }
    $srcShow = @($srcFiles)
    $srcTail = ''
    if ($srcShow.Count -gt 8) {
        $srcTail = ' 等 ' + $srcShow.Count + ' 个文件'
        $srcShow = @($srcShow[0..7])
    }

    $root = [ordered]@{}
    $root['_说明'] = '指令采集层（优先级最高）—— 由 工具\collect_instruction.ps1 -Merge 自动生成并【并集合并】，请勿手工编辑；手工整理/已实测的条目放 引擎\lib\instructions.json。'
    $root['_优先级'] = 'instructions_collected.json > instructions.json > instructions_manual.json'
    $root['_来源'] = '本次扫描 ' + $targets.Count + ' 个 XML：' + ($srcShow -join '、') + $srcTail
    $root['instructions'] = $insObj

    try {
        if ($hadTarget) {
            Copy-Item -LiteralPath $LibPathCollected -Destination $bakPath -Force
        }
        $dir = Split-Path -Parent $LibPathCollected
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $jsonText = (ConvertTo-JsonText $root 0) + "`r`n"
        [IO.File]::WriteAllText($LibPathCollected, $jsonText, (New-Object Text.UTF8Encoding($false)))
    } catch {
        Write-Output ''
        Write-Output ('✗ 写库失败：' + $_.Exception.Message)
        $mergeFailed = $true
    }

    if (-not $mergeFailed) {
        Write-Output '合并明细：'
        foreach ($a in $actions) { Write-Output ('  ' + $a.action.PadRight(6) + ' ' + $a.name) }
        if ($carried -gt 0) {
            Write-Output ('  KEEP   ' + $carried + ' 条上次采集进来、这次没扫到的条目（原样保留，不删）')
        }
        Write-Output ''
        Write-Output ('新增 ' + $added + ' 条（三层库里原本都没有的指令，verify="实测(引脚可能不全)"）')
        Write-Output ('更新 ' + $updated + ' 条（库里已有同名条目：引脚并集合并，原有声明一条都没删）')
        Write-Output ('跳过 ' + $skipped + ' 条（引擎内置部件，由 引擎\ladc.ps1 直接生成）')
        if ($carried -gt 0) { Write-Output ('保留 ' + $carried + ' 条（上次采集的，本次没扫到）') }
        Write-Output ('写入：' + $LibPathCollected + '   （现在共 ' + $insObj.Count + ' 条）')
        if ($hadTarget) {
            Write-Output ('备份：' + $bakPath + '（合并前的原文件）')
        } else {
            Write-Output ('备份：无需（本次是首次生成 ' + [IO.Path]::GetFileName($LibPathCollected) + '）')
        }
        Write-Output '（instructions.json 一个字节都没动。）'
    }
}

Write-Output ''
if ($Verify -and $diff -gt 0) {
    Write-Output ("collect_instruction.ps1 —— 发现 $diff 处与指令库不一致，见上面 [库里有差异]。")
    exit 1
}
if ($mergeFailed) {
    Write-Output 'collect_instruction.ps1 FAILED —— 合并没写成，原文件未改动。'
    exit 1
}
Write-Output 'collect_instruction.ps1 DONE'
exit 0
