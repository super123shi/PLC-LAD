# =============================================================================
#  tia_inspect.ps1 —— 只读【工程盘点】：CPU / 块 / 变量表 / UDT / 工艺对象
#
#  用途：
#    ① 挑"干净画布"：看某个工程有没有工艺对象（有的话 MC_* 的判据会被污染）
#    ② 交接/排错时快速搞清"这个工程里到底有什么"
#    ③ ★ 搞清"博图 GUI 里现在开着什么" —— 用 -Hint 附加，而不是看磁盘
#       （GUI 里新建/改过但没保存的工程，磁盘上看不到那些内容）
#
#  用法：
#    # 按路径盘点（headless 打开，只读，不保存）
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tia_inspect.ps1 `
#        -Paths 'D:\a\a.ap18;D:\b\b.ap18'
#
#    # 盘点当前 GUI 里开着的工程（附加，绝不改动/保存）
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tia_inspect.ps1 -Hint 项目1
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File tia_inspect.ps1     # 不加 -Hint = 全部
#
#  会不会动工程：**不会**。只读属性，不 Import / 不 Delete / 不 Save / 不 Close
#              （附加模式连 Close 都不做，见 tia_common.ps1 的 Close-TiaContext）。
#
#  ⚠ 历史坑（别再犯）：旧版探针用
#       $it.GetService<Siemens.Engineering.HW.Features.TechnologyObjectContainer>()
#     去找工艺对象 —— **这个类型在 TIA V18 里根本不存在**，于是 `$svc` 恒为 $null，
#     每个工程都报"✅ 工艺对象: 无"。实测 `伺服和步进控制_V18` 明明有 `轴_1`/`轴_2`。
#     正确路径是 **`$plc.TechnologicalObjectGroup.TechnologicalObjects`**
#     （类型 `TechnologicalInstanceDB`，它的 `.Name` 就是轴名）。
#     ⚠ 而且那个集合是 IEnumerable 但**不是 ICollection** —— 不能用 `.Count` / `-is [ICollection]`
#     判断，必须 `foreach` 真枚举。
# =============================================================================
[CmdletBinding()]
param(
    # ';' 分隔的 .ap18 路径（-File 传数组不好使，所以自己 -split）
    [string]$Paths = '',
    # 在"已经在跑的 TIA 实例"里按名字子串找工程（附加模式，不保存）
    [string]$Hint = '',
    # 不查工艺对象（工程很大时省时间）
    [switch]$NoTechObjects
)

$ErrorActionPreference = 'Continue'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ToolDir
. (Join-Path $ToolDir 'tia_common.ps1')
Assert-WindowsPowerShell

$profilePath = Join-Path $PkgRoot '配置\profile.json'
$profile = [IO.File]::ReadAllText($profilePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$libSub = [string]$profile.tia.publicApiSubPath.lib
if ($libSub -match 'V(\d+)') { $libSub = 'V' + $matches[1] }
try {
    $null = Import-Openness -ProfilePath $profilePath -OpennessVersion ([string]$profile.tia.opennessVersion) -LibSubDir $libSub
} catch { Write-Output ('FAIL 加载 Openness 失败：' + $_.Exception.Message); exit 1 }

# ---- 小工具 ---------------------------------------------------------------
function Get-AllBlocks($plc) {
    $out = New-Object System.Collections.ArrayList
    $st = New-Object System.Collections.Stack
    $st.Push($plc.BlockGroup)
    while ($st.Count -gt 0) {
        $g = $st.Pop()
        foreach ($b in $g.Blocks) { [void]$out.Add([string]$b.Name) }
        foreach ($s in $g.Groups) { $st.Push($s) }
    }
    return $out
}

function Get-AllTypes($plc) {
    $out = New-Object System.Collections.ArrayList
    $st = New-Object System.Collections.Stack
    $st.Push($plc.TypeGroup)
    while ($st.Count -gt 0) {
        $g = $st.Pop()
        foreach ($t in $g.Types) { [void]$out.Add([string]$t.Name) }
        foreach ($s in $g.Groups) { $st.Push($s) }
    }
    return $out
}

# ★ 工艺对象：正确路径（见文件头的历史坑）
#   注意：TechnologicalObjects 是 IEnumerable 但【不是】ICollection，必须 foreach 真枚举。
function Get-TechObjects($plc) {
    $out = New-Object System.Collections.ArrayList
    $grp = $null
    try { $grp = $plc.TechnologicalObjectGroup } catch { return $out }
    if (-not $grp) { return $out }
    $comp = $null
    try { $comp = $grp.TechnologicalObjects } catch { return $out }
    if (-not $comp) { return $out }
    foreach ($o in $comp) {
        $nm = ''
        try { $nm = [string]$o.Name } catch { }
        if ($nm) { [void]$out.Add($nm) }
    }
    return $out
}

# 找 PLC 软件 + 它的 CPU 订货号（TypeIdentifier 形如 OrderNumber:6ES7 .../V4.6）
function Get-PlcAndCpu($proj) {
    $res = @{ plc = $null; cpu = '' }
    $swType = [Siemens.Engineering.HW.Features.SoftwareContainer]
    foreach ($dev in $proj.Devices) {
        $st = New-Object System.Collections.Stack
        foreach ($di in $dev.DeviceItems) { $st.Push($di) }
        while ($st.Count -gt 0) {
            $it = $st.Pop()
            try {
                $m = $it.GetType().GetMethods() |
                     Where-Object { $_.Name -eq 'GetService' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Count -eq 0 } |
                     Select-Object -First 1
                if ($m) {
                    $svc = $m.MakeGenericMethod($swType).Invoke($it, @())
                    if ($svc -and $svc.Software -and $svc.Software.GetType().Name -eq 'PlcSoftware') {
                        $res.plc = $svc.Software
                        try { $res.cpu = [string]$it.TypeIdentifier } catch { }
                        return $res
                    }
                }
            } catch { }
            foreach ($c in $it.DeviceItems) { $st.Push($c) }
        }
    }
    return $res
}

function Report-Project($proj, [string]$label) {
    Write-Output ('================ ' + $label)
    Write-Output ('  工程名   : ' + $proj.Name)
    try { Write-Output ('  路径     : ' + $proj.Path.FullName) } catch { }

    $pc = Get-PlcAndCpu $proj
    if (-not $pc.plc) { Write-Output '  ❌ 没有 PLC 软件（只有 PLC 才能导块 → deploy.ps1 用不了）'; Write-Output ''; return }
    $plc = $pc.plc
    Write-Output ('  PLC      : ' + $plc.Name)
    if ($pc.cpu) { Write-Output ('  CPU      : ' + $pc.cpu) }

    $bl = Get-AllBlocks $plc
    Write-Output ('  块(' + $bl.Count + ')     : ' + (($bl | Select-Object -First 25) -join ', ') + $(if ($bl.Count -gt 25) { ' …' } else { '' }))

    $tc = $plc.TagTableGroup.TagTables
    $tt = @()
    foreach ($t in $tc) { $tt += ([string]$t.Name + ':' + $t.Tags.Count) }
    Write-Output ('  变量表(' + $tc.Count + ')  : ' + ($tt -join ', '))

    $ty = Get-AllTypes $plc
    Write-Output ('  数据类型(' + $ty.Count + ') : ' + ($ty -join ', '))

    if ($NoTechObjects) {
        Write-Output '  工艺对象 : （-NoTechObjects，跳过）'
    } else {
        $to = Get-TechObjects $plc
        if ($to.Count -gt 0) {
            Write-Output ('  ⚠ 工艺对象(' + $to.Count + '): ' + ($to -join ', ') + '   ← 有轴，MC_* 的判据会被它自身的组态问题污染')
        } else {
            Write-Output '  ✅ 工艺对象: 无（干净画布）'
        }
    }
    Write-Output ''
}

# ---- 主流程 ---------------------------------------------------------------
$list = @()
if ($Paths -and $Paths.Trim() -ne '') {
    $list = @($Paths -split ';' | Where-Object { $_ -and $_.Trim() -ne '' } | ForEach-Object { $_.Trim() })
}

if ($list.Count -gt 0) {
    foreach ($pp in $list) {
        if (-not (Test-Path -LiteralPath $pp)) { Write-Output ('================ ' + $pp); Write-Output '  （文件不存在，跳过）'; Write-Output ''; continue }
        $ctx = $null
        try { $ctx = Open-TiaProject -ProjectPath $pp }
        catch { Write-Output ('================ ' + $pp); Write-Output ('  打不开: ' + $_.Exception.Message); Write-Output ''; continue }
        try { Report-Project $ctx.proj $pp } finally { Close-TiaContext $ctx }
    }
} else {
    # 附加模式：盘点 GUI 里开着的工程（只读，绝不保存/关闭）
    $insts = @([Siemens.Engineering.TiaPortal]::GetProcesses())
    if ($insts.Count -eq 0) {
        Write-Output '没有正在运行的 TIA 实例。→ 要么先开博图，要么用 -Paths 指定 .ap18（headless 打开）。'
        exit 1
    }
    $any = $false
    foreach ($pr in $insts) {
        $t2 = $null
        try { $t2 = $pr.Attach() } catch { continue }
        foreach ($pj in @($t2.Projects)) {
            $pth = ''
            try { $pth = $pj.Path.FullName } catch { }
            if ($Hint -and $pth -notlike ('*' + $Hint + '*')) { continue }
            $any = $true
            Report-Project $pj ('（GUI 里开着）' + $pth)
        }
        try { $t2.Dispose() } catch { }
    }
    if (-not $any) { Write-Output ('TIA 实例里有工程，但没有匹配 -Hint "' + $Hint + '" 的。') }
    Write-Output '（附加模式：不替你保存/关闭，请在博图里手动 Ctrl+S）'
}

Write-Output 'TIA_INSPECT DONE'
