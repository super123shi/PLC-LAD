# =============================================================================
#  manual_catalog.ps1 —— 把 S7-1200 系统手册的 TSV 抽取结果整理成"指令目录"
#
#  为什么需要它：
#    手册里每条指令都有一张「参数的数据类型」表（参数 / 数据类型 / 说明），
#    那张表就是 TIA 里指令框的【引脚表】。要把 57 条指令库扩成"全量"，
#    就得把这几百张表批量还原出来 —— 手抄不可能，所以写这个脚本。
#
#  输入：tia_help_extract.ps1 -Tsv 的输出（每行 = 页 / x / y / 文字片段）
#  输出：
#    · 手册指令表.json  —— 结构化（给引擎/脚本用）
#    · 手册指令总表.md  —— 人/AI 读的（每条指令一节，含引脚表与页码）
#
#  核心思路（踩过的坑都写在这）：
#    ① 必须按 (页号升序, y 降序) 把"章节标题"和"表格标题"排成一条事件流，
#       再把每张表归给【它前面最近的那个章节标题】。按"页范围"归属会错，
#       因为一页里有好几个小节、页眉还会冒充小节标题。
#    ② 页眉页脚必须滤掉（否则"8.5 数学函数"这种页眉会把小节结构冲乱），
#       但页眉区里的"表格 N-M"不能滤（表格标题常常排在表格右上角，y 很大）。
#    ③ 表格标题不一定在行首 —— 手册里有时是 "参数的数据类型 | 表格 8-43"
#       （标题在右），所以要在整行文字里搜。
#    ④ 手册里"参数"列和"数据类型"列常常粘成一个文字片段
#       （"IN1, IN2SInt, Int, DInt..."），要用类型词表切开。
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File manual_catalog.ps1 `
#        -Tsv "..\指令资料\_extract\manual_tsv.txt" `
#        -OutJson "..\指令资料\手册指令表.json" `
#        -OutMd "..\指令资料\手册指令总表.md" `
#        -PageFrom 213 -PageTo 1370
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Tsv,
    [Parameter(Mandatory = $true)][string]$OutJson,
    [Parameter(Mandatory = $true)][string]$OutMd,
    [int]$PageFrom = 1,
    [int]$PageTo = 2147483000,
    [double]$HeaderY = 720,
    [double]$FooterY = 60,
    [switch]$ListSections,
    [switch]$DebugEvents,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Tsv)) { Write-Output ("找不到 TSV：" + $Tsv); exit 1 }

# ---------------------------------------------------------------------------
# 0) 类型词表 —— 用来把"粘在一起"的『参数+数据类型』切开
#    例："IN1, IN2SInt, Int, DInt, ..." → 参数="IN1, IN2"  类型="SInt, Int, DInt, ..."
# ---------------------------------------------------------------------------
$typeWords = @(
    'SInt', 'Int', 'DInt', 'LInt', 'USInt', 'UInt', 'UDInt', 'ULInt',
    'Real', 'LReal', 'Byte', 'Word', 'DWord', 'LWord',
    'Char', 'WChar', 'String', 'WString',
    'Bool', 'Time', 'LTime', 'Date', 'DTL', 'DT', 'TOD', 'LTOD', 'LTIME',
    'Variant', 'VOID', 'Void', 'Pointer', 'Any', 'Struct', 'Array',
    'DB_ANY', 'HW_ANY', 'HW_IO', 'HW_IOSYSTEM', 'EVENT_ANY', 'EVENT_ATTACH',
    'IEC_TIMER', 'IEC_COUNTER', 'IEC_LTIMER', 'IEC_LCOUNTER', 'IEC_SYSTEM',
    'TO_PositioningAxis', 'TO_SynchronousAxis', 'TO_ExternalEncoder',
    'TO_OutputCam', 'TO_MeasuringInput', 'TO_CamTrack', 'TO_Kinematics',
    'TADDR_PARAM', 'REMOTE', 'PORT', 'CONN_ANY'
)
$typeWords = @($typeWords | Sort-Object -Property Length -Descending)

function Split-ParamType([string]$s) {
    $s = $s.Trim()
    # 特例一：声明式参数名 IN/OUT、IN_OUT（手册在"递增/递减"这类指令里这么写）
    if ($s -match '^IN\s*/\s*OUT\s*(.+)$') {
        $rest = $Matches[1].Trim()
        if ($rest -match '^[A-Za-z_]') { return @{ param = 'IN_OUT'; type = $rest } }
    }
    # 特例二：参数名和类型名直接粘住，中间连空格都没有
    #         （"COUNTUInt" / "SRC_INDEXDInt" / "RET_VALInt"）
    #         参数名是全大写标识符、类型名是驼峰式 → 在大小写交界处切。
    $m2 = [regex]::Match($s, '^([A-Z][A-Z0-9_]*?)((?:U?S?Int|U?DInt|LInt|ULInt|Real|LReal|Bool|Byte|Word|DWord|LWord|Time|LTime|Date|DTL|TOD|Char|WChar|String|WString|Variant|Pointer|Any|Void|Struct|Array)\b.*)$')
    if ($m2.Success) {
        $after = $m2.Groups[2].Value
        if ($after -match '^[A-Za-z_][A-Za-z0-9_]*(?:\s*,\s*[A-Za-z_][A-Za-z0-9_]*)*[,\s]*$') {
            return @{ param = $m2.Groups[1].Value.Trim(); type = $after.Trim() }
        }
    }
    # 找【最靠前】的合法切分点。
    # ⚠ 不能"长词优先"：对 "IN1, IN2SInt, Int, DInt, USInt, ..." 长词优先会先命中
    #   后面的 USInt，把参数切成 "IN1, IN2SInt, Int, DInt" —— 全错。
    $best = $null
    foreach ($tw in $typeWords) {
        $i = $s.IndexOf($tw)
        while ($i -gt 0) {
            $prev = $s[$i - 1]
            if (-not [char]::IsLetter($prev)) {
                $after = $s.Substring($i)
                # 允许结尾多一个逗号/空格（手册里类型列表常以逗号收尾）
                if ($after -match '^[A-Za-z_][A-Za-z0-9_]*(?:\s*,\s*[A-Za-z_][A-Za-z0-9_]*)*[,\s]*$') {
                    $before = $s.Substring(0, $i)
                    if ($before -match '[A-Za-z\u4e00-\u9fa5]') {
                        if ($null -eq $best -or $i -lt $best.i -or ($i -eq $best.i -and $tw.Length -gt $best.tw.Length)) {
                            $best = @{ i = $i; tw = $tw }
                        }
                    }
                    break
                }
            }
            $i = $s.IndexOf($tw, $i + 1)
        }
    }
    if ($null -ne $best) {
        return @{ param = $s.Substring(0, $best.i).Trim(); type = $s.Substring($best.i).Trim() }
    }
    return @{ param = $s.Trim(); type = '' }
}

# ---------------------------------------------------------------------------
# 1) 读 TSV → 按页 → 按 y 聚成"行"
# ---------------------------------------------------------------------------
if (-not $Quiet) { Write-Output ("读入 TSV：" + $Tsv) }
$byPage = @{}
foreach ($line in [IO.File]::ReadLines($Tsv, [Text.Encoding]::UTF8)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $p = $line -split "`t"
    if ($p.Count -lt 4) { continue }
    $pg = 0
    if (-not [int]::TryParse($p[0], [ref]$pg)) { continue }
    if ($pg -lt $PageFrom -or $pg -gt $PageTo) { continue }
    if (-not $byPage.ContainsKey($pg)) { $byPage[$pg] = New-Object System.Collections.ArrayList }
    [void]$byPage[$pg].Add(@{ x = [double]$p[1]; y = [double]$p[2]; t = $p[3] })
}

# ---------------------------------------------------------------------------
# 2) 事件流：按 (页号升序, y 降序) 排列的行；顺带滤掉页眉页脚
# ---------------------------------------------------------------------------
$rxSection = [regex]'^(\d{1,2}(?:\.\d{1,2}){0,3})\s*([A-Za-z\u4e00-\u9fa5].*)?$'
$rxTable = [regex]'表格\s*(\d{1,3})-(\d{1,3})'

$events = New-Object System.Collections.ArrayList
foreach ($pg in @($byPage.Keys | Sort-Object)) {
    $items = @($byPage[$pg] | Sort-Object -Property @{ Expression = { -$_.y } }, @{ Expression = { $_.x } })
    if ($DebugEvents) {
        $probe = (@($items | Select-Object -First 6 | ForEach-Object { ('{0}/{1}' -f $_.x, $_.y) }) -join '  ')
        Write-Output ("SORTED p$pg : $probe")
    }
    $rows = New-Object System.Collections.ArrayList
    $cur = $null
    foreach ($it in $items) {
        if ($null -eq $cur -or [Math]::Abs($cur.y - $it.y) -gt 3.0) {
            $cur = @{ y = $it.y; cells = (New-Object System.Collections.ArrayList) }
            [void]$rows.Add($cur)
        }
        [void]$cur.cells.Add($it)
    }
    foreach ($r in $rows) {
        # ⚠ 必须用 @{ Expression = { ... } } 写法。
        #   实测坑：对 Hashtable 元素用简写的 -Property x 会【排反】
        #   （42.52 被排到 113.39 后面），用 Expression 显式取值才正确。别改成简写。
        $cells = @($r.cells | Sort-Object -Property @{ Expression = { [double]$_.x } })
        $texts = @($cells | ForEach-Object { $_.t })
        $xs = @($cells | ForEach-Object { $_.x })
        $joined = ($texts -join '')
        $trim = $joined.Trim()

        $isHeaderFooter = ($r.y -gt $HeaderY -or $r.y -lt $FooterY)
        $hasTableCaption = ($joined -match $rxTable)
        if ($isHeaderFooter -and -not $hasTableCaption) { continue }

        $kind = 'body'
        $secNum = ''; $secTitle = ''; $tbNo = ''; $tbTitle = ''

        if ($hasTableCaption) {
            $kind = 'table'
            $tm = $rxTable.Match($joined)
            $tbNo = ($tm.Groups[1].Value + '-' + $tm.Groups[2].Value)
            $rest = ($texts | ForEach-Object { ($_ -replace '表格\s*\d{1,3}-\d{1,3}', '').Trim() } | Where-Object { $_ -ne '' })
            $tbTitle = ($rest -join ' ')
        } elseif (-not $isHeaderFooter) {
            $m = $rxSection.Match($cells[0].t.Trim())
            if ($m.Success -and $m.Groups[1].Value -match '^\d{1,2}\.\d') {
                $num = $m.Groups[1].Value
                $title = ''
                if ($m.Groups[2].Success) { $title = $m.Groups[2].Value.Trim() }
                if (-not $title -and $cells.Count -gt 1) { $title = ($texts[1..($texts.Count - 1)] -join ' ').Trim() }
                if ($title -match '[A-Za-z\u4e00-\u9fa5]') {
                    $kind = 'section'; $secNum = $num; $secTitle = $title
                }
            }
        }

        [void]$events.Add(@{
                page = $pg; y = $r.y; kind = $kind
                secNum = $secNum; secTitle = $secTitle
                tbNo = $tbNo; tbTitle = $tbTitle
                texts = $texts; xs = $xs; joined = $trim
            })
        if ($DebugEvents) {
            $ord = (@($cells | ForEach-Object { ('{0:N2}' -f [double]$_.x) }) -join ',')
            Write-Output ("  [p{0} y={1,7:N2}] {2,-8} n={3} x=[{4}] first=<{5}>" -f $pg, $r.y, $kind, $cells.Count, $ord, $cells[0].t.Trim())
        }
    }
}

# ---------------------------------------------------------------------------
# 3) 把事件流切成"章节 → 表格"结构
#    每张表归属于它【前面最近的那个章节标题】
# ---------------------------------------------------------------------------
$sections = New-Object System.Collections.ArrayList
$curSec = $null
$curTable = $null
foreach ($e in $events) {
    if ($e.kind -eq 'section') {
        if ($null -ne $curTable -and $null -ne $curSec) { [void]$curSec.tables.Add($curTable); $curTable = $null }
        $curSec = @{
            num = $e.secNum; title = $e.secTitle; page = $e.page
            tables = (New-Object System.Collections.ArrayList)
        }
        [void]$sections.Add($curSec)
        continue
    }
    if ($e.kind -eq 'table') {
        if ($null -eq $curSec) { continue }
        if ($null -ne $curTable) { [void]$curSec.tables.Add($curTable) }
        $curTable = @{
            no = $e.tbNo; title = $e.tbTitle; page = $e.page
            rows = (New-Object System.Collections.ArrayList)
        }
        continue
    }
    if ($null -ne $curTable) {
        [void]$curTable.rows.Add(@{ texts = $e.texts; xs = $e.xs; y = $e.y })
    }
}
if ($null -ne $curTable -and $null -ne $curSec) { [void]$curSec.tables.Add($curTable) }

if (-not $Quiet) { Write-Output ("章节标题 $($sections.Count) 个") }

if ($ListSections) {
    foreach ($s in $sections) {
        Write-Output ("  {0,-10} p{1,-5} 表{2,-3} {3}" -f $s.num, $s.page, $s.tables.Count, $s.title)
    }
}

# ---------------------------------------------------------------------------
# 4) 解析"参数的数据类型"表 → 参数 / 数据类型 / 说明
# ---------------------------------------------------------------------------
function Parse-ParamTable($tb) {
    $out = New-Object System.Collections.ArrayList
    $bounds = @()
    foreach ($r in $tb.rows) {
        $cells = @($r.texts); $xs = @($r.xs)
        $iP = -1; $iT = -1; $iD = -1
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $c = $cells[$i].Trim()
            if ($c -eq '参数') { $iP = $i }
            elseif ($c -match '^数据类型') { $iT = $i }
            elseif ($c -match '^说明') { $iD = $i }
        }
        if ($iP -ge 0 -and $iT -ge 0) {
            $aP = $xs[$iP]; $aT = $xs[$iT]
            $aD = 0.0
            if ($iD -ge 0) { $aD = $xs[$iD] }
            if ($aD -le $aT) { $aD = $aT + 60 }
            $bounds = @(
                @{ name = 'param'; from = $aP - 8; to = ($aP + $aT) / 2 },
                @{ name = 'type'; from = ($aP + $aT) / 2; to = ($aT + $aD) / 2 },
                @{ name = 'desc'; from = ($aT + $aD) / 2; to = 99999 }
            )
            continue
        }
        if ($bounds.Count -eq 0) { continue }
        $acc = @{ param = ''; type = ''; desc = '' }
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $x = $xs[$i]; $t = $cells[$i]
            if ([string]::IsNullOrWhiteSpace($t)) { continue }
            $col = 'desc'
            foreach ($b in $bounds) { if ($x -ge $b.from -and $x -lt $b.to) { $col = $b.name; break } }
            if ($acc[$col] -ne '') { $acc[$col] += ' ' }
            $acc[$col] += $t.Trim()
        }
        if ($acc.param -eq '' -and $acc.type -eq '' -and $acc.desc -eq '') { continue }
        # 滤掉表格下方的脚注行（"参数 IN1、IN2 和 OUT 的数据类型必须相同。"这种，
        # 它们排版上落在表格区里，但不是引脚行）。注意脚注文字可能落在任意一列，
        # 所以三列都要查。
        $isNote = ($acc.param -match '^参数\s' -or $acc.type -match '必须相同|参见|请参见' -or
                   $acc.desc -match '必须相同|请参见' -or $acc.type -match '的数据类型')
        if ($isNote) { continue }
        if ($acc.param -ne '' -and $acc.param -notmatch '[A-Za-z]') { continue }
        if ($acc.type -eq '' -and $acc.param -ne '') {
            $sp = Split-ParamType $acc.param
            $acc.param = $sp.param; $acc.type = $sp.type
        } elseif ($acc.param -ne '' -and $acc.type -ne '') {
            $sp = Split-ParamType $acc.param
            if ($sp.type -ne '') { $acc.param = $sp.param; $acc.type = ($sp.type + ' ' + $acc.type).Trim() }
        }
        [void]$out.Add($acc)
    }
    return @($out)
}

# ---------------------------------------------------------------------------
# 5) 从"指令"表的 SCL 签名抽引脚方向：NAME:= 是输入，=>NAME 是输出
# ---------------------------------------------------------------------------
function Get-SignaturePins($tb) {
    # 用 [ordered] 而不是普通哈希表：普通哈希表的枚举顺序是任意的，
    # 引脚顺序会乱成一团。ordered 保持"手册里出现的顺序"。
    $map = [ordered]@{}
    function Set-Pin([string]$n, [string]$d) {
        if ($n -notmatch '^[A-Za-z]' ) { return }
        if ($n -match '^_.*_$') { return }      # 手册里的占位符 _bool_in_ / _multi_fb_in_ 不是引脚名
        if ($n -match '^(_bool|_int|_uint|_dint|_udint|_real|_lreal|_time|_word|_dword|_byte|_variant|_multi_fb|_string|_char|_iec)') { return }
        $k = $n.ToLowerInvariant()
        if (-not $map.Contains($k)) { $map[$k] = @{ name = $n; dir = $d } }
        elseif ($map[$k].dir -ne $d) { $map[$k] = @{ name = $n; dir = 'inout' } }
    }
    foreach ($r in $tb.rows) {
        $line = ($r.texts -join '')
        if ($line -notmatch ':=' -and $line -notmatch '=>') { continue }
        # 先按逗号/分号/右括号切成"一个参数一段"。
        # ⚠ 不能整行一起匹配：不切段的话 RHS 会一路吃到行尾，
        #   把后面参数的引脚名也当成"输入"，方向就全乱了。
        foreach ($seg in ($line -split '[,;)]')) {
            $s = $seg.Trim()
            if ($s -eq '') { continue }
            $mIn = [regex]::Match($s, '(?<![\w.])([A-Za-z_][A-Za-z0-9_]*)\s*:=\s*(.*)$')
            if ($mIn.Success) {
                $lhs = $mIn.Groups[1].Value
                $rhs = $mIn.Groups[2].Value
                if ($lhs -match '^(?i)(out|out1)$') {
                    # 手册里的 SCL 赋值语句，目标一律叫 out / out1
                    # （MOVE 是 out1 := in;，ADD 是 out := in1 + in2;）
                    # → 段首是它 = 输出脚，RHS 里的标识符 = 输入脚。
                    Set-Pin $lhs 'out'
                    foreach ($im in [regex]::Matches($rhs, '(?<![\w.])([A-Za-z_][A-Za-z0-9_]*)')) {
                        $cand = $im.Groups[1].Value
                        if ($cand -match '^(MOD|ABS|LIMIT|MIN|MAX|NEG|SEL|MUX|DEMUX|AND|OR|XOR|INV|SHL|SHR|ROL|ROR|CONCAT|LEFT|RIGHT|MID|LEN|FIND|INSERT|DELETE|REPLACE|CALCULATE|ADD|SUB|MUL|DIV|INC|DEC|ROUND|TRUNC|CEIL|FLOOR|SCALE_X|NORM_X|MOVE|TRUE|FALSE|BOOL|INT|DINT|REAL|LREAL|TIME|UPPER_BOUND|LOWER_BOUND|SWAP|SERIALIZE|DESERIALIZE)$') { continue }
                        Set-Pin $cand 'in'
                    }
                    continue
                }
                # 参数表形式  Axis:=_multi_fb_in_  → 输入脚
                Set-Pin $lhs 'in'
                continue
            }
            # 输出脚：手册写成  Status=>_bool_out_ —— 即「参数名 => 值的占位符」，
            # 所以 => 【前面】的那个名字才是输出引脚，不是后面的占位符。
            $hit = $false
            foreach ($m in [regex]::Matches($s, '(?<![\w.])([A-Za-z_][A-Za-z0-9_]*)\s*=>')) { Set-Pin $m.Groups[1].Value 'out'; $hit = $true }
            # 裸操作数段：SCL 函数调用的实参被逗号切开了，例如
            # out := CONCAT(in1, in2);  → 切完第二段就是 " in2"，既没有 := 也没有 =>
            # 不认它的话 CONCAT 就会只抽到 in1，in2 直接丢了。
            # 只有这句里确实有赋值/传参时才这么认，避免把正文文字当成引脚。
            if (-not $hit -and $line -match ':=|=>') {
                foreach ($m in [regex]::Matches($s, '(?<![\w.])([A-Za-z_][A-Za-z0-9_]*)')) {
                    $cand = $m.Groups[1].Value
                    if ($cand -match '^(MOD|ABS|LIMIT|MIN|MAX|NEG|SEL|MUX|DEMUX|AND|OR|XOR|INV|SHL|SHR|ROL|ROR|CONCAT|LEFT|RIGHT|MID|LEN|FIND|INSERT|DELETE|REPLACE|CALCULATE|ADD|SUB|MUL|DIV|INC|DEC|ROUND|TRUNC|CEIL|FLOOR|SCALE_X|NORM_X|MOVE|UPPER_BOUND|LOWER_BOUND|SWAP|SERIALIZE|DESERIALIZE|TRUE|FALSE)$') { continue }
                    Set-Pin $cand 'in'
                }
            }
        }
    }
    return $map
}

# ---------------------------------------------------------------------------
# 6) 组装记录
# ---------------------------------------------------------------------------
$records = New-Object System.Collections.ArrayList
foreach ($s in $sections) {
    $paramTables = New-Object System.Collections.ArrayList
    $instrTables = New-Object System.Collections.ArrayList
    $sigPins = [ordered]@{}
    foreach ($tb in $s.tables) {
        $sig = Get-SignaturePins $tb
        foreach ($k in $sig.Keys) { if (-not $sigPins.Contains($k)) { $sigPins[$k] = $sig[$k] } }
        $hasParamHeader = (@($tb.rows | Where-Object { ($_.texts -join '') -match '参数\s*数据类型' }).Count -gt 0)
        $raw = @()
        foreach ($r in $tb.rows) { $raw += ($r.texts -join ' | ') }
        $hdr = @($tb.rows | Select-Object -First 1 | ForEach-Object { ($_.texts -join ' | ') })
        if ($hasParamHeader -or $tb.title -match '参数') {
            [void]$paramTables.Add(@{ no = $tb.no; title = $tb.title; page = $tb.page; rows = (Parse-ParamTable $tb) })
        } else {
            [void]$instrTables.Add(@{ no = $tb.no; title = $tb.title; page = $tb.page; raw = $raw; header = $hdr })
        }
    }

    $pins = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($pt in $paramTables) {
        foreach ($row in $pt.rows) {
            if (-not $row.param) { continue }
            $cands = @([regex]::Matches($row.param, '[A-Za-z_][A-Za-z0-9_]*') | ForEach-Object { $_.Value })
            $cands = @($cands | Where-Object { $_ -notin @('LAD', 'FBD', 'SCL', 'DB', 'TRUE', 'FALSE') })
            if ($cands.Count -eq 0) { continue }
            $key = ($cands -join '/')
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $dir = ''
            foreach ($c in $cands) {
                $lk = $c.ToLowerInvariant()
                if ($sigPins.Contains($lk)) { $dir = $sigPins[$lk].dir; break }
            }
            [void]$pins.Add(@{ name = $key; names = $cands; dir = $dir; type = $row.type; desc = $row.desc })
        }
    }

    [void]$records.Add(@{
            sec = $s.num; title = $s.title; page = $s.page
            tables = $s.tables.Count
            pins = @($pins)
            sigPins = @($sigPins.Values)
            paramTables = @($paramTables)
            instrTables = @($instrTables)
        })
}

if (-not $Quiet) { Write-Output ("整理出指令小节 $($records.Count) 个") }

# ---------------------------------------------------------------------------
# 7) 落盘
# ---------------------------------------------------------------------------
$json = @{
    source    = 'S7-1200 系统手册 V4.4（官方）'
    generated = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    tsv       = (Resolve-Path -LiteralPath $Tsv).Path
    pageRange = @($PageFrom, $PageTo)
    count     = $records.Count
    catalog   = @($records)
}
[IO.File]::WriteAllText($OutJson, ($json | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding($false)))

$md = New-Object Text.StringBuilder
[void]$md.AppendLine('# 手册指令总表（从 S7-1200 系统手册 V4.4 官方 PDF 抽出）')
[void]$md.AppendLine('')
[void]$md.AppendLine('> **自动生成，别手改** —— 生成脚本：`工具\manual_catalog.ps1`')
[void]$md.AppendLine('> 生成时间：' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '　　共 ' + $records.Count + ' 个小节')
[void]$md.AppendLine('>')
[void]$md.AppendLine('> 用途：写 IR 要用某条指令时，**先在这里查它的引脚名/方向/数据类型**，不要凭记忆猜。')
[void]$md.AppendLine('> 页码是 PDF 页码，可回原文核对。')
[void]$md.AppendLine('')
foreach ($r in $records) {
    [void]$md.AppendLine('---')
    [void]$md.AppendLine('')
    [void]$md.AppendLine('## ' + $r.sec + ' ' + $r.title)
    [void]$md.AppendLine('')
    [void]$md.AppendLine('*手册页码：p' + $r.page + '*')
    [void]$md.AppendLine('')
    if ($r.pins.Count -gt 0) {
        [void]$md.AppendLine('| 引脚 | 方向 | 数据类型 | 说明 |')
        [void]$md.AppendLine('|---|---|---|---|')
        foreach ($p in $r.pins) {
            $d = $p.dir
            if ($d -eq 'in') { $d = 'IN' } elseif ($d -eq 'out') { $d = 'OUT' }
            [void]$md.AppendLine('| `' + $p.name + '` | ' + $d + ' | ' + ($p.type -replace '\|', '\|') + ' | ' + ($p.desc -replace '\|', '\|') + ' |')
        }
        [void]$md.AppendLine('')
    }
    foreach ($t in $r.instrTables) {
        if ($t.raw.Count -eq 0) { continue }
        [void]$md.AppendLine('<details><summary>表格 ' + $t.no + '　' + $t.title + '（p' + $t.page + '）</summary>')
        [void]$md.AppendLine('')
        [void]$md.AppendLine('```')
        foreach ($l in $t.raw) { [void]$md.AppendLine($l) }
        [void]$md.AppendLine('```')
        [void]$md.AppendLine('')
        [void]$md.AppendLine('</details>')
        [void]$md.AppendLine('')
    }
}
[IO.File]::WriteAllText($OutMd, $md.ToString(), (New-Object Text.UTF8Encoding($false)))

if (-not $Quiet) {
    Write-Output ('写出：' + (Resolve-Path -LiteralPath $OutJson).Path)
    Write-Output ('写出：' + (Resolve-Path -LiteralPath $OutMd).Path)
}
Write-Output 'manual_catalog.ps1 DONE'
