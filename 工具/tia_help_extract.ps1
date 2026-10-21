# =============================================================================
#  tia_help_extract.ps1 —— 从 TIA Portal 信息系统导出的 PDF 里提取文字
#
#  用途：TIA 的"信息系统"可以导出成 PDF（往往几千到几万页）。那个 PDF 里的
#        指令参数表（参数名 / 声明 / 数据类型）是【文字】不是图片，能直接抽出来，
#        正好用来补 引擎\lib\instructions.json 的 pins。
#
#  为什么自己写解析器：这台机器上不一定有 python/pdftotext/ghostscript。
#  本脚本只依赖 Windows PowerShell 5.1 自带的 .NET，零安装。
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tia_help_extract.ps1 `
#        -Pdf <导出的.pdf> -Out <输出.txt> [-From 1] [-To 99999] [-Step 1]
#        [-HeadChars 0]      # >0 时每页只输出前 N 个字符（用来粗扫结构）
#
#  限制（如实说明）：
#    · 只支持【经典 xref 表】的 PDF（本脚本会检测并明确报错，不会静默出错）
#    · 文字用 CID 字体时靠 /ToUnicode CMap 还原；没有 CMap 的字体输出 '?'
#    · 不抽取图片内容 —— 如果某页的指令框是截图，抽不到（需要 OCR）
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Pdf,
    [Parameter(Mandatory = $true)][string]$Out,
    [int]$From = 1,
    [int]$To = 2147483000,
    [int]$Step = 1,
    [int]$HeadChars = 0,
    [switch]$Tsv        # 输出 (页,x,y,文本) TSV，供表格按列还原
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Pdf)) { Write-Output ("找不到 PDF：" + $Pdf); exit 1 }

$L1 = [Text.Encoding]::GetEncoding(28591)   # PS 5.1 没有 [Text.Encoding]::Latin1
$fileLen = (Get-Item -LiteralPath $Pdf).Length
$fs = [IO.File]::OpenRead($Pdf)

# ⚠ 返回 byte[] 一定要写 "return ,$b"，否则 PowerShell 会把数组拆开成 Object[]
function Read-Bytes([long]$off, [int]$n) {
    if ($off -ge $fileLen) { return , (New-Object byte[] 0) }
    if ($off + $n -gt $fileLen) { $n = [int]($fileLen - $off) }
    if ($n -le 0) { return , (New-Object byte[] 0) }
    $fs.Seek($off, 'Begin') | Out-Null
    $b = New-Object byte[] $n
    $r = $fs.Read($b, 0, $n)
    if ($r -lt $n) { return , $b[0..($r - 1)] }
    return , $b
}
function Read-Str([long]$off, [int]$n) { return $L1.GetString((Read-Bytes $off $n)) }

function Inflate-Bytes([byte[]]$data) {
    if ($null -eq $data -or $data.Length -lt 6) { return $null }
    foreach ($skip in @(2, 0)) {
        try {
            $cnt = $data.Length - $skip          # ⚠ 先算成变量：在 New-Object 参数里做算术会解析失败
            $ms = New-Object IO.MemoryStream($data, $skip, $cnt)
            $ds = New-Object IO.Compression.DeflateStream($ms, [IO.Compression.CompressionMode]::Decompress)
            $o = New-Object IO.MemoryStream
            $buf = New-Object byte[] 262144
            while (($k = $ds.Read($buf, 0, $buf.Length)) -gt 0) { $o.Write($buf, 0, $k) }
            $ds.Dispose(); $ms.Dispose()
            if ($o.Length -gt 0) { return , $o.ToArray() }
        } catch { }
    }
    return $null
}

Write-Output ("PDF    : " + $Pdf)
Write-Output ("大小   : {0:N1} MB" -f ($fileLen / 1MB))

# ===========================================================================
#  PDF 对象索引
#   同时支持两种交叉引用格式：
#     ① 经典 xref 表（PDF 1.4 及更早，纯文本）
#     ② 交叉引用流 /XRef + 对象流 /ObjStm（PDF 1.5+，内容被 Flate 压缩）
#   官方手册（Siemens 官网下载的）基本都用 ②，所以两层都得会。
# ===========================================================================
$script:objLoc  = @{}   # objNum -> @{kind='direct'; off=..} 或 @{kind='stm'; stm=..; idx=..}
$script:stmCache = @{}  # /ObjStm 对象号 -> @{text; first; pairs}
$script:rootNum = -1

# 撤销 PNG 预测器（/Predictor 12 = PNG Up），xref 流必须走这一步，否则偏移量全是错的
function Undo-PngPredictor([byte[]]$data, [int]$columns) {
    if ($columns -le 0) { return , $data }
    $rowLen = $columns + 1
    $rows = [Math]::Floor($data.Length / $rowLen)
    $out = New-Object byte[] ($rows * $columns)
    $prev = New-Object byte[] $columns
    for ($r = 0; $r -lt $rows; $r++) {
        $ft = $data[$r * $rowLen]
        $row = New-Object byte[] $columns
        for ($c = 0; $c -lt $columns; $c++) {
            $rawv = [int]$data[$r * $rowLen + 1 + $c]
            $left = 0; if ($c -gt 0) { $left = [int]$row[$c - 1] }
            $up = [int]$prev[$c]
            $ul = 0; if ($c -gt 0) { $ul = [int]$prev[$c - 1] }
            $v = 0
            switch ($ft) {
                0 { $v = $rawv }
                1 { $v = $rawv + $left }
                2 { $v = $rawv + $up }
                3 { $v = $rawv + [Math]::Floor(($left + $up) / 2) }
                4 {
                    $pp = $left + $up - $ul
                    $pa = [Math]::Abs($pp - $left); $pb = [Math]::Abs($pp - $up); $pc = [Math]::Abs($pp - $ul)
                    $pr = $ul
                    if ($pa -le $pb -and $pa -le $pc) { $pr = $left } elseif ($pb -le $pc) { $pr = $up }
                    $v = $rawv + $pr
                }
                default { $v = $rawv }
            }
            $row[$c] = [byte]($v -band 0xFF)
        }
        [Array]::Copy($row, 0, $out, $r * $columns, $columns)
        $prev = $row
    }
    return , $out
}

# 在 off 处读一个"带 stream 的对象"，返回 @{dict; data(解压后)}
function Read-StreamObjAt([long]$off) {
    if ($off -le 0 -or $off -ge $fileLen) { return $null }
    $w = Read-Str $off 4000
    $si = $w.IndexOf('stream')
    if ($si -lt 0) { return $null }
    $dict = $w.Substring(0, $si)
    $d = $off + $si + 6
    $p2 = Read-Bytes $d 2
    if ($p2.Length -ge 2 -and $p2[0] -eq 13 -and $p2[1] -eq 10) { $d += 2 }
    elseif ($p2.Length -ge 1 -and $p2[0] -eq 10) { $d += 1 }
    $lenM = [regex]::Match($dict, '/Length\s+(\d+)\s*(?!\s*0\s+R)')
    if ($lenM.Success) {
        $raw = Read-Bytes $d ([int]$lenM.Groups[1].Value)
    } else {
        # /Length 是间接引用时（xref 流读不到索引），退化成找 endstream
        $big = Read-Bytes $d 8000000
        $bs = $L1.GetString($big)
        $ei = $bs.IndexOf('endstream')
        if ($ei -lt 0) { return $null }
        $raw = New-Object byte[] $ei
        [Array]::Copy($big, 0, $raw, 0, $ei)
    }
    return @{ dict = $dict; data = (Inflate-Bytes $raw) }
}

# 解析一个交叉引用流，把条目灌进 $script:objLoc，返回 /Prev
function Add-XrefStream([long]$off) {
    $s = Read-StreamObjAt $off
    if ($null -eq $s -or $null -eq $s.data) { return [long]0 }
    $dict = $s.dict
    $wm = [regex]::Match($dict, '/W\s*\[\s*(\d+)\s+(\d+)\s+(\d+)\s*\]')
    if (-not $wm.Success) { return [long]0 }
    $w1 = [int]$wm.Groups[1].Value; $w2 = [int]$wm.Groups[2].Value; $w3 = [int]$wm.Groups[3].Value
    $entry = $w1 + $w2 + $w3
    if ($entry -le 0) { return [long]0 }

    $data = $s.data
    $pred = 0
    $pm = [regex]::Match($dict, '/Predictor\s+(\d+)'); if ($pm.Success) { $pred = [int]$pm.Groups[1].Value }
    if ($pred -ge 10) {
        $cols = $entry
        $cm = [regex]::Match($dict, '/Columns\s+(\d+)'); if ($cm.Success) { $cols = [int]$cm.Groups[1].Value }
        $data = Undo-PngPredictor $data $cols
    }

    $idx = @()
    $im = [regex]::Match($dict, '/Index\s*\[([^\]]*)\]')
    if ($im.Success) {
        foreach ($x in ($im.Groups[1].Value -split '\s+')) { if ($x -match '^\d+$') { $idx += [int]$x } }
    } else {
        $sz = [regex]::Match($dict, '/Size\s+(\d+)')
        if ($sz.Success) { $idx = @(0, [int]$sz.Groups[1].Value) }
    }
    if ($idx.Count -lt 2) { return [long]0 }

    $pos = 0
    for ($k = 0; $k + 1 -lt $idx.Count; $k += 2) {
        $start = $idx[$k]; $count = $idx[$k + 1]
        for ($j = 0; $j -lt $count; $j++) {
            if (($pos + $entry) -gt $data.Length) { break }
            $ty = 0; $f2 = 0; $f3 = 0
            if ($w1 -gt 0) { for ($b = 0; $b -lt $w1; $b++) { $ty = ($ty * 256) + [int]$data[$pos + $b] } }
            if ($w2 -gt 0) { for ($b = 0; $b -lt $w2; $b++) { $f2 = ($f2 * 256) + [int]$data[$pos + $w1 + $b] } }
            if ($w3 -gt 0) { for ($b = 0; $b -lt $w3; $b++) { $f3 = ($f3 * 256) + [int]$data[$pos + $w1 + $w2 + $b] } }
            $pos += $entry
            $num = $start + $j
            if ($ty -eq 1) { $script:objLoc[$num] = @{ kind = 'direct'; off = [long]$f2 } }
            elseif ($ty -eq 2) { $script:objLoc[$num] = @{ kind = 'stm'; stm = [int]$f2; idx = [int]$f3 } }
        }
    }
    $rm = [regex]::Match($dict, '/Root\s+(\d+)\s+0\s+R')
    if ($rm.Success -and $script:rootNum -lt 0) { $script:rootNum = [int]$rm.Groups[1].Value }
    $pv = [regex]::Match($dict, '/Prev\s+(\d+)')
    if ($pv.Success) { return [long]$pv.Groups[1].Value }
    return [long]0
}

# 走完整个 xref 链（经典表 + 交叉引用流混用也要能处理）
function Build-ObjIndex([long]$startOff) {
    $off = $startOff
    for ($guard = 0; $guard -lt 40 -and $off -gt 0 -and $off -lt $fileLen; $guard++) {
        $head = Read-Str $off 32
        if ($head -match '^\s*xref') {
            $txt = Read-Str $off 16MB
            $nl = $txt.IndexOf("`n")
            $objNum = 0
            foreach ($ln in ($txt.Substring($nl + 1) -split "`r?`n")) {
                if ($ln -match '^(\d+)\s+(\d+)\s*$') { $objNum = [int]$matches[1]; continue }
                if ($ln -match '^(\d{10}) (\d{5}) ([nf])') {
                    if ($matches[3] -eq 'n') { $script:objLoc[$objNum] = @{ kind = 'direct'; off = [long]$matches[1] } }
                    $objNum++
                    continue
                }
                if ($ln -match 'trailer') { break }
            }
            $tn = $txt.IndexOf('trailer')
            $off = [long]0
            if ($tn -ge 0) {
                $tr = $txt.Substring($tn)
                $rm = [regex]::Match($tr, '/Root\s+(\d+)\s+0\s+R')
                if ($rm.Success -and $script:rootNum -lt 0) { $script:rootNum = [int]$rm.Groups[1].Value }
                $pv = [regex]::Match($tr, '/Prev\s+(\d+)')
                if ($pv.Success) { $off = [long]$pv.Groups[1].Value }
            }
        } else {
            $off = Add-XrefStream $off
        }
    }
}

# 取 /ObjStm 里的对象
function Get-ObjStm([int]$stmNum) {
    if ($script:stmCache.ContainsKey($stmNum)) { return $script:stmCache[$stmNum] }
    $script:stmCache[$stmNum] = $null
    $e = $null
    if ($script:objLoc.ContainsKey($stmNum)) { $e = $script:objLoc[$stmNum] }
    if ($null -eq $e -or $e.kind -ne 'direct') { return $null }
    $s = Read-StreamObjAt $e.off
    if ($null -eq $s -or $null -eq $s.data) { return $null }
    $first = 0
    $fm = [regex]::Match($s.dict, '/First\s+(\d+)'); if ($fm.Success) { $first = [int]$fm.Groups[1].Value }
    $text = $L1.GetString($s.data)
    if ($first -gt $text.Length) { $first = $text.Length }
    $hdr = $text.Substring(0, $first)
    $pairs = @()
    foreach ($mm in [regex]::Matches($hdr, '(\d+)\s+(\d+)')) { $pairs += [int]$mm.Groups[1].Value; $pairs += [int]$mm.Groups[2].Value }
    $o = @{ text = $text; first = $first; pairs = $pairs }
    $script:stmCache[$stmNum] = $o
    return $o
}

# 取任意对象的原始文本（直接对象 / 对象流里的对象都能取）
function Get-ObjRawText([int]$num) {
    if (-not $script:objLoc.ContainsKey($num)) { return '' }
    $e = $script:objLoc[$num]
    if ($e.kind -eq 'direct') { return (Read-Str $e.off 12000) }
    $stm = Get-ObjStm $e.stm
    if ($null -eq $stm) { return '' }
    $startIdx = -1
    for ($i = 0; $i + 1 -lt $stm.pairs.Count; $i += 2) { if ($stm.pairs[$i] -eq $num) { $startIdx = $i; break } }
    if ($startIdx -lt 0) { return '' }
    $s0 = $stm.first + $stm.pairs[$startIdx + 1]
    $s1 = $stm.text.Length
    for ($i = 0; $i + 1 -lt $stm.pairs.Count; $i += 2) {
        $cand = $stm.first + $stm.pairs[$i + 1]
        if ($cand -gt $s0 -and $cand -lt $s1) { $s1 = $cand }
    }
    if ($s0 -ge $stm.text.Length) { return '' }
    if ($s1 -gt $stm.text.Length) { $s1 = $stm.text.Length }
    return $stm.text.Substring($s0, $s1 - $s0)
}

function Get-ObjHeader([int]$num, [int]$n) {
    $x = Get-ObjRawText $num
    if ($x.Length -gt $n) { return $x.Substring(0, $n) }
    return $x
}
# ---------- 1) 从尾部找 startxref ----------
$tailN = [Math]::Min(4096, $fileLen)
$tail = Read-Str ($fileLen - $tailN) $tailN
$sx = $tail.LastIndexOf('startxref')
if ($sx -lt 0) { Write-Output 'FAIL 找不到 startxref'; exit 1 }
$m = [regex]::Match($tail.Substring($sx), 'startxref\s+(\d+)')
if (-not $m.Success) { Write-Output 'FAIL startxref 格式不对'; exit 1 }
$xrefOff = [long]$m.Groups[1].Value
Write-Output ("startxref = " + $xrefOff)

Build-ObjIndex $xrefOff
Write-Output ("对象数 = " + $script:objLoc.Count + "    /Root = " + $script:rootNum)
$rootNum = $script:rootNum
if ($script:objLoc.Count -eq 0) { Write-Output 'FAIL 没解析出任何对象（xref 表/流都没读出来）'; exit 1 }
if ($rootNum -lt 0) { Write-Output 'FAIL 找不到 /Root'; exit 1 }
$rootTxt = Get-ObjHeader $rootNum 2000
$pm = [regex]::Match($rootTxt, '/Pages\s+(\d+)\s+0\s+R')
if (-not $pm.Success) { Write-Output 'FAIL /Root 里没有 /Pages'; exit 1 }

# ---------- 4) 展开页树（支持嵌套） ----------
$pages = New-Object System.Collections.ArrayList
$stack = New-Object System.Collections.Stack
$stack.Push([int]$pm.Groups[1].Value)
while ($stack.Count -gt 0) {
    $n = $stack.Pop()
    if (-not $script:objLoc.ContainsKey($n)) { continue }
    # ⚠ 关键：只读小窗口。页对象有近 2 万个，每个都读几百 KB 会读掉好几 GB。
    $t = Get-ObjHeader $n 1500
    if ($t -match '/Type\s*/Pages' -or $t -match '/Kids\s*\[') {
        $t = Get-ObjHeader $n 400000      # 分支节点才多读
        $k1 = $t.IndexOf('/Kids')
        if ($k1 -lt 0) { continue }
        $k2 = $t.IndexOf(']', $k1)
        $kiddies = @()
        foreach ($km in [regex]::Matches($t.Substring($k1, $k2 - $k1), '(\d+)\s+0\s+R')) { $kiddies += [int]$km.Groups[1].Value }
        for ($z = $kiddies.Count - 1; $z -ge 0; $z--) { $stack.Push($kiddies[$z]) }
    } else {
        if ($t -notmatch '/Type\s*/Page(\s|/|>)') {
            # 小窗口判不出来（页字典太长），多读一点再判，别默默漏页
            $t = Get-ObjHeader $n 40000
        }
        if ($t -match '/Type\s*/Page(\s|/|>)') { [void]$pages.Add($n) }
    }
}
Write-Output ("总页数 = " + $pages.Count)
if ($pages.Count -eq 0) { Write-Output 'FAIL 没解析出任何页'; exit 1 }

# ---------- 4.5) 取某个对象的（解压后）流 ----------
function Get-StreamDecoded([int]$num) {
    if (-not $script:objLoc.ContainsKey($num)) { return $null }
    $e = $script:objLoc[$num]
    if ($e.kind -ne 'direct') { return $null }
    $off = $e.off
    $head = Read-Str $off 2000
    $si = $head.IndexOf('stream')
    if ($si -lt 0) { return $null }
    $lenM = [regex]::Match($head.Substring(0, $si), '/Length\s+(\d+)')
    $d = $off + $si + 6
    $p2 = Read-Bytes $d 2
    if ($p2.Length -ge 2 -and $p2[0] -eq 13 -and $p2[1] -eq 10) { $d += 2 }
    elseif ($p2.Length -ge 1 -and $p2[0] -eq 10) { $d += 1 }
    if ($lenM.Success) { $raw = Read-Bytes $d ([int]$lenM.Groups[1].Value) }
    else { $raw = Read-Bytes $d 4000000 }
    return , (Inflate-Bytes $raw)
}
# ---------- 4.6) 只读【本对象】的字典文本 ----------
# ⚠ 关键：按固定字节数读窗口会越过对象边界，把后面几个对象的 /Contents、/Font
#   也正则匹配进来 → 相邻页内容被串到一起，而且字体字典和内容流来自不同的页，
#   对不上就整片变成 '?'。必须用 endobj / 下一个 "N 0 obj" 截断。
function Get-ObjDictText([int]$objNum) {
    $w = Get-ObjRawText $objNum
    if ($w -eq '') { return '' }
    $end = $w.Length
    $e1 = $w.IndexOf('endobj')
    if ($e1 -ge 0) { $end = $e1 }
    $m2 = [regex]::Match($w, '\d+\s+0\s+obj')
    if ($m2.Success -and $m2.Index -gt 0 -and $m2.Index -lt $end) { $end = $m2.Index }
    return $w.Substring(0, $end)
}
# ---------- 5) 字体 CMap：按需加载并缓存 ----------
# 不扫全文件找字体 —— 那要读 250MB 做正则，太慢。
# 改成：处理某页时看它的 /Font 字典，需要哪个字体就加载哪个（整本通常只有十几个）。
$cmaps = @{}

function Parse-CMapBytes([byte[]]$dec) {
    $txt = $L1.GetString($dec)
    $map = @{}
    foreach ($blk in [regex]::Matches($txt, 'beginbfchar(.*?)endbfchar', 'Singleline')) {
        foreach ($c in [regex]::Matches($blk.Groups[1].Value, '<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>')) {
            $src = [Convert]::ToInt32($c.Groups[1].Value, 16)
            $dh = $c.Groups[2].Value
            $str = ''
            for ($i = 0; $i + 4 -le $dh.Length; $i += 4) { $str += [char][Convert]::ToInt32($dh.Substring($i, 4), 16) }
            $map[$src] = $str
        }
    }
    foreach ($blk in [regex]::Matches($txt, 'beginbfrange(.*?)endbfrange', 'Singleline')) {
        foreach ($c in [regex]::Matches($blk.Groups[1].Value, '<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>')) {
            $lo = [Convert]::ToInt32($c.Groups[1].Value, 16)
            $hi = [Convert]::ToInt32($c.Groups[2].Value, 16)
            $d0 = [Convert]::ToInt32($c.Groups[3].Value, 16)
            $lim = [Math]::Min($hi, $lo + 65535)
            for ($q = $lo; $q -le $lim; $q++) { $map[$q] = [string][char]($d0 + ($q - $lo)) }
        }
    }
    return $map
}

function Get-FontCmap([int]$fontObjNum) {
    $key = "O$fontObjNum"
    if ($cmaps.ContainsKey($key)) { return $cmaps[$key] }
    $cmaps[$key] = $null
    if (-not $script:objLoc.ContainsKey($fontObjNum)) { return $null }
    $dictTxt = Get-ObjHeader $fontObjNum 1500
    $tu = [regex]::Match($dictTxt, '/ToUnicode\s+(\d+)\s+0\s+R')
    if (-not $tu.Success) { return $null }
    $dec = Get-StreamDecoded ([int]$tu.Groups[1].Value)
    if ($null -eq $dec) { return $null }
    $map = Parse-CMapBytes $dec
    $cmaps[$key] = $map
    return $map
}
# ---------- 6) 逐页提取 ----------
# token：字体 / Tm(绝对定位) / Td|TD(相对定位) / T*(下一行) / TL(行距) / <hex>Tj / [...]TJ
#
# ⚠ 为什么必须跟踪 Td/TD（这是手册"参数表"能不能还原的关键）：
#   西门子手册的参数表【不是】每个单元格一个 Tm，而是一个 BT…ET 文本对象里用
#   "0 -16 Td" / "0 -19 TD" 这样逐格移动。只认 Tm 的话，整张表会被当成一段文字
#   粘在一起（"参数数据类型说明功能框：IN线圈：能流Bool…"），列就分不出来了。
#   实测：手册第 223 页 Tm 只出现 6 次，Td 出现 82 次。
$rxToken = [regex]('/([A-Za-z0-9_.+-]+)\s+([\d.]+)\s+Tf' +
    '|(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+Tm' +
    '|(-?[\d.]+)\s+(-?[\d.]+)\s+(TD|Td)(?![A-Za-z])' +
    '|(-?[\d.]+)\s+TL(?![A-Za-z])' +
    '|(T\*)' +
    '|<([0-9A-Fa-f]*)>\s*Tj' +
    '|\[(.*?)\]\s*TJ' +
    # ⚠ BT 必须捕获：BT 会把文本矩阵重置为单位矩阵（相当于光标归零）。
    #   不认 BT 的话，一页里第 2、3 个 BT…ET 文本对象的相对 Td 会从上一个对象
    #   遗留的位置继续累加 → y 一路漂到 2600（页面只有 842 高），表格全错位。
    '|(BT)(?![A-Za-z])')

function Get-PageText([int]$pageIdx) {
    # 用 Get-PageRuns 的 (x,y,文字) 片段还原页面：
    #   y 相近（阈值 3.0）的片段 = 同一"行"，按 x 升序 → 用 TAB 分隔（这样表格列分得开）
    #   y 变化 = 换行
    $runs = @(Get-PageRuns $pageIdx)
    if ($runs.Count -eq 0) { return '' }
    $sorted = @($runs | Sort-Object -Property @{ Expression = { -[double]$_.y } }, @{ Expression = { [double]$_.x } })
    $sb = New-Object Text.StringBuilder
    $lastY = [double]::NaN
    foreach ($r in $sorted) {
        $y = [double]$r.y
        if ([double]::IsNaN($lastY)) { }
        elseif ([Math]::Abs($y - $lastY) -gt 3.0) { [void]$sb.Append("`n") }
        else { [void]$sb.Append("`t") }
        [void]$sb.Append($r.text)
        $lastY = $y
    }
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# 按 (x, y) 输出文字段 —— 供"按列还原表格"用。
# PDF 里每个 Tm 就是一个文字段（表格的一个单元格），x/y 是它在页面上的位置。
# ---------------------------------------------------------------------------
function Get-PageRuns([int]$pageIdx) {
    $out = New-Object System.Collections.ArrayList
    $pn = $pages[$pageIdx]
    if (-not $script:objLoc.ContainsKey($pn)) { return @() }
    $pt = Get-ObjDictText $pn
    $pageMaps = @{}
    $fm = [regex]::Match($pt, '/Font\s*<<(.*?)>>', 'Singleline')
    if ($fm.Success) {
        foreach ($q in [regex]::Matches($fm.Groups[1].Value, '/([A-Za-z0-9_.+-]+)\s+(\d+)\s+0\s+R')) {
            $rname = $q.Groups[1].Value
            $onum = [int]$q.Groups[2].Value
            $mp = Get-FontCmap $onum
            if ($null -eq $mp) {
                $g = 0
                if ([int]::TryParse(($rname -replace '^\D+', ''), [ref]$g)) { $mp = Get-FontCmap $g }
            }
            if ($null -ne $mp) { $pageMaps[$rname] = $mp }
        }
    }
    $cms = @()
    foreach ($cm in [regex]::Matches($pt, '/Contents\s+(\d+)\s+0\s+R')) { $cms += [int]$cm.Groups[1].Value }
    if ($cms.Count -eq 0) { return @() }
    $dec = $null
    foreach ($cid in $cms) {
        $d2 = Get-StreamDecoded $cid
        if ($null -ne $d2) { if ($null -eq $dec) { $dec = $d2 } else { $dec = $dec + $d2 } }
    }
    if ($null -eq $dec) { return @() }
    $s = $L1.GetString($dec)

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $curKey = ''
    # 文本位置状态：PDF 的 y 轴向上。BT 会把文本矩阵重置为单位矩阵 → (0,0)。
    #   Tm  = 绝对定位（e,f 就是 x,y）
    #   Td  = 相对定位（在当前位置上加 dx,dy）
    #   TD  = 同 Td，并且把 dy 记成行距
    #   T*  = 回到行首、下移一个行距
    # 只有把这些都算上，手册的参数表才能一格一格分出来。
    $tx = 0.0; $ty = 0.0; $leading = 0.0; $lineX = 0.0
    $cx = 0.0; $cy = 0.0      # 当前累积片段的起点坐标
    $sb = New-Object Text.StringBuilder
    foreach ($tok in $rxToken.Matches($s)) {
        if ($tok.Groups[1].Success) { $curKey = $tok.Groups[1].Value; continue }
        # --- BT：文本矩阵重置为单位矩阵（光标归零）---
        if ($tok.Groups[16].Success) {
            if ($sb.Length -gt 0) { [void]$out.Add(@{ x = [Math]::Round($cx, 2); y = [Math]::Round($cy, 2); text = $sb.ToString() }); [void]$sb.Clear() }
            $tx = 0.0; $ty = 0.0; $lineX = 0.0; $cx = 0.0; $cy = 0.0
            continue
        }
        # --- 定位类操作符：先把已累积的片段按【移动前】的坐标吐出 ---
        if ($tok.Groups[8].Success) {
            if ($sb.Length -gt 0) { [void]$out.Add(@{ x = [Math]::Round($cx, 2); y = [Math]::Round($cy, 2); text = $sb.ToString() }); [void]$sb.Clear() }
            $tx = [double]::Parse($tok.Groups[7].Value, $inv)
            $ty = [double]::Parse($tok.Groups[8].Value, $inv)
            $lineX = $tx
            $cx = $tx; $cy = $ty
            continue
        }
        if ($tok.Groups[9].Success) {
            if ($sb.Length -gt 0) { [void]$out.Add(@{ x = [Math]::Round($cx, 2); y = [Math]::Round($cy, 2); text = $sb.ToString() }); [void]$sb.Clear() }
            $dx = [double]::Parse($tok.Groups[9].Value, $inv)
            $dy = [double]::Parse($tok.Groups[10].Value, $inv)
            if ($tok.Groups[11].Value -ceq 'TD') { $leading = -$dy }
            $tx = $tx + $dx; $ty = $ty + $dy
            if ($dx -ne 0) { $lineX = $tx }
            $cx = $tx; $cy = $ty
            continue
        }
        if ($tok.Groups[12].Success) { $leading = [double]::Parse($tok.Groups[12].Value, $inv); continue }
        if ($tok.Groups[13].Success) {
            if ($sb.Length -gt 0) { [void]$out.Add(@{ x = [Math]::Round($cx, 2); y = [Math]::Round($cy, 2); text = $sb.ToString() }); [void]$sb.Clear() }
            $tx = $lineX; $ty = $ty - $leading
            $cx = $tx; $cy = $ty
            continue
        }
        # --- 文本：同一位置上的多个 Tj（中英文字体切换）会累积成一个片段 ---
        $hex = ''
        if ($tok.Groups[14].Success) { $hex = $tok.Groups[14].Value }
        elseif ($tok.Groups[15].Success) {
            foreach ($h in [regex]::Matches($tok.Groups[15].Value, '<([0-9A-Fa-f]+)>')) { $hex += $h.Groups[1].Value }
        }
        if ($hex -eq '') { continue }
        $mp = $null
        if ($curKey -and $pageMaps.ContainsKey($curKey)) { $mp = $pageMaps[$curKey] }
        for ($i = 0; $i + 4 -le $hex.Length; $i += 4) {
            $cid = [Convert]::ToInt32($hex.Substring($i, 4), 16)
            if ($mp -and $mp.ContainsKey($cid)) { [void]$sb.Append($mp[$cid]) }
            else { [void]$sb.Append('?') }
        }
    }
    if ($sb.Length -gt 0) { [void]$out.Add(@{ x = [Math]::Round($cx, 2); y = [Math]::Round($cy, 2); text = $sb.ToString() }) }
    return @($out)
}
# 边提取边写，避免把几万页堆在内存里
$sw = New-Object IO.StreamWriter($Out, $false, (New-Object Text.UTF8Encoding($false)))
$done = 0
$fail = 0
try {
    for ($i = $From - 1; $i -lt $To -and $i -lt $pages.Count; $i += $Step) {
        $txt = ''
        try { $txt = Get-PageText $i } catch { $fail++ }
        if ($Tsv) {
            foreach ($run in (Get-PageRuns $i)) {
                $sw.WriteLine(("{0}`t{1}`t{2}`t{3}" -f ($i + 1), $run.x, $run.y, $run.text))
            }
        } elseif ($HeadChars -gt 0) {
            $one = ($txt -replace '\s+', ' ').Trim()
            if ($one.Length -gt $HeadChars) { $one = $one.Substring(0, $HeadChars) }
            $sw.WriteLine(("[{0,6}] {1}" -f ($i + 1), $one))
        } else {
            $sw.WriteLine("")
            $sw.WriteLine("########## 第 " + ($i + 1) + " 页 ##########")
            $sw.WriteLine($txt)
        }
        $done++
        if ($done % 500 -eq 0) { Write-Output ("  ... 已处理 $done 页"); $sw.Flush() }
    }
} finally {
    $sw.Flush(); $sw.Close(); $fs.Dispose()
}

Write-Output ("完成：输出 $done 页，失败 $fail 页")
Write-Output ("输出文件：" + $Out)
Write-Output 'DONE'
