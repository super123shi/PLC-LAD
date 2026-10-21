# =============================================================================
#  selftest.ps1 —— 一键回归（欠账 E）
#
#  用途：把所有示例样例跑一遍，跟一份【基线签名】比对，任何一处接线/接口/段数
#        的变化都会被指出来。改 ladc.ps1 之后跑这一条就够了，不用手工跑 6 个样例。
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File selftest.ps1
#        默认：跑全部样例，跟 配置\selftest_baseline.json 比对。
#
#    powershell.exe ... -File selftest.ps1 -UpdateBaseline
#        把当前结果写成新基线（【只在确认改动是有意的之后】才用）。
#
#    powershell.exe ... -File selftest.ps1 -Case 双轴往复
#        只跑名字里含"双轴往复"的样例。
#
#    powershell.exe ... -File selftest.ps1 -ShowDiff
#        差异时把两边的规范化网络文本打出来（很长，排错用）。
#
#  退出码：0 = 全部与基线一致；1 = 有不一致或样例自身失败/该失败却成功了
#
#  ⚠ 必须用 powershell.exe，不要用 pwsh。
#  ⚠ 本文件必须存成 UTF-8 with BOM。
# =============================================================================

[CmdletBinding()]
param(
    [switch]$UpdateBaseline,
    [string]$Case = '',
    [switch]$ShowDiff,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ToolDir
$Engine = Join-Path $PkgRoot '引擎\ladc.ps1'
$Lint = Join-Path $ToolDir 'lint.ps1'
$ExDir = Join-Path $PkgRoot '示例'
$OutRoot = Join-Path $PkgRoot '生成输出\_selftest'
$BaselinePath = Join-Path $PkgRoot '配置\selftest_baseline.json'

# ---------------------------------------------------------------------------
# 样例清单：yes = 必须生成成功；no = 必须被引擎拦下（负样本）
# ---------------------------------------------------------------------------
$CASES = @(
    @{ name = '01_最小样板_起保停';     json = '01_最小样板_起保停\program.json';     expect = 'yes'; note = '3 段 —— 教「小项目该多小」（AGENTS.md §9.2）' }
    @{ name = '02_周期性时序_交通灯';   json = '02_周期性时序_交通灯\program.json';   expect = 'yes'; note = '13 段 / 1 个 TON —— 教 S2 秒脉冲+区间、S4 取反线圈' }
    @{ name = '双轴往复';   json = '双轴往复\program.json';            expect = 'yes'; note = '16 段状态机，护身符（段数是工艺要来的，别当小项目标杆）' }
    @{ name = '引擎自检';   json = '_引擎自检\program.json';           expect = 'yes'; note = '各类节点覆盖' }
    @{ name = '带FBFC';     json = '_引擎自检\带FBFC.json';            expect = 'yes'; note = 'FB/FC/变量表/接口段' }
    @{ name = 'eno验证';    json = '_引擎自检\eno验证.json';           expect = 'yes'; note = 'eno/DisabledENO' }
    @{ name = '指令覆盖';   json = '_指令覆盖\program.json';           expect = 'yes'; note = '手册层指令' }
    @{ name = '定时器计数器'; json = '_指令覆盖\定时器计数器.json';   expect = 'yes'; note = 'IEC 定时器/计数器（真机 0 错 0 警）' }
    @{ name = '负样本';     json = '_引擎自检\负样本.json';            expect = 'no';  note = '必须被拦下' }
)

if (Test-Path -LiteralPath (Join-Path $ExDir '_引擎自检\数组结构.json')) {
    $CASES += @{ name = '数组结构'; json = '_引擎自检\数组结构.json'; expect = 'yes'; note = '数组/STRUCT/下标访问（欠账 A）' }
}
if (Test-Path -LiteralPath (Join-Path $ExDir '_引擎自检\数组结构负样本.json')) {
    $CASES += @{ name = '数组结构负样本'; json = '_引擎自检\数组结构负样本.json'; expect = 'no'; note = '数组/结构写错必须被拦下（欠账 A）' }
}
if (Test-Path -LiteralPath (Join-Path $ExDir '_引擎自检\结构接口FB.json')) {
    $CASES += @{ name = '结构接口FB'; json = '_引擎自检\结构接口FB.json'; expect = 'yes'; note = 'FB 接口里的结构/数组 + 局部作用域（欠账 A）' }
}
if (Test-Path -LiteralPath (Join-Path $ExDir '_引擎自检\跳转未支持.json')) {
    $CASES += @{ name = '跳转未支持'; json = '_引擎自检\跳转未支持.json'; expect = 'no'; note = 'JMP 必须被拦住、不许凭空生成（欠账 C）' }
}

if ($Case) { $CASES = @($CASES | Where-Object { $_.name -like ('*' + $Case + '*') }) }
if ($CASES.Count -eq 0) { Write-Output ('FAIL 没有匹配的样例（-Case ' + $Case + '）'); exit 1 }

# ---------------------------------------------------------------------------
# 工具函数
# ---------------------------------------------------------------------------
function Get-Sha16([string]$s) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $b = [Text.Encoding]::UTF8.GetBytes($s)
        return ([BitConverter]::ToString($sha.ComputeHash($b)) -replace '-', '').Substring(0, 16)
    } finally { $sha.Dispose() }
}

# 把一段 XML 规范化成"跟空白无关"的稳定文本：
# 去掉 xmlns（引擎每段都写，比对时没意义）、压掉标签之间的空白。
function Get-Norm([string]$xml) {
    if (-not $xml) { return '' }
    $t = $xml -replace '\sxmlns="[^"]*"', ''
    $t = $t -replace '\sxmlns:[A-Za-z0-9]+="[^"]*"', ''
    $t = $t -replace '>\s+<', '><'
    return $t.Trim()
}

# 采样一个生成目录 → 结构化签名
#   { files = { <文件名> = { kind; units = <段数>; unitSigs = @(...); iface = <接口哈希> } } }
function Get-OutSignature([string]$dir) {
    # ⚠ 必须用 PSCustomObject 装 files，不能用 [ordered]@{}：
    #   OrderedDictionary 是 .NET 类型，对它取 PSObject.Properties 枚举出来的是
    #   Count/Keys/Values 这些【.NET 属性】而不是你的键 → 比对时会误报"多了文件 Count"。
    $sig = New-Object PSObject
    Add-Member -InputObject $sig -NotePropertyName 'files' -NotePropertyValue (New-Object PSObject)
    if (-not (Test-Path -LiteralPath $dir)) { return $sig }
    foreach ($f in (Get-ChildItem -LiteralPath $dir -File | Sort-Object Name)) {
        if ($f.Extension -ne '.xml') { continue }
        $raw = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
        $entry = New-Object PSObject
        Add-Member -InputObject $entry -NotePropertyName 'units' -NotePropertyValue 0
        Add-Member -InputObject $entry -NotePropertyName 'unitSigs' -NotePropertyValue @()
        Add-Member -InputObject $entry -NotePropertyName 'iface' -NotePropertyValue ''

        # 接口段（欠账 A 会改这里，所以要进签名）
        $mi = [regex]::Match($raw, '<Interface>.*?</Interface>', 'Singleline')
        if ($mi.Success) { $entry.iface = (Get-Sha16 (Get-Norm $mi.Value)) }

        # 每个程序段的 FlgNet（部件 + 连线）单独一个哈希 → 报错能指到第几段
        $sigs = New-Object System.Collections.ArrayList
        foreach ($m in [regex]::Matches($raw, '<FlgNet\b.*?</FlgNet>', 'Singleline')) {
            [void]$sigs.Add((Get-Sha16 (Get-Norm $m.Value)))
        }
        $entry.units = $sigs.Count
        $entry.unitSigs = @($sigs)
        # PSCustomObject 不能靠 $obj[$key] = $v 加新键，必须 Add-Member
        Add-Member -InputObject $sig.files -NotePropertyName $f.Name -NotePropertyValue $entry
    }
    return $sig
}

function Read-JsonUtf8([string]$p) {
    return ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json)
}

# ---------------------------------------------------------------------------
# 跑一遍
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $Engine)) { Write-Output ('FAIL 找不到引擎：' + $Engine); exit 1 }
if (Test-Path -LiteralPath $OutRoot) { Remove-Item -LiteralPath $OutRoot -Recurse -Force -ErrorAction SilentlyContinue }
[void](New-Item -ItemType Directory -Path $OutRoot -Force)

$results = [ordered]@{}
$fail = 0

Write-Output '=== selftest.ps1 一键回归 ==='
Write-Output ('样例 ' + $CASES.Count + ' 个    基线：' + $BaselinePath)
Write-Output ''

foreach ($c in $CASES) {
    $jsonPath = Join-Path $ExDir $c.json
    $outDir = Join-Path $OutRoot $c.name
    Write-Output ('--- ' + $c.name + '  (' + $c.json + ')  ' + $c.note)

    if (-not (Test-Path -LiteralPath $jsonPath)) {
        Write-Output '    FAIL 样例文件不存在'
        $fail++
        $results[$c.name] = [ordered]@{ expect = $c.expect; rc = -1; missing = $true }
        continue
    }

    # 1) 编译
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Engine,
              '-In', $jsonPath, '-OutDir', $outDir, '-Quiet')
    $output = & powershell.exe @argv 2>&1
    $rc = $LASTEXITCODE
    $text = ($output | Out-String)

    $gotPass = ($rc -eq 0)
    $wantPass = ($c.expect -eq 'yes')
    $ok = ($gotPass -eq $wantPass)
    if (-not $ok) { $fail++ }

    if ($wantPass) {
        Write-Output ('    编译：rc=' + $rc + '  ' + $(if ($gotPass) { 'OK' } else { 'FAIL（该成功却失败了）' }))
    } else {
        Write-Output ('    编译：rc=' + $rc + '  ' + $(if ($gotPass) { 'FAIL（负样本居然通过了！）' } else { 'OK（按预期被拦下）' }))
    }
    # 负样本要能看到"拦下来的理由"
    if (-not $wantPass) {
        $nErr = ([regex]::Matches($text, '(?m)^\s+X ')).Count
        Write-Output ('    拦下的错误条数：' + $nErr)
    } else {
        $nWarn = ([regex]::Matches($text, '(?m)^\s+! ')).Count
        if ($nWarn -gt 0) { Write-Output ('    警告 ' + $nWarn + ' 条（未实测指令之类，不算失败）') }
    }

    # 2) 成功的再跑独立复检
    if ($gotPass -and (Test-Path -LiteralPath $Lint)) {
        $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Lint -In $outDir -Quiet 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Output '    lint：FAIL 独立复检没过'
            $fail++
        } else {
            Write-Output '    lint：OK'
        }
    }

    # 3) 签名
    $sig = Get-OutSignature $outDir
    $results[$c.name] = [ordered]@{ expect = $c.expect; rc = $rc; sig = $sig }
}

# ---------------------------------------------------------------------------
# 与基线比对
# ---------------------------------------------------------------------------
Write-Output ''
Write-Output '--- 与基线比对 ---'

if ($UpdateBaseline) {
    $doc = [ordered]@{
        '_说明'  = 'selftest.ps1 的基线签名。改了引擎【确认无误】之后用 -UpdateBaseline 刷新。别手改。'
        '_生成时间' = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        cases    = $results
    }
    $json = $doc | ConvertTo-Json -Depth 12
    [IO.File]::WriteAllText($BaselinePath, $json, (New-Object Text.UTF8Encoding($false)))
    Write-Output ('已写入新基线：' + $BaselinePath)
    if ($fail -gt 0) { Write-Output ('⚠ 注意：本次仍有 ' + $fail + ' 项不达标（见上），基线已连同现状一起写入。') }
    Write-Output 'selftest.ps1 DONE'
    if ($fail -gt 0) { exit 1 }
    exit 0
}

if (-not (Test-Path -LiteralPath $BaselinePath)) {
    Write-Output '没有基线文件。→ 先确认当前结果正确，再跑一次 -UpdateBaseline 建立基线。'
    Write-Output ''
    Write-Output 'selftest.ps1 FAIL（缺基线）'
    exit 1
}

$base = Read-JsonUtf8 $BaselinePath
$diffs = 0

foreach ($c in $CASES) {
    $bn = $c.name
    $cur = $results[$bn]
    $bp = $base.cases.PSObject.Properties[$bn]
    if (-not $bp) { Write-Output ('  [新增] ' + $bn + '：基线里没有这个样例（要 -UpdateBaseline 收进去）'); $diffs++; continue }
    $b = $bp.Value

    if ($b.missing -and $cur.missing) { Write-Output ('  [跳过] ' + $bn); continue }
    if ([int]$b.rc -ne [int]$cur.rc) {
        Write-Output ('  [变了] ' + $bn + '：退出码 ' + $b.rc + ' → ' + $cur.rc)
        $diffs++
        continue
    }

    $bFiles = @($b.sig.files.PSObject.Properties | ForEach-Object { $_.Name })
    $cFiles = @($cur.sig.files.PSObject.Properties | ForEach-Object { $_.Name })
    $lost = @($bFiles | Where-Object { $cFiles -notcontains $_ })
    $new = @($cFiles | Where-Object { $bFiles -notcontains $_ })
    $caseDiff = 0
    if ($lost.Count -gt 0) { Write-Output ('  [变了] ' + $bn + '：少了文件 ' + ($lost -join ', ')); $caseDiff++ }
    if ($new.Count -gt 0) { Write-Output ('  [变了] ' + $bn + '：多了文件 ' + ($new -join ', ')); $caseDiff++ }

    foreach ($fn in ($bFiles | Where-Object { $cFiles -contains $_ })) {
        $bf = $b.sig.files.$fn
        $cf = $cur.sig.files.$fn
        if ([string]$bf.iface -ne [string]$cf.iface) {
            Write-Output ('  [变了] ' + $bn + ' / ' + $fn + '：接口段变了（接口成员的 XML 签名不同）')
            $caseDiff++
        }
        if ([int]$bf.units -ne [int]$cf.units) {
            Write-Output ('  [变了] ' + $bn + ' / ' + $fn + '：程序段数 ' + $bf.units + ' → ' + $cf.units)
            $caseDiff++
            continue
        }
        $bs = @($bf.unitSigs)
        $cs = @($cf.unitSigs)
        for ($i = 0; $i -lt $bs.Count; $i++) {
            if ([string]$bs[$i] -ne [string]$cs[$i]) {
                Write-Output ('  [变了] ' + $bn + ' / ' + $fn + '：第 ' + ($i + 1) + ' 段的接线/部件变了')
                $caseDiff++
                if ($ShowDiff) {
                    Write-Output ('          基线 ' + $bs[$i] + '   现在 ' + $cs[$i])
                }
            }
        }
    }
    if ($caseDiff -gt 0) { $diffs += $caseDiff } else { Write-Output ('  [一致] ' + $bn) }
}

Write-Output ''
if ($fail -gt 0 -or $diffs -gt 0) {
    Write-Output ('FAIL —— 样例自身不达标 ' + $fail + ' 项，与基线不一致 ' + $diffs + ' 处。')
    Write-Output '  改引擎改出来的差异：确认是有意的 → -UpdateBaseline 刷新基线。'
    Write-Output '  不是你有意改的：说明改坏了，去看上面指到的那一段。'
    exit 1
}
Write-Output 'selftest.ps1 DONE —— 全部样例与基线一致。'
exit 0
