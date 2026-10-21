# =============================================================================
#  audit_instructions.ps1 —— 指令库【全量体检】：库里每一条指令到底能不能用
#
#  它做两件事：
#    ① 离线：按指令库给每一条指令自动合成一段 IR（把它所有 req 输入脚都接上线），
#       拼成若干个块交给 引擎\ladc.ps1 编译 → 凡是引擎报错的指令就是"连生成都过不了"。
#    ② 真机（加 -Import）：把上面生成的块导进一个【隔离的测试工程】并编译，
#       把 TIA 的报错逐条翻回"哪条指令、错在哪"。
#
#  用法：
#    $T = '<工具包>\工具'
#    # 离线（秒级，不碰博图）
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$T\audit_instructions.ps1"
#    # 真机（分钟级；必须给一个【专门的测试工程】，脚本会删同名块、会保存）
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$T\audit_instructions.ps1" `
#        -Import -ProjFile "D:\测试\审计工程\审计工程.ap18"
#
#  产物（默认 生成输出\_指令审计\）：
#    program.json     合成的 IR（也可以当"每条指令怎么接"的参考）
#    out\*.xml        生成的块
#    report.tsv       离线结论：每条指令 OK / 报了什么
#    tia_report.tsv   真机结论（-Import 时才有）：每条指令卡在哪一步、TIA 报什么
#
#  ⚠ 必须 UTF-8 with BOM + powershell.exe（博图 Openness 白名单）
# =============================================================================
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$OutDir = '',
    # 0 = 每条指令一个块（默认，一轮全覆盖）；12 = 快速冒烟（一轮只看 12 条）
    [int]$Split = 0,
    # 跳过这些指令（逗号分隔）
    [string]$Exclude = 'JMP,JMPN,JMP_LIST,SWITCH,LABEL',
    # 只审计某一类：all / fc / fb
    [string]$Kind = 'fc',
    [switch]$Import,
    [string]$ProjFile = '',
    [switch]$SkipEngine
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }
if (-not $OutDir) { $OutDir = Join-Path $Root '生成输出\_指令审计' }
$libDir = Join-Path $Root '引擎\lib'

function Read-Json($p) { return ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json) }
function Prop($o, $n, $d) { if ($null -eq $o) { return $d }; $p = $o.PSObject.Properties[$n]; if ($p) { return $p.Value } return $d }
function Write-Utf8($path, $text) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($true)))
}

# ---- 三层指令库合并（与引擎同序）----
$merged = [ordered]@{}
foreach ($f in @('instructions_collected.json', 'instructions.json', 'instructions_manual.json')) {
    $p = Join-Path $libDir $f
    if (-not (Test-Path -LiteralPath $p)) { continue }
    $doc = Read-Json $p
    foreach ($e in $doc.instructions.PSObject.Properties) {
        if ($e.Name -like '_*') { continue }
        if ($merged.Contains($e.Name)) { continue }
        $merged[$e.Name] = $e.Value
    }
}
$resolved = @{}
function Resolve-Instr([string]$n) {
    if ($resolved.ContainsKey($n)) { return $resolved[$n] }
    if (-not $merged.Contains($n)) { return $null }
    $e = $merged[$n]
    $same = Prop $e 'sameAs' $null
    if ($same) {
        $b = Resolve-Instr $same
        if (-not $b) { throw "sameAs 指向不存在：$n -> $same" }
        $m = @{}
        foreach ($bp in $b.PSObject.Properties) { $m[$bp.Name] = $bp.Value }
        foreach ($ep in $e.PSObject.Properties) { $m[$ep.Name] = $ep.Value }
        $resolved[$n] = [pscustomobject]$m
    } else { $resolved[$n] = $e }
    return $resolved[$n]
}

# ---- 喂值用的占位变量表 ----
$tagDefs = @(
    @{ n = '位_1'; t = 'Bool' }, @{ n = '位_2'; t = 'Bool' },
    @{ n = '字节_1'; t = 'Byte' }, @{ n = '字_1'; t = 'Word' }, @{ n = '双字_1'; t = 'DWord' },
    @{ n = '整_1'; t = 'Int' }, @{ n = '整_2'; t = 'Int' }, @{ n = '双整_1'; t = 'DInt' },
    @{ n = '实_1'; t = 'Real' }, @{ n = '长实_1'; t = 'LReal' }, @{ n = '时间_1'; t = 'Time' },
    @{ n = '字符串_1'; t = 'String' }, @{ n = '字符_1'; t = 'Char' }, @{ n = '结果位'; t = 'Bool' }
)
$tagItems = New-Object System.Collections.ArrayList
$addr = 0
foreach ($d in $tagDefs) {
    [void]$tagItems.Add(@{ name = $d.n; type = $d.t; address = ('%M' + $addr); comment = '指令审计用的占位变量' })
    $addr += 4
}

$networks = New-Object System.Collections.ArrayList
$plan = New-Object System.Collections.ArrayList
foreach ($n in @($merged.Keys | Sort-Object)) {
    $lib = Resolve-Instr $n
    $pins = @(Prop $lib 'pins' @())
    # ⚠ 变量名必须叫 $instKind，不能叫 $kind —— PowerShell 变量名【大小写不敏感】，
    #   叫 $kind 会直接把参数 $Kind 覆盖掉，过滤条件就永远不成立（这个坑本工具包文档里写过）。
    $instKind = [string](Prop $lib 'kind' 'fc')
    if ($Kind -ne 'all' -and $instKind -ne $Kind) { continue }
    if ($Exclude -and (($Exclude -split ',') -contains $n)) { continue }

    $chain = Prop $lib 'chain' $null
    $chainIn = [string](Prop $chain 'in' '')
    $chainUse = [string](Prop $chain 'use' '')
    if (-not $chainUse) { $chainUse = $chainIn }
    $chainOut = [string](Prop $chain 'out' '')

    $pinObj = [ordered]@{}
    $types = [ordered]@{}
    foreach ($ps in $pins) {
        $s = [string]$ps
        $m = [regex]::Match($s, '^\s*(\S+)\s+(\S+)\s*$')
        if (-not $m.Success) { continue }
        $pn = $m.Groups[1].Value
        $spec = $m.Groups[2].Value -split ':'
        $dir = $spec[0]; $ptype = if ($spec.Count -gt 1) { $spec[1] } else { 'Bool' }
        $flag = if ($spec.Count -gt 2) { $spec[2] } else { '' }
        if ($dir -eq 'out') { continue }
        if ($flag -ne 'req') { continue }
        if ($pn -ceq $chainUse) { continue }   # 这个脚由上游条件接进来
        if ($pn -ceq $chainIn) { continue }    # 这个脚自己挂电源轨
        switch -Regex ($ptype) {
            '^Bool$' { $pinObj[$pn] = $true }
            '^(Real|LReal)$' { $pinObj[$pn] = 1.0 }
            '^(String|WString)$' { $pinObj[$pn] = 'ABC' }
            '^Time$' { $pinObj[$pn] = 'T#1S'; $types['time_type'] = 'Time' }
            '^TO_' { $pinObj[$pn] = '轴_1' }
            # Any/Variant 不能喂字面量（TIA: The value '1' cannot be set for the parameter of the type 'Variant'）
            '^(Any|Variant)$' { $pinObj[$pn] = '整_1' }
            '^(Byte|Word|DWord|LWord|USInt|UInt|UDInt|SInt|Int|DInt|LInt|Char)$' { $pinObj[$pn] = 1 }
            default { $pinObj[$pn] = '整_1' }
        }
    }

    $box = [ordered]@{ box = $n }
    if ($instKind -eq 'fb') { $box['instance'] = ('审计_' + $n + '_DB') }
    if ($pinObj.Count -gt 0) { $box['pins'] = $pinObj }
    if ($types.Count -gt 0) { $box['types'] = $types }

    # 前面垫一个触点（真实用法）：chain.use 与 chain.in 不同的指令，条件要接到 use 那个脚
    $coilList = @()
    if ($chainOut) { $coilList = @(@{ operand = '结果位'; type = 'normal' }) }
    [void]$networks.Add(@{
            title   = $n
            comment = ('指令库体检：' + $n)
            rungs   = @(@{ series = @(@{ contact = '位_1' }, $box); coils = @($coilList) })
        })
    [void]$plan.Add(@{ name = $n; kind = $instKind })
}

# ---- 组块（一条指令一个块；见下面 Split 的说明）----
# ⚠ 同时记下【每条指令落在哪个块的第几段】。
#   为什么必须记：TIA 导入一个块时，遇到第一个出错的段就整体中止 —— 
#   同一个块里【排在错误段后面】的指令其实【根本没被验证到】。
#   不记这个的话，工具会把它们全报成 OK，变成"报喜不报忧"（本工具 2026-10-10 修）。
#
# ⚠ Split 怎么取（2026-10-10 修过一次，很重要）：
#   · -Split 12 → 一个块十几段，第一段错就把后面十几条挡住
#     ⇒ 实测：156 条里只有 15 条真正验证到，141 条"没验证到"，而且要来回十几轮。
#   · -Split 0（默认）→ 【每条指令一个块】：整块通过 = 这条好的；只在自己那一段错 = 这条坏的
#     ⇒ 一轮就给出完整、无歧义的结果。156 次 Import 在同一个 TIA 会话里跑完，比来回 12 轮还快。
$blocks = New-Object System.Collections.ArrayList
$blockOf = @{}          # 指令名 → @{ block; pos }
$total = $networks.Count
if ($total -eq 0) { throw '没有可审计的指令（检查 -Kind / -Exclude）' }
$per = $null
if ($Split -le 0) { $per = 1 } else { $per = [math]::Ceiling($total / [math]::Max(1, $Split)) }
$nBlocks = [math]::Ceiling($total / $per)
for ($bi = 0; $bi -lt $nBlocks; $bi++) {
    $s = $bi * $per
    if ($s -ge $total) { break }
    $e = [math]::Min($s + $per, $total) - 1
    $bname = 'AUD' + ('{0:d3}' -f ($bi + 1))
    for ($k = $s; $k -le $e; $k++) { $blockOf[$plan[$k].name] = @{ block = $bname; pos = ($k - $s) } }
    [void]$blocks.Add(@{
            name     = $bname
            type     = 'FC'
            number   = (300 + $bi)
            comment  = ('指令库体检切片 ' + ($bi + 1))
            networks = @($networks[$s..$e])
        })
}

$program = [ordered]@{
    tags   = @{ tableName = '默认变量表'; items = @($tagItems) }
    blocks = @($blocks)
}
if (-not (Test-Path -LiteralPath $OutDir)) { [void](New-Item -ItemType Directory -Path $OutDir -Force) }
$irPath = Join-Path $OutDir 'program.json'
[IO.File]::WriteAllText($irPath, ($program | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding($false)))
Write-Host ("IR：$irPath   指令 $total 条 → 块 $($blocks.Count) 个")

if ($SkipEngine) { return }

# ---- ① 离线：引擎编译 ----
# ⚠ 生成前必须【清空 out 目录】：否则上一轮的块 XML 会残留，
#   查"某条指令在哪个块里"时可能命中陈旧文件（2026-10-10 实测踩到，白导了一次）。
$outXml = Join-Path $OutDir 'out'
if (Test-Path -LiteralPath $outXml) { Remove-Item -LiteralPath $outXml -Recurse -Force }
$log = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root '引擎\ladc.ps1') -In $irPath -OutDir $outXml 2>&1
$rc = $LASTEXITCODE
Write-Utf8 (Join-Path $OutDir 'engine.log') (@($log | ForEach-Object { [string]$_ }) -join "`r`n")
Write-Host ("引擎退出码 = $rc")

$errByNet = @{}
foreach ($line in @($log)) {
    $s = [string]$line
    if ($s -match '^!?\s*第\s*(\d+)\s*段「([^」]*)」[:：]?\s*(.*)$') { $errByNet[$Matches[2]] = $Matches[3] }
}
$rows = New-Object System.Collections.ArrayList
foreach ($p in $plan) {
    $e = ''
    if ($errByNet.ContainsKey($p.name)) { $e = $errByNet[$p.name] }
    $bo = $blockOf[$p.name]
    [void]$rows.Add([pscustomobject]@{
            name   = $p.name
            kind   = $p.kind
            block  = $(if ($bo) { $bo.block } else { '' })
            pos    = $(if ($bo) { $bo.pos } else { -1 })
            status = $(if ($e) { 'ENGINE_FAIL' } else { 'OK' })
            msg    = $e
        })
}
$lines = @("name`tkind`toffline_status`toffline_msg")
foreach ($r in $rows) { $lines += (($r.name, $r.kind, $r.status, ($r.msg -replace "`r?`n", ' ')) -join "`t") }
Write-Utf8 (Join-Path $OutDir 'report.tsv') ($lines -join "`r`n")
$bad = @($rows | Where-Object { $_.status -ne 'OK' })
Write-Host ("离线：OK " + ($rows.Count - $bad.Count) + " / " + $rows.Count)
foreach ($r in $bad) { Write-Host ("  [生成失败] " + $r.name + " —— " + $r.msg) }

if (-not $Import) {
    Write-Host ''
    Write-Host '（想看真机能不能导进去，加 -Import -ProjFile <一个专门的测试工程.ap18>）'
    Write-Host 'audit_instructions.ps1 DONE'
    return
}

# ---- ② 真机：导入 + 归因 ----
if (-not $ProjFile -or -not (Test-Path -LiteralPath $ProjFile)) { throw ('-Import 需要 -ProjFile 指向一个已存在的测试工程（.ap18）。收到：' + $ProjFile) }
. (Join-Path $Root '工具\tia_common.ps1')
Assert-WindowsPowerShell
$profilePath = Join-Path $Root '配置\profile.json'
$profile = [IO.File]::ReadAllText($profilePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$libSub = 'V' + ([regex]::Match([string]$profile.tia.publicApiSubPath.lib, 'V(\d+)').Groups[1].Value)
$null = Import-Openness -ProfilePath $profilePath -OpennessVersion ([string]$profile.tia.opennessVersion) -LibSubDir $libSub

$tia = New-Object Siemens.Engineering.TiaPortal([Siemens.Engineering.TiaPortalMode]::WithoutUserInterface)
$proj = $tia.Projects.Open((New-Object System.IO.FileInfo($ProjFile)))
$plc = Get-PlcSoftwareFromProject $proj
if (-not $plc) { throw '这个工程里没有 PLC（CPU）。请用一个带 CPU 的测试工程。' }
Write-Host ('真机：工程=' + $proj.Name + '  PLC=' + $plc.Name)

$tiaResult = @{}       # 指令名 → 报错原文（只有【真正卡住】的那条）
$blockOutcome = @{}    # 块名 → @{ ok; failPos; failName; msg }
foreach ($b in $blocks) {
    $xf = Join-Path $outXml ($b.name + '.xml')
    if (-not (Test-Path -LiteralPath $xf)) { continue }
    $old = Find-Block $plc $b.name
    if ($old) { try { $old.Delete() } catch { } }
    $msg = ''
    try {
        $null = $plc.BlockGroup.Blocks.Import((New-Object System.IO.FileInfo($xf)), [Siemens.Engineering.ImportOptions]::Override)
        Write-Host ('  ' + $b.name + '  导入 OK')
        $blockOutcome[$b.name] = @{ ok = $true; failPos = -1; failName = ''; msg = '' }
        continue
    } catch {
        $e = $_.Exception; $i = 0
        while ($e -and $i -lt 6) { $msg += (($e.Message -replace "`r?`n", ' ')) + ' >> '; $e = $e.InnerException; $i++ }
        Write-Host ('  ' + $b.name + '  导入失败')
    }

    # 报错里的行号 → 这个块里【第几段】出的错（0-based）
    $txt = [IO.File]::ReadAllText($xf, [Text.Encoding]::UTF8)
    $lines = $txt -split "`r?`n"
    $failPos = -1; $failName = ''
    $mm = [regex]::Match($msg, "CompileUnit' object with Simatic ML ID '[^']*' at line number (\d+)")
    if ($mm.Success) {
        $ln = [int]$mm.Groups[1].Value
        $cnt = 0
        for ($i = 0; $i -lt [math]::Min($ln, $lines.Count); $i++) { if ($lines[$i] -match '<SW\.Blocks\.CompileUnit') { $cnt++ } }
        $failPos = $cnt - 1
        $cu = -1
        for ($i = [math]::Min($ln - 1, $lines.Count - 1); $i -ge 0; $i--) { if ($lines[$i] -match '<SW\.Blocks\.CompileUnit') { $cu = $i; break } }
        if ($cu -ge 0) {
            $en = $cu
            for ($i = $cu + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '</SW\.Blocks\.CompileUnit>') { $en = $i; break } }
            $seg = ($lines[$cu..$en] -join "`n")
            $t = [regex]::Match($seg, 'CompositionName="Title"><ObjectList>\s*<MultilingualTextItem[^>]*><AttributeList>\s*<Culture>[^<]*</Culture>\s*<Text>([^<]*)</Text>')
            if ($t.Success) { $failName = $t.Groups[1].Value }
        }
    }
    $tail = [regex]::Match($msg, "CompileUnitComposition'\.\s*(.*)$")
    $short = if ($tail.Success) { $tail.Groups[1].Value } else { $msg }
    if ($failName) { $tiaResult[$failName] = $short }
    $blockOutcome[$b.name] = @{ ok = $false; failPos = $failPos; failName = $failName; msg = $short }
}
$proj.Save()
try { $proj.Close() } catch { }
$tia.Dispose()

$lines2 = @("name`tkind`toffline_status`ttia_status`tia_msg")
$cntOk = 0; $cntFail = 0; $cntUnchecked = 0
foreach ($r in $rows) {
    $st = ''; $tv = ''
    if ($r.status -ne 'OK') { $st = 'ENGINE_FAIL' }
    elseif (-not $blockOutcome.ContainsKey($r.block)) { $st = 'NOT_RUN' }
    else {
        $o = $blockOutcome[$r.block]
        if ($o.ok) { $st = 'OK' }
        elseif ($o.failPos -lt 0) { $st = 'NOT_CHECKED'; $tv = $o.msg }
        elseif ($r.pos -lt $o.failPos) { $st = 'OK' }
        elseif ($r.pos -eq $o.failPos) { $st = 'TIA_FAIL'; $tv = $o.msg }
        else { $st = 'NOT_CHECKED' }
    }
    switch ($st) { 'OK' { $cntOk++ } 'TIA_FAIL' { $cntFail++ } 'NOT_CHECKED' { $cntUnchecked++ } }
    $lines2 += (($r.name, $r.kind, $r.status, $st, ($tv -replace "`r?`n", ' ')) -join "`t")
}
Write-Utf8 (Join-Path $OutDir 'tia_report.tsv') ($lines2 -join "`r`n")

Write-Host ''
Write-Host '--- 真机结论 ---'
Write-Host ("  ✅ 真机验证通过          : $cntOk 条")
Write-Host ("  ❌ 真机卡住（要修的）    : $cntFail 条")
Write-Host ("  ⚠ 没验证到（同块更早的段卡住了）: $cntUnchecked 条")
Write-Host ''
Write-Host '--- 卡住的指令（TIA 原话）---'
foreach ($k in ($tiaResult.Keys | Sort-Object)) {
    $m = $tiaResult[$k]
    if ($m.Length -gt 200) { $m = $m.Substring(0, 200) + '…' }
    Write-Host ("  " + $k + " : " + $m)
}
Write-Host ''
Write-Host ('汇总：' + (Join-Path $OutDir 'tia_report.tsv'))
Write-Host 'audit_instructions.ps1 DONE'
