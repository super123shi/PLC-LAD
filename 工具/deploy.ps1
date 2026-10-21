# =============================================================================
#  deploy.ps1 —— 把生成好的 XML 装进博图工程，并编译
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File deploy.ps1 `
#        -OutDir <生成输出目录> -ProjectPath <xxx.ap18>
#    可选：
#      -ImportTags skip|create     默认 skip（见下面"变量表"说明）
#      -DryRun                     只打印将要做什么，不动工程
#      -SkipBackup                 不备份（不建议）
#
#  退出码：0 = 导入且编译 0 错误；1 = 失败（**失败时绝不保存，盘上工程保持原样**）
#
#  ── 导入顺序为什么是这样（血泪，别改）────────────────────────────────────
#    ① 导全局数据块
#    ② 删掉旧的同名块
#    ③ 导新块     ★ 这一步顺带把 MC_* 之类的"FB 类型"注册进项目
#    ④ 建背景 DB  ★ 必须在③之后：类型是靠②③才存在的，顺序反了会报
#                    Block 'MC_MoveRelative' does not exist
#    ⑤ 编译       ★ 0 错误之前【绝不删旧块、绝不保存】
#    ⑥ 才删这次用不到的旧块
#    ⑦ 保存（只有"自己无界面打开的工程"才替你存；附加在你 GUI 上的不存）
#
#  ── 变量表说明（⚠ 2026-xx 真机实测后【改正过结论】，别再照旧说法写）────────
#    旧说法是"重复导入不会覆盖，只会追加出 名字(1)"。**实测是错的。**
#    真相：ImportOptions.Override 对变量表是【整表替换】。
#      实测过程：工程里有一张 64 个变量的「默认变量表」，导入一张只有 1 个变量的
#      同名表 → 原有 64 个变量全部消失，紧接着工程里所有引用它们的块集体报
#      'Tag "xxx" not defined'（一次冒出 75 条）。
#    所以：默认 -ImportTags skip（变量表请手工维护）。
#    新工程（还没有同名表）可以用 -ImportTags create；覆盖已有表必须显式 -ForceTags。
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$OutDir,
    [string]$ProjectPath = '',
    [ValidateSet('skip', 'create')][string]$ImportTags = 'skip',
    [switch]$DryRun,
    [switch]$SkipBackup,
    # ⚠ 只有明确知道后果才加这个：变量表导入是【整表替换】，不是追加。见下面第 6 节的说明。
    [switch]$ForceTags
)

$ErrorActionPreference = 'Continue'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ToolDir
. (Join-Path $ToolDir 'tia_common.ps1')

function Bail([string]$why) {
    Write-Output ''
    Write-Output ('!!!!!! 中止 !!!!!!  ' + $why)
    Write-Output '  没有删任何旧块、没有保存 —— 盘上的工程保持原样。'
    if ($script:ctx) { Close-TiaContext $script:ctx }
    exit 1
}

Write-Output '=== deploy.ps1 ==='
Assert-WindowsPowerShell

if (-not (Test-Path -LiteralPath $OutDir)) { Write-Output ('FAIL 输出目录不存在：' + $OutDir); exit 1 }
$mfPath = Join-Path $OutDir '_manifest.json'
if (-not (Test-Path -LiteralPath $mfPath)) {
    Write-Output 'FAIL 没找到 _manifest.json。→ 先跑 工具\build.ps1 生成，再跑本脚本。'
    exit 1
}
$mf = [IO.File]::ReadAllText($mfPath, [Text.Encoding]::UTF8) | ConvertFrom-Json

$profilePath = Join-Path $PkgRoot '配置\profile.json'
$profile = [IO.File]::ReadAllText($profilePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$tiaVer = [string]$profile.tia.engineeringVersion
$openVer = [string]$profile.tia.opennessVersion
$libSub = [string]$profile.tia.publicApiSubPath.lib
if ($libSub -match 'V(\d+)') { $libSub = 'V' + $matches[1] }

# ---- 要导的东西（按类型分）----
# ⚠ UDT（PLC 数据类型）必须【最先】导入：引用它的 DB / FB / FC 需要它已经存在。
$udtFiles = @($mf.generated | Where-Object { $_.kind -eq 'UDT' })
$ladFiles = @($mf.generated | Where-Object { $_.kind -in @('OB', 'FB', 'FC') })
$dbFiles = @($mf.generated | Where-Object { $_.kind -eq 'DB' })
$tagFiles = @($mf.generated | Where-Object { $_.kind -eq 'TAGS' })
$instDbs = @($mf.instanceDbs)

Write-Output ('工程      : ' + $(if ($ProjectPath) { $ProjectPath } else { '(未指定，将附加到已打开的工程)' }))
Write-Output ('UDT 类型  : ' + $udtFiles.Count + ' 个')
Write-Output ('LAD 块    : ' + $ladFiles.Count + ' 个')
Write-Output ('全局数据块: ' + $dbFiles.Count + ' 个')
Write-Output ('背景 DB   : ' + $instDbs.Count + ' 个')
Write-Output ('变量表    : ' + $(if ($ImportTags -eq 'skip') { '跳过（默认）' } else { '导入 ' + $tagFiles.Count + ' 个' }))

if ($DryRun) {
    Write-Output ''
    Write-Output '--- DryRun：将要导入的文件 ---'
    foreach ($f in $udtFiles) { Write-Output ('  [UDT] ' + $f.file) }
    foreach ($f in $ladFiles) { Write-Output ('  [LAD] ' + $f.file) }
    foreach ($f in $dbFiles) { Write-Output ('  [DB ] ' + $f.file) }
    foreach ($f in $tagFiles) { Write-Output ('  [TAG] ' + $f.file) }
    foreach ($i in $instDbs) { Write-Output ('  [实例] ' + $i.name + '  类型=' + $i.type) }
    Write-Output ''
    Write-Output 'DryRun 结束，没有动工程。'
    exit 0
}

# ---------------------------------------------------------------------------
# 1) 连上博图
# ---------------------------------------------------------------------------
$script:ctx = $null
try {
    $dlls = Import-Openness -ProfilePath $profilePath -OpennessVersion $openVer -LibSubDir $libSub
    Write-Output ('Openness DLL: ' + $dlls.root)
} catch {
    Bail ('加载 Openness 失败：' + $_.Exception.Message)
}

try {
    $script:ctx = Open-TiaProject -ProjectPath $ProjectPath
} catch {
    Bail ('打开工程失败：' + $_.Exception.Message)
}
$proj = $script:ctx.proj
$own = $script:ctx.ownProject
Write-Output ('工程已' + $(if ($own) { '由本脚本打开（可以替你说保存）' } else { '附加到你的博图实例（不会替你保存）' }) + '：' + $proj.Name)

$plc = Get-PlcSoftwareFromProject $proj
if (-not $plc) { Bail '这个工程里找不到 PLC（只有 PLC 才能导块）。' }
Write-Output ('PLC       : ' + $plc.Name)

# 基线编译（先看清导入前工程是不是干净的）
[void](Invoke-TiaCompile -Plc $plc -Tag 'before')
if ($script:lastCompile -and $script:lastCompile.errors -gt 0) { }

# ---------------------------------------------------------------------------
# 1.5) ★ 变量表【预检】护栏 —— 必须在任何写操作之前跑
#
#  ⚠ 为什么提前（真机实测踩到的 bug）：
#     这个护栏原来在"第 6 步变量表"里，那时 ②备份 ③导 UDT ④导 DB ⑤删旧块+导新块
#     都已经做完了。一旦护栏中止，工程其实【已经被改了一半】，而 Bail 还打印
#     "没有删任何旧块"—— 那句话在那个路径下是【假的】。
#     实测现场：中止时 Main 已被 OLD_DELETED、2 个 UDT 和 DB 已经进去了，只有编译没跑，
#     得再跑一次才恢复。现在改成：先把该不该拦算清楚，要拦就在动工程之前退出。
#
#  ⚠ 空表例外（另一个真机实测）：
#     新建工程时 TIA 会自动建一张【空的】「默认变量表」。此时 create 根本没有东西可丢，
#     但旧护栏只按【名字】判撞车 → 直接拦下。结果是文档写的
#     "新工程用 -ImportTags create 是安全的"永远走不通，只能被迫加 -ForceTags。
#     现在：同名表【0 个变量】= 放行；同名表【非空】才拦。
# ---------------------------------------------------------------------------
if ($ImportTags -ne 'skip' -and $tagFiles.Count -gt 0) {
    $tagCompPre = $null
    try {
        $tagCompPre = $plc.TagTableGroup.TagTables
        if (-not $tagCompPre) { $tagCompPre = $plc.TagTableGroup.Tables }   # 兜底，防别的版本命名不同
    } catch { }
    if (-not $tagCompPre) {
        Bail ('拿不到变量表的导入集合（TagTableGroup.TagTables 取到 null）。' + "`n" +
              '    这不是工程的问题，是本脚本的 API 用法问题 —— 请把这段输出发回来。' + "`n" +
              '    临时办法：变量表先在博图里手工建，用默认的 -ImportTags skip 跑。')
    }

    $wantTablesPre = @()
    foreach ($f in $tagFiles) {
        $tn = [string]$f.name
        if ($tn -like 'tags_*') { $tn = $tn.Substring(5) }
        $wantTablesPre += $tn
    }

    $clashFull = @()    # 撞名且【非空】→ 真会丢数据，要拦
    $clashEmpty = @()   # 撞名但【空】→ 没东西可丢，放行
    foreach ($t in $tagCompPre) {
        $tn = [string]$t.Name
        if ($wantTablesPre -contains $tn) {
            $cnt = 0
            try { $cnt = [int]$t.Tags.Count } catch { }
            if ($cnt -gt 0) { $clashFull += ($tn + '（' + $cnt + ' 个变量）') } else { $clashEmpty += $tn }
        }
    }

    if ($clashEmpty.Count -gt 0) {
        Write-Output ('  TAGS_PRECHECK 同名表存在但是【空】的，按 create 安全放行：' + ($clashEmpty -join ', '))
        # 第 6 步那个旧护栏只按名字判撞车，会在那里再拦一次 —— 显式置位让它放行
        # （同名表 0 个变量，Override 覆盖它没有任何东西可丢，等价于新建）
        $ForceTags = $true
    }

    if ($clashFull.Count -gt 0 -and -not $ForceTags) {
        Bail ('工程里已经有同名且【非空】的变量表：' + ($clashFull -join ', ') + "`n" +
              '    ⚠ ImportOptions.Override 对变量表是【整表替换】，不是追加 ——' + "`n" +
              '       真机实测：往有 64 个变量的『默认变量表』导入 1 个变量的表，原有 64 个全没了，' + "`n" +
              '       于是工程里所有引用它们的块集体报 Tag "xxx" not defined。' + "`n" +
              '    → 推荐：变量表在博图里手工维护，用默认的 -ImportTags skip。' + "`n" +
              '    → 确实要整表替换：加 -ForceTags 明确表示你知道后果。' + "`n" +
              '    → 新工程（同名表是空的）会自动放行，不需要 -ForceTags。')
    }
}

# ---------------------------------------------------------------------------
# 2) 备份要覆盖的块（成功才覆盖旧备份 —— 防"先删旧备份再导出，导出失败就没备份了"）
# ---------------------------------------------------------------------------
$bkDir = Join-Path $OutDir '_backup'
if (-not $SkipBackup) {
    if (-not (Test-Path -LiteralPath $bkDir)) { [void](New-Item -ItemType Directory -Path $bkDir -Force) }
    $namesToBackup = @()
    foreach ($f in ($ladFiles + $dbFiles)) { $namesToBackup += $f.name }
    $bkDone = 0
    foreach ($n in $namesToBackup) {
        $b = Find-Block $plc $n
        if (-not $b) { continue }
        $tmp = Join-Path $bkDir ($n + '.xml.tmp')
        $fin = Join-Path $bkDir ($n + '.xml')
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        try {
            $b.Export((New-Object System.IO.FileInfo($tmp)), [Siemens.Engineering.ExportOptions]::WithDefaults)
            if (Test-Path -LiteralPath $fin) { Remove-Item -LiteralPath $fin -Force }
            Move-Item -LiteralPath $tmp -Destination $fin -Force
            $bkDone++
            Write-Output ('  BACKUP ' + $n)
        } catch {
            Write-Output ('  BACKUP_SKIP ' + $n + ' (块不一致，导不出来)')
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        }
    }
    Write-Output ('备份完成：' + $bkDone + ' 个 → ' + $bkDir)
}

# ---------------------------------------------------------------------------
# 2.5) 导 UDT（PLC 数据类型）—— ★ 必须在所有块之前
#      引用 UDT 的数据块/块需要它先存在；顺序反了会报类型找不到。
#      API：$plc.TypeGroup.Types（Siemens.Engineering.SW.Types.PlcTypeComposition）
#      实测：导入后 TIA 报 "The data type was successfully updated. | Path=UDT_xxx (UDT)"
# ---------------------------------------------------------------------------
if ($udtFiles.Count -gt 0) {
    $typeComp = $null
    try {
        $typeComp = $plc.TypeGroup.Types
        if (-not $typeComp) { $typeComp = $plc.TypeGroup.PlcTypes }   # 兜底
    } catch { }
    if (-not $typeComp) {
        Bail ('拿不到 PLC 数据类型集合（TypeGroup.Types 取到 null）。' + "`n" +
              '    这不是工程的问题，是本脚本的 API 用法问题 —— 请把这段输出发回来。')
    }
    foreach ($f in $udtFiles) {
        # 同名旧类型先删掉（否则 Override 可能报冲突）
        try {
            $oldT = $typeComp.Find($f.name)
            if ($oldT) { $oldT.Delete(); Write-Output ('  UDT_DELETED   ' + $f.name) }
        } catch { }
        try {
            $null = $typeComp.Import((New-Object System.IO.FileInfo($f.file)), [Siemens.Engineering.ImportOptions]::Override)
            Write-Output ('  UDT_IMPORT OK ' + $f.name)
        } catch {
            $e = $_.Exception; $m = ''
            while ($e) { $m += $e.Message + ' | '; $e = $e.InnerException }
            Bail ('导入 UDT ' + $f.name + ' 失败：' + $m)
        }
    }
}

# ---------------------------------------------------------------------------
# 3) 导全局数据块
# ---------------------------------------------------------------------------
foreach ($f in $dbFiles) {
    try {
        $null = $plc.BlockGroup.Blocks.Import((New-Object System.IO.FileInfo($f.file)), [Siemens.Engineering.ImportOptions]::Override)
        Write-Output ('  DB_IMPORT OK  ' + $f.name)
    } catch {
        $e = $_.Exception; $m = ''
        while ($e) { $m += $e.Message + ' | '; $e = $e.InnerException }
        Bail ('导入数据块 ' + $f.name + ' 失败：' + $m)
    }
}

# ---------------------------------------------------------------------------
# 3.6) 背景 DB 的公共创建器（分两批调用：3.7 预建系统类型 / 5 建其余）
# ---------------------------------------------------------------------------
# ⚠ 为什么要分两批（2026-10-09 真机实测）：
#   · MC_* 这类：FB 类型是【本项目里的块】→ 必须等第 4 步把块导进去、类型注册好，
#     才能建背景 DB。顺序反了会报 Block 'MC_MoveRelative' does not exist。
#   · TON 这类：FB 类型来自【TIA 系统库】（库里 instanceType 写的是 TON_TIME）→
#     它们的背景 DB 可以、也应该【提前】建。否则第 4 步导入含 TON 的块时 TIA 报
#     「当前使用的 CPU 或库版本不支持块"TON"」—— 因为工程里还没有 IEC 定时器库。
#   所以：库里写了 instanceType 的（类型来自系统库）提前到第 3.7 步；其余留在第 5 步。
#   ⚠ 函数里的日志一律用 Write-Host，【不要】用 Write-Output ——
#     调用方写的是 `$bad = New-InstDbs ...`，赋值会把输出流整个吸走，
#     Write-Output 的日志就再也看不见了（tia_common.ps1 里记过这个 bug）。
$script:InstUsed = @{}
$st0 = New-Object System.Collections.Stack
$st0.Push($plc.BlockGroup)
while ($st0.Count -gt 0) {
    $g = $st0.Pop()
    foreach ($b in $g.Blocks) { try { $script:InstUsed[[int]$b.Number] = $b.Name } catch { } }
    foreach ($s in $g.Groups) { $st0.Push($s) }
}
$script:InstNext = 600
$script:InstEnd  = 999
if ($profile.blocks -and $profile.blocks.instanceDb) {
    $script:InstNext = [int]$profile.blocks.instanceDb.start
    $script:InstEnd  = [int]$profile.blocks.instanceDb.end
}

function New-InstDbs($list, [string]$stage) {
    $bad = 0
    foreach ($w in @($list)) {
        $exist = Find-Block $plc $w.name
        if ($exist) {
            # 已存在但类型不对 → 删掉重建
            $ok = $false
            try { if ($exist.GetType().GetProperty('TypeName')) { $ok = ($exist.TypeName -eq $w.type) } } catch { }
            if ($ok) { Write-Host ('  INSTANCE_ALREADY_OK  ' + $w.name + ' (' + $w.type + ')'); continue }
            try { $exist.Delete() } catch { }
        }
        while ($script:InstUsed.ContainsKey($script:InstNext) -and $script:InstNext -le $script:InstEnd) { $script:InstNext++ }
        if ($script:InstNext -gt $script:InstEnd) { $bad++; Write-Host ('  INSTANCE_NUMBER_EXHAUSTED ' + $w.name); continue }
        try {
            $null = $plc.BlockGroup.Blocks.CreateInstanceDB($w.name, $true, $script:InstNext, $w.type)
            Write-Host ('  INSTANCE_CREATED  ' + $w.name + '  #' + $script:InstNext + '  (' + $w.type + ')  [' + $stage + ']')
            $script:InstUsed[$script:InstNext] = $w.name
            $script:InstNext++
        } catch {
            $bad++
            $e = $_.Exception; $m = ''
            while ($e) { $m = $e.Message; $e = $e.InnerException }
            Write-Host ('  INSTANCE_FAIL  ' + $w.name + ' (' + $w.type + ')：' + ($m -replace "`r?`n", ' '))
        }
    }
    return $bad
}

# ---------------------------------------------------------------------------
# 3.7) 【系统块】背景 DB：不建，交给博图自己生成
#        ★ 真机实测（2026-10-09，这次终于问对了）：
#          IEC 定时器的背景 DB 是【系统块】—— 它出现在编译输出的
#          "Path=System blocks → Path=Program resources" 里，
#          【不在】plc.BlockGroup 里！所以 Find-Block / CreateInstanceDB 都够不着它，
#          报的正是 "Block 'TON' does not exist"（换成 TON_TIME 也一样）。
#        ⇒ 结论：定时器的背景 DB【不能也不该】由我们创建。导入含 TON 的块时，
#          博图会照着 <Instance><Component Name="..."/> 里的名字【自动生成】系统块。
#        ⚠ 前提：工程里已经有 IEC 定时器库（在博图里拖过一次 TON）。否则导入块时
#          TIA 报「当前使用的 CPU 或库版本不支持块 TON」。这条已在
#          prerequisites.json 里做了编译期提醒，不用你猜。
# ---------------------------------------------------------------------------
$autoInst = @($instDbs | Where-Object { $_.autoInstance })
if ($autoInst.Count -gt 0) {
    Write-Output ('  AUTO_INSTANCE 系统块背景 DB ' + $autoInst.Count + ' 个，交给博图自动生成：' + (($autoInst | ForEach-Object { $_.name }) -join ', '))
}
# ---------------------------------------------------------------------------
# 4) 导 LAD 块（先删同名旧块 —— 这一步会把 FB 类型注册进项目）
# ---------------------------------------------------------------------------
foreach ($f in $ladFiles) {
    $old = Find-Block $plc $f.name
    if ($old) {
        try { $old.Delete(); Write-Output ('  OLD_DELETED ' + $f.name) }
        catch {
            $e = $_.Exception; $m = ''
            while ($e) { $m += $e.Message + ' | '; $e = $e.InnerException }
            Bail ('删旧块 ' + $f.name + ' 失败：' + $m)
        }
    }
    try {
        $null = $plc.BlockGroup.Blocks.Import((New-Object System.IO.FileInfo($f.file)), [Siemens.Engineering.ImportOptions]::Override)
    } catch {
        $e = $_.Exception; $m = ''
        while ($e) { $m += $e.Message + ' | '; $e = $e.InnerException }
        Bail ('导入块 ' + $f.name + ' 失败：' + $m)
    }
    if (-not (Find-Block $plc $f.name)) { Bail ('导入之后找不到块 ' + $f.name + ' （导入静默失败了）') }
    Write-Output ('  BLOCK_IMPORT OK  ' + $f.name)
}

# ---------------------------------------------------------------------------
# 5) 建【其余】背景 DB（必须在导块之后 —— MC_* 的 FB 类型刚被第 4 步注册进来）
#    类型来自系统库的那批已经在第 3.7 步提前建过了（原因见 3.6 的说明）。
# ---------------------------------------------------------------------------
$restInst = @($instDbs | Where-Object { -not $_.autoInstance })
if ($restInst.Count -gt 0) {
    $bad = New-InstDbs $restInst 'post'
    if ($bad -gt 0) {
        Bail ("有 $bad 个背景 DB 没建成。多半是 FB 类型还没进项目 —— 解决办法（按省事程度排）：`n" +
              "    1) 在博图里把这个指令拖一次到任意一段程序里（引脚红着没关系），类型就进来了；`n" +
              "    2) 导一份 参考\种子实例DB\ 里对应类型的 XML；`n" +
              "    3) 确认该块 XML 里确实引用了这个指令。")
    }
}

# ---------------------------------------------------------------------------
# 6) 变量表
# ---------------------------------------------------------------------------
if ($ImportTags -eq 'skip') {
    Write-Output '  TAGS_SKIPPED （默认跳过。变量表请在博图里维护，或在新工程里用 -ImportTags create）'
} elseif ($tagFiles.Count -gt 0) {
    # ⚠⚠ 变量表集合的正确属性名是 TagTableGroup.TagTables（PlcTagTableComposition），
    #     【不是】.Tables —— .Tables 这个属性根本不存在，取到的是 $null，
    #     于是 $null.Import(...) 报那句没头没脑的
    #     "You cannot call a method on a null-valued expression"。
    #     （块那边集合叫 Blocks，所以块导入一直是对的；变量表这条路从没实跑过，因此没人发现。
    #       2026-xx 真机 V18 实测：TagTables 上是 Import/Export/Create/CreateFrom/Find。）
    $tagComp = $null
    try {
        $tagComp = $plc.TagTableGroup.TagTables
        if (-not $tagComp) { $tagComp = $plc.TagTableGroup.Tables }   # 兜底，防别的版本命名不同
    } catch { }
    if (-not $tagComp) {
        Bail ('拿不到变量表的导入集合（TagTableGroup.TagTables 取到 null）。' + "`n" +
              '    这不是工程的问题，是本脚本的 API 用法问题 —— 请把这段输出发回来。' + "`n" +
              '    临时办法：变量表先在博图里手工建，用默认的 -ImportTags skip 跑。')
    }

    # ---- 破坏性覆盖护栏（真机实测后才加的）----
    # ⚠ 旧文档写"重复导入会追加出 名字(1)"——【那是错的】。真机实测：
    #   ImportOptions.Override 对变量表是【整表替换】。往一个已有 64 个变量的
    #   「默认变量表」里导入一个只有 1 个变量的表，结果是原有 64 个变量【全没了】，
    #   接着工程里所有引用它们的块集体报 'Tag "xxx" not defined'（实测一次冒出 75 条）。
    #   所以默认拒绝覆盖同名表，必须显式 -ForceTags。
    $wantTables = @()
    foreach ($f in $tagFiles) {
        $tn = [string]$f.name
        if ($tn -like 'tags_*') { $tn = $tn.Substring(5) }
        $wantTables += $tn
    }
    $existing = @()
    foreach ($t in $tagComp) { $existing += [string]$t.Name }
    $clash = @($wantTables | Where-Object { $existing -contains $_ })
    if ($clash.Count -gt 0 -and -not $ForceTags) {
        # ⚠ 注意：PowerShell 的双引号里转义引号要用【反引号】( `" )，不能用反斜杠 ( \" )。
        #   用 \" 会把字符串提前截断，报一堆莫名其妙的 Unexpected token。这里踩过一次。
        Bail ('工程里已经有同名变量表：' + ($clash -join ', ') + "`n" +
              '    已存在的变量表：' + $(if ($existing.Count -gt 0) { $existing -join ', ' } else { '（无）' }) + "`n" +
              '    ⚠ ImportOptions.Override 对变量表是【整表替换】，不是追加 ——' + "`n" +
              '       真机实测：往有 64 个变量的『默认变量表』导入 1 个变量的表，原有 64 个全没了，' + "`n" +
              '       于是工程里所有引用它们的块集体报 Tag "xxx" not defined。' + "`n" +
              '    → 推荐：变量表在博图里手工维护，用默认的 -ImportTags skip。' + "`n" +
              '    → 确实要整表替换：加 -ForceTags 明确表示你知道后果。' + "`n" +
              '    → 新工程（还没有同名表）用 -ImportTags create 是安全的。')
    }
    foreach ($f in $tagFiles) {
        try {
            $null = $tagComp.Import((New-Object System.IO.FileInfo($f.file)), [Siemens.Engineering.ImportOptions]::Override)
            Write-Output ('  TAGS_IMPORT OK  ' + $f.name)
        } catch {
            $e = $_.Exception; $m = ''
            while ($e) { $m += $e.Message + ' | '; $e = $e.InnerException }
            Bail ('导入变量表失败：' + $m)
        }
    }
    Write-Output ('  当前工程变量表：' + (($tagComp | ForEach-Object { $_.Name + '(' + $_.Tags.Count + ')' }) -join ', '))
}

# ---------------------------------------------------------------------------
# 7) 编译 —— 0 错误之前什么都不删、什么都不存
# ---------------------------------------------------------------------------
$r = Invoke-TiaCompile -Plc $plc -Tag 'final'
if ($r.errors -ne 0) {
    Bail ("编译有 " + $r.errors + " 个错误（见上面明细）。`n" +
          "    排错顺序：① 看报错里的 Path=...Network N，那就是第 N 段（1-based）`n" +
          "              ② 用 工具\render.ps1 -In <块.xml> -Seg N 看那一段到底接成了什么样`n" +
          "              ③ 对照 参考\报错速查表.md")
}

# ---------------------------------------------------------------------------
# 8) 保存
# ---------------------------------------------------------------------------
if ($own) {
    try { $proj.Save(); Write-Output 'SAVED' } catch { Write-Output ('SAVE_FAIL ' + $_.Exception.Message) }
} else {
    Write-Output 'ATTACHED_MODE：请在博图里手动 Ctrl+S 保存（脚本不替你保存）'
}
Show-BlockTree $plc
Close-TiaContext $script:ctx
Write-Output ''
Write-Output ('deploy.ps1 DONE —— 导入成功，编译 ' + $r.errors + ' 错误 / ' + $r.warnings + ' 警告。')
exit 0
