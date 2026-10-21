# =============================================================================
#  lint.ps1 —— 独立的 LAD 块 XML 结构自检器（不需要博图）
#
#  用途：对【任何】LAD 块 XML 跑 10 项结构检查 —— 引擎生成的、博图导出的、
#        或者你手写的都行。把问题定位到【第几段 + 哪个 UId】。
#        ⚠ 它查的是"结构"，查不到"语义"（哪些只能靠引擎/人工，见 参考\报错速查表.md）
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File lint.ps1 -In <文件|通配符|目录>
#    可选： -Quiet（只打印小结）
#
#  退出码：0 = 全过；1 = 有问题
#
#  10 项检查：
#    1  XML 可解析                      6  没有空 <Component Name="">
#    2  文档内 ID 全局唯一               7  连线引用的 UId 都已声明
#    3  每段恰好 1 根 <Powerrail/>       8  没有"声明了却没被任何连线引用"的部件
#    4  UId 唯一、且是十进制整数          9  纯 NameCon 线的引用顺序 vs <Parts> 声明顺序（铁律 6）
#    5  <Parts> 顶层元素按 UId 升序      10  同一段里同一指令是否超出 netLimit（铁律 8 粗查）
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$In,
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
$script:Prob = 0
$script:Files = 0
$script:Good = 0

function Bad([string]$s) { $script:Prob++; Write-Output ('      X ' + $s) }

# 收集文件
#
# ⚠ 目录模式【跳过 `_backup`】（以及任何以 `_` 开头的子目录）：
#   那个目录是 deploy.ps1 备份下来的【别人工程里的旧块】（可能根本不是本引擎生成的，
#   段落数、命名风格都不一样）。真机验证时踩过：跑过 deploy 之后再跑 build，
#   lint 递归进 _backup，把用户工程里那个 18 段的 Main 当成本次产物去检查，
#   于是 build.ps1 直接 FAIL —— 而真正要检查的产物其实是好的。
$targets = New-Object System.Collections.ArrayList
if (Test-Path -LiteralPath $In -PathType Container) {
    foreach ($f in (Get-ChildItem -LiteralPath $In -Recurse -File -Filter '*.xml' -ErrorAction SilentlyContinue)) {
        $rel = $f.FullName.Substring((Resolve-Path -LiteralPath $In).Path.Length).TrimStart('\', '/')
        $top = ($rel -split '[\\/]')[0]
        if ($top -like '_*') { continue }     # 跳过 _backup 之类的工具目录
        [void]$targets.Add($f.FullName)
    }
} elseif ((Test-Path -LiteralPath $In -PathType Leaf)) {
    [void]$targets.Add((Resolve-Path -LiteralPath $In).Path)
} else {
    foreach ($f in (Get-Item -Path $In -ErrorAction SilentlyContinue)) { if (-not $f.PSIsContainer) { [void]$targets.Add($f.FullName) } }
}
if ($targets.Count -eq 0) { Write-Output ('没有匹配到文件：' + $In); exit 1 }

foreach ($file in ($targets | Sort-Object)) {
    $leaf = Split-Path -Leaf $file
    $script:Files++
    $before = $script:Prob

    $doc = New-Object System.Xml.XmlDocument
    try { $doc.Load($file) }
    catch { Bad ('XML 解析失败：' + $_.Exception.Message); Write-Output ('  ==> ' + $leaf + '  有问题'); continue }

    # 只检查 LAD 块；变量表/DB 只验 XML
    $cuNodes = $doc.SelectNodes('//*[local-name()="SW.Blocks.CompileUnit"]')
    if ($cuNodes.Count -eq 0) {
        if (-not $Quiet) { Write-Output ('  -- ' + $leaf + '  (不是 LAD 块，只验 XML)') }
        $script:Good++
        continue
    }

    $txt = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)

    # 2) ID 全局唯一
    $ids = [regex]::Matches($txt, '(?<=[^A-Za-z])ID="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
    $dup = $ids | Group-Object | Where-Object { $_.Count -gt 1 }
    if ($dup) { Bad ('ID 重复：' + (($dup | ForEach-Object { $_.Name }) -join ', ')) }

    # 6) 空 Component
    $empty = ([regex]::Matches($txt, '<Component Name=""\s*/>')).Count
    if ($empty -gt 0) { Bad ("有空 <Component Name=`"`"> $empty 处（多半是符号名拼错或 IR 里漏了值）") }
    if ($txt -match 'System\.Collections') { Bad 'XML 里混进了 System.Collections（变量名撞车，把哈希表当字符串了）' }

    $n = 0
    foreach ($cu in $cuNodes) {
        $n++
        $tn = $cu.SelectSingleNode('.//*[local-name()="MultilingualText" and @CompositionName="Title"]//*[local-name()="Text"]')
        $ti = '?'
        if ($tn) { $ti = $tn.InnerText }

        $partsNode = $cu.SelectSingleNode('.//*[local-name()="Parts"]')
        $hasPart = $false
        if ($partsNode) { foreach ($pn in $partsNode.ChildNodes) { if ($pn.NodeType -eq 'Element') { $hasPart = $true; break } } }
        if (-not $hasPart) { Bad ("段 $n「$ti」：一个部件都没有（这一段是空的，导入会失败）"); continue }

        # 3) 电源轨
        $rails = $cu.SelectNodes('.//*[local-name()="Powerrail"]').Count
        if ($rails -ne 1) { Bad ("段 $n「$ti」：电源轨有 $rails 根（必须恰好 1 根，铁律 3）") }

        # 4) + 5) Parts
        $decl = @{}; $di = 0; $defs = @(); $prevU = -1; $orderBad = $false
        foreach ($pn in $partsNode.ChildNodes) {
            if ($pn.NodeType -ne 'Element') { continue }
            if (-not $pn.HasAttribute('UId')) { continue }
            $raw = $pn.GetAttribute('UId')
            if ($raw -notmatch '^\d+$') { Bad ("段 $n「$ti」：UId '$raw' 不是十进制整数（铁律 1）"); continue }
            $u = [int]$raw
            if ($decl.ContainsKey($u)) { Bad ("段 $n「$ti」：部件 UId $u 重复") }
            if ($u -lt $prevU) { $orderBad = $true }
            $prevU = $u
            $decl[$u] = $di; $di++
            $defs += $u
        }
        if ($orderBad) { Bad ("段 $n「$ti」：<Parts> 顶层元素没有按 UId 升序排（铁律 5）—— 这是'该程序段不符合 LAD 规则'最常见的原因") }

        # 7) 引用已声明 + 8) 孤儿部件
        $used = @{}
        foreach ($rn in $cu.SelectNodes('.//*[local-name()="Wires"]//*[@UId]')) {
            if ($rn.LocalName -eq 'NameCon' -or $rn.LocalName -eq 'IdentCon') {
                $u = [int]$rn.GetAttribute('UId')
                $used[$u] = $true
                if (-not $decl.ContainsKey($u)) { Bad ("段 $n「$ti」：连线引用了没声明的 UId $u（IdentCon/NameCon 指向的空气部件）") }
            }
        }
        $miss = @($defs | Where-Object { -not $used.ContainsKey($_) })
        if ($miss.Count -gt 0) {
            Bad ("段 $n「$ti」：有 $($miss.Count) 个部件没被任何连线引用（UId: $($miss -join ', ')）—— 多半是漏写了线")
        }

        # 9) 纯 NameCon 线的引用顺序
        foreach ($w in $cu.SelectNodes('.//*[local-name()="Wire"]')) {
            $kids = @($w.ChildNodes | Where-Object { $_.NodeType -eq 'Element' })
            if ($kids.Count -lt 3) { continue }
            if (@($kids | Where-Object { $_.LocalName -ne 'NameCon' }).Count -gt 0) { continue }
            $p = -1; $bad = $false; $seq = @()
            foreach ($k in $kids) {
                $u = [int]$k.GetAttribute('UId')
                $seq += ("$u@" + $(if ($decl.ContainsKey($u)) { $decl[$u] } else { '?' }))
                if ($decl.ContainsKey($u) -and $decl[$u] -lt $p) { $bad = $true }
                if ($decl.ContainsKey($u)) { $p = $decl[$u] }
            }
            if ($bad) { Bad ("段 $n「$ti」：一根线里的引用顺序跟 <Parts> 声明顺序不一致（铁律 6）→ " + ($seq -join ' -> ')) }
        }

        # 10) 粗查铁律 8：同一段里同名 Part 出现次数（只对已知"引脚多"的指令告警）
        $heavy = @('MC_Power', 'MC_Home', 'MC_MoveRelative', 'MC_MoveAbsolute', 'MC_Reset', 'MC_Halt', 'MC_MoveVelocity')
        foreach ($h in $heavy) {
            $cnt = $cu.SelectNodes('.//*[local-name()="Part" and @Name="' + $h + '"]').Count
            if ($cnt -gt 1) { Bad ("段 $n「$ti」：'$h' 在同一段里出现 $cnt 次（铁律 8：一个程序段只放一个引脚很多的块）") }
        }
    }

    if ($script:Prob -eq $before) {
        $script:Good++
        if (-not $Quiet) { Write-Output ('  OK  ' + $leaf + '  (' + $cuNodes.Count + ' 段)') }
    } else {
        Write-Output ('  ==> ' + $leaf + '  有问题（' + ($script:Prob - $before) + ' 处）')
    }
}

Write-Output ''
Write-Output ('检查了 ' + $script:Files + ' 个文件，' + $script:Good + ' 个通过，共 ' + $script:Prob + ' 处问题。')
if ($script:Prob -gt 0) {
    Write-Output 'FAIL —— 结构有问题，别导入。对照 参考\报错速查表.md 改。'
    exit 1
}
Write-Output 'DONE —— 结构自检全部通过。'
Write-Output ''
Write-Output '⚠ 提醒：结构过了不等于一定能导进去。下面这些【语义】规则本检查器查不到：'
Write-Output '  · "这些元素必须根据电流进行排序"（铁律 7：一条支路的线要连续写）'
Write-Output '  · 必需输入脚真的要接东西（MC_Reset.Restart 最容易漏）'
Write-Output '  · 一个 MC 框一个独立背景 DB（铁律 11）'
Write-Output '  · 一块一块导入不要往已有 XML 追加程序段（铁律 13）'
Write-Output '  用引擎（引擎\ladc.ps1）生成的话，前三条已由引擎保证。'
exit 0
