# =============================================================================
#  render.ps1 —— 把块 XML 渲染成"人话"：每段接了什么
#
#  用途：生成/导出/手写的 LAD 块 XML，看一眼就知道它到底连成了什么样。
#        排错时尤其有用：TIA 报"第 N 段不符合 LAD 规则"，拿它看第 N 段。
#        纯只读，**不需要博图**。
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File render.ps1 -In <块.xml>
#    可选： -Seg 1,3,5   （只看这几段）   -Out <输出.txt>   -Raw（附带原始 FlgNet）
#
#  ⚠ 需要 UTF-8 BOM（见 参考\PowerShell避坑.md）
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$In,
    [int[]]$Seg = @(),
    [string]$Out = '',
    [switch]$Raw
)

$ErrorActionPreference = 'Stop'
$script:Lines = New-Object System.Collections.ArrayList
function W([string]$s) { [void]$script:Lines.Add($s) }

if (-not (Test-Path -LiteralPath $In)) { Write-Output ("找不到文件：" + $In); exit 1 }

$doc = New-Object System.Xml.XmlDocument
try { $doc.Load($In) } catch { Write-Output ("XML 解析失败：" + $_.Exception.Message); exit 1 }

function TxtOf($node, [string]$comp) {
    if ($null -eq $node) { return '' }
    $n = $node.SelectSingleNode('.//*[local-name()="MultilingualText" and @CompositionName="' + $comp + '"]//*[local-name()="Text"]')
    if ($n) { return $n.InnerText }
    return ''
}

# 描述一个 Parts 子节点
function Describe-Part($node) {
    $ln = $node.LocalName
    switch ($ln) {
        'Access' {
            $scope = $node.GetAttribute('Scope')
            if ($scope -eq 'LiteralConstant') {
                $ct = $node.SelectSingleNode('.//*[local-name()="ConstantType"]')
                $cv = $node.SelectSingleNode('.//*[local-name()="ConstantValue"]')
                $t = ''; $v = ''
                if ($ct) { $t = $ct.InnerText }
                if ($cv) { $v = $cv.InnerText }
                return "常量 $t $v"
            }
            $cs = $node.SelectNodes('.//*[local-name()="Component"]')
            $names = @()
            foreach ($c in $cs) { $names += $c.GetAttribute('Name') }
            return ($names -join '.')
        }
        'Part' {
            $n = $node.GetAttribute('Name')
            $v = $node.GetAttribute('Version')
            $d = $node.GetAttribute('DisabledENO')
            $s = $n
            if ($v) { $s += " v$v" }
            if ($d -eq 'true') { $s += ' [ENO关]' }
            $tvs = $node.SelectNodes('.//*[local-name()="TemplateValue"]')
            if ($tvs.Count -gt 0) {
                $a = @()
                foreach ($t in $tvs) { $a += ($t.GetAttribute('Name') + '=' + $t.InnerText) }
                $s += ' {' + ($a -join ', ') + '}'
            }
            $neg = $node.SelectSingleNode('.//*[local-name()="Negated"]')
            if ($neg) { $s += (' [取反 ' + $neg.GetAttribute('Name') + ']') }
            $inst = $node.SelectSingleNode('.//*[local-name()="Instance"]//*[local-name()="Component"]')
            if ($inst) { $s += (' 实例=' + $inst.GetAttribute('Name')) }
            return $s
        }
        default { return $ln }
    }
}

$blocks = $doc.SelectNodes('//*[local-name()="SW.Blocks.OB" or local-name()="SW.Blocks.FB" or local-name()="SW.Blocks.FC"]')
if ($blocks.Count -eq 0) {
    Write-Output '这个文件里没有 OB/FB/FC 块（可能是变量表或全局DB）。'
    exit 0
}

foreach ($blk in $blocks) {
    $bname = $blk.SelectSingleNode('.//*[local-name()="Name"]')
    $bn = ''
    if ($bname) { $bn = $bname.InnerText }
    W ('# 块 ' + $bn + '  (' + $blk.LocalName + ')')
    $bc = TxtOf $blk 'Comment'
    if ($bc) { W ('  块注释: ' + $bc) }
    W ''

    $cuList = $blk.SelectNodes('.//*[local-name()="SW.Blocks.CompileUnit"]')
    $i = 0
    foreach ($cu in $cuList) {
        $i++
        if ($Seg.Count -gt 0 -and ($Seg -notcontains $i)) { continue }
        $title = TxtOf $cu 'Title'
        $cmt = TxtOf $cu 'Comment'
        W ('## 程序段 ' + $i + '  ' + $title)
        if ($cmt) {
            foreach ($ln in ($cmt -split "`n")) { W ('   注释 | ' + $ln.TrimEnd()) }
        }

        $partsNode = $cu.SelectSingleNode('.//*[local-name()="Parts"]')
        $order = @{}
        $idx = 0
        $partList = @()
        if ($partsNode) {
            foreach ($pn in $partsNode.ChildNodes) {
                if ($pn.NodeType -ne 'Element') { continue }
                $u = $pn.GetAttribute('UId')
                $order[$u] = $idx
                $idx++
                $partList += , @{ uid = $u; desc = (Describe-Part $pn) }
            }
        }
        W ("   [部件 " + $partList.Count + " 个，按声明顺序]")
        foreach ($p in $partList) { W ("     UId " + $p.uid.PadLeft(4) + "  " + $p.desc) }

        W '   [连线]'
        foreach ($wn in $cu.SelectNodes('.//*[local-name()="Wire"]')) {
            $kids = @($wn.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })
            $segs = @()
            foreach ($k in $kids) {
                switch ($k.LocalName) {
                    'Powerrail' { $segs += '电源轨' }
                    'OpenCon' { $segs += '<空' + $k.GetAttribute('UId') + '>' }
                    'IdentCon' { $segs += ('值#' + $k.GetAttribute('UId')) }
                    'NameCon' { $segs += ($k.GetAttribute('UId') + '.' + $k.GetAttribute('Name')) }
                    default { $segs += $k.LocalName }
                }
            }
            W ('     W' + $wn.GetAttribute('UId').PadLeft(4) + ': ' + ($segs -join '  →  '))
        }
        if ($Raw) {
            W '   [原始 FlgNet]'
            $flg = $cu.SelectSingleNode('.//*[local-name()="FlgNet"]')
            if ($flg) { W ($flg.OuterXml) }
        }
        W ''
    }
}

if ($Out) {
    $enc = New-Object Text.UTF8Encoding($true)
    [IO.File]::WriteAllText($Out, ($script:Lines -join "`r`n"), $enc)
    Write-Output ('已写入：' + $Out)
} else {
    foreach ($l in $script:Lines) { Write-Output $l }
}
