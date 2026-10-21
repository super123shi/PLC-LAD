# =============================================================================
#  tia_common.ps1 —— TIA Openness 通用封装（被 deploy.ps1 / check_env.ps1 /
#                   collect_instruction.ps1 用 ". " 点源加载）
#
#  它解决三件每次都要重写的事：
#    ① 自动找到 TIA 的 Openness DLL（不写死盘符 —— 每台机器装的位置不一样）
#    ② 安全地拿到"当前工程"（先试无界面自己开；开不了就附加到你 GUI 里的实例）
#    ③ 编译 + 递归打印完整错误（Openness 默认把内层错误吃掉）
#
#  ⚠ 必须用 powershell.exe，不要用 pwsh —— pwsh 不在博图白名单，
#    TiaPortal.GetProcesses() 会【静默返回空】，你会以为博图没开。
#  ⚠ 本文件必须存成 UTF-8 with BOM。
# =============================================================================

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# 0) 环境自检
# ---------------------------------------------------------------------------
function Assert-WindowsPowerShell {
    if ($PSVersionTable.PSEdition -and $PSVersionTable.PSEdition -eq 'Core') {
        throw '检测到你在用 PowerShell 7（pwsh）。pwsh 不在博图 Openness 白名单里，GetProcesses() 会静默返回空。请改用 powershell.exe 运行本脚本。'
    }
}

# ---------------------------------------------------------------------------
# 1) 自动发现 TIA 安装位置 + 加载 Openness DLL
# ---------------------------------------------------------------------------
function Find-TiaDlls {
    param([string]$ProfilePath, [string]$OpennessVersion = '18.0', [string]$LibSubDir = 'V18')

    $candidates = New-Object System.Collections.ArrayList

    # (a) profile 里手填的安装根目录（优先级最高）
    if ($ProfilePath -and (Test-Path -LiteralPath $ProfilePath)) {
        $prof = [IO.File]::ReadAllText($ProfilePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($root in @($prof.tia.installCandidates)) {
            if ($root) { [void]$candidates.Add([string]$root) }
        }
    }

    # (b) 常见安装位置（把每个存在的盘都试一遍，不写死盘符）
    $drives = @()
    foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) { $drives += $d.Root }
    $patterns = @(
        'Program Files\Siemens\Automation\Portal V*',
        'Program Files (x86)\Siemens\Automation\Portal V*',
        'TIA_V*\Portal V*',
        'Siemens\Automation\Portal V*',
        'TIA\Portal V*'
    )
    foreach ($dr in $drives) {
        foreach ($p in $patterns) {
            $full = Join-Path $dr $p
            foreach ($hit in (Get-Item -Path $full -ErrorAction SilentlyContinue)) {
                [void]$candidates.Add($hit.FullName)
            }
        }
    }

    # (c) 注册表：Openness 会把自己的路径写进去
    $regRoots = @(
        "HKLM:\SOFTWARE\Siemens\Automation\Openness\$OpennessVersion",
        "HKLM:\SOFTWARE\WOW6432Node\Siemens\Automation\Openness\$OpennessVersion"
    )
    foreach ($rk in $regRoots) {
        if (-not (Test-Path $rk)) { continue }
        try {
            foreach ($item in (Get-ChildItem -Path $rk -Recurse -ErrorAction SilentlyContinue)) {
                $props = Get-ItemProperty -Path $item.PSPath -ErrorAction SilentlyContinue
                foreach ($pv in $props.PSObject.Properties) {
                    if ($pv.Name -like 'PS*') { continue }
                    $v = [string]$pv.Value
                    if ($v -match 'Siemens\.Engineering\.dll$') {
                        $dir = Split-Path -Parent $v
                        $root = Split-Path -Parent (Split-Path -Parent $dir)   # 去掉 PublicAPI\V18
                        if ($root) { [void]$candidates.Add($root) }
                    }
                }
            }
        } catch { }
    }

    # 逐个试：必须能凑齐三个 DLL
    foreach ($root in ($candidates | Select-Object -Unique)) {
        $bin = Join-Path $root 'Bin\PublicAPI'
        $lib = Join-Path $root ('PublicAPI\' + $LibSubDir)
        $d1 = Join-Path $bin 'Siemens.Engineering.Contract.dll'
        $d2 = Join-Path $bin 'Siemens.Engineering.ClientAdapter.Interfaces.dll'
        $d3 = Join-Path $lib 'Siemens.Engineering.dll'
        if ((Test-Path -LiteralPath $d1) -and (Test-Path -LiteralPath $d2) -and (Test-Path -LiteralPath $d3)) {
            return @{ root = $root; d1 = $d1; d2 = $d2; d3 = $d3 }
        }
    }

    $tried = ($candidates | Select-Object -Unique) -join "`n    "
    throw ("找不到 TIA Openness 的 DLL。`n" +
           "  已试过这些安装根目录：`n    $tried`n" +
           "  → 请在 配置\profile.json 的 tia.installCandidates 里手工填写你的 TIA 安装根目录，`n" +
           "     例如 ""D:\\TIA_V18\\Portal V18""。`n" +
           "  → 确认磁盘上确实有 Bin\PublicAPI\Siemens.Engineering.Contract.dll 和 PublicAPI\$LibSubDir\Siemens.Engineering.dll")
}

# 必须用 LoadFrom 按顺序预加载，不能用 Add-Type -Path
# （Add-Type 会报 Unable to load one or more of the requested types；
#   而给 AppDomain 挂 AssemblyResolve 回调会导致 StackOverflowException 且 catch 不住）
function Import-Openness {
    param([string]$ProfilePath, [string]$OpennessVersion = '18.0', [string]$LibSubDir = 'V18')
    $d = Find-TiaDlls -ProfilePath $ProfilePath -OpennessVersion $OpennessVersion -LibSubDir $LibSubDir
    foreach ($f in @($d.d1, $d.d2, $d.d3)) { [void][System.Reflection.Assembly]::LoadFrom($f) }
    return $d
}

# ---------------------------------------------------------------------------
# 2) 拿到工程 + PLC 软件
# ---------------------------------------------------------------------------
function Get-PlcSoftwareFromProject($proj) {
    $swType = [Siemens.Engineering.HW.Features.SoftwareContainer]
    foreach ($dev in $proj.Devices) {
        $stack = New-Object System.Collections.Stack
        foreach ($di in $dev.DeviceItems) { $stack.Push($di) }
        while ($stack.Count -gt 0) {
            $di = $stack.Pop()
            try {
                $m = $di.GetType().GetMethods() |
                     Where-Object { $_.Name -eq 'GetService' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Count -eq 0 } |
                     Select-Object -First 1
                if ($m) {
                    $svc = $m.MakeGenericMethod($swType).Invoke($di, @())
                    if ($svc -and $svc.Software -and $svc.Software.GetType().Name -eq 'PlcSoftware') { return $svc.Software }
                }
            } catch { }
            foreach ($c in $di.DeviceItems) { $stack.Push($c) }
        }
    }
    return $null
}

# 打开工程：优先"无界面自己开"（可以自己 Save），失败就附加到你 GUI 里开着的实例
# （附加模式下【不能】Close()，否则你的工程会在博图里消失）
function Open-TiaProject {
    param(
        [string]$ProjectPath,
        [string]$ProjectNameHint = '',
        [switch]$ForceAttach
    )
    $result = @{ tia = $null; proj = $null; ownProject = $false; mode = '' }

    if (-not $ForceAttach -and $ProjectPath -and (Test-Path -LiteralPath $ProjectPath)) {
        try {
            $tia = New-Object Siemens.Engineering.TiaPortal([Siemens.Engineering.TiaPortalMode]::WithoutUserInterface)
            $proj = $tia.Projects.Open((New-Object System.IO.FileInfo($ProjectPath)))
            $result.tia = $tia; $result.proj = $proj; $result.ownProject = $true; $result.mode = 'headless'
            return $result
        } catch {
            Write-Output ('  (无界面打开失败，改试附加到已开的实例：' + (($_.Exception.Message -split "`n")[0]) + ')')
        }
    }

    $insts = @([Siemens.Engineering.TiaPortal]::GetProcesses())
    if ($insts.Count -eq 0) {
        throw '没有找到任何正在运行的 TIA Portal 实例，而且无界面打开也没成功。→ 请先打开博图并打开你的工程。'
    }
    foreach ($pr in $insts) {
        $t2 = $null
        try { $t2 = $pr.Attach() } catch { continue }
        foreach ($pj in @($t2.Projects)) {
            $pth = ''
            try { $pth = $pj.Path.FullName } catch { }
            $match = $true
            if ($ProjectPath) { $match = ($pth -ieq $ProjectPath) }
            elseif ($ProjectNameHint) { $match = ($pth -like ('*' + $ProjectNameHint + '*')) }
            if ($match) {
                $result.tia = $t2; $result.proj = $pj; $result.ownProject = $false; $result.mode = 'attached'
                return $result
            }
        }
    }
    throw ('找到了 TIA 实例，但里面没有你要的工程（' + $ProjectPath + '）。→ 先跑 工具\tia_list.ps1 看现在到底开着哪些工程。')
}

function Close-TiaContext($ctx) {
    if (-not $ctx) { return }
    if ($ctx.ownProject) {
        try { $ctx.proj.Close() } catch { }
    } else {
        Write-Output '  (这是附加在你 GUI 实例上的工程：不替你保存/关闭，请在博图里手动 Ctrl+S)'
    }
    try { $ctx.tia.Dispose() } catch { }
}

# ---------------------------------------------------------------------------
# 3) 编译 + 完整错误输出
# ---------------------------------------------------------------------------
function Get-Compilable($plc) {
    $m = $plc.GetType().GetMethods() |
         Where-Object { $_.Name -eq 'GetService' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Count -eq 0 } |
         Select-Object -First 1
    return $m.MakeGenericMethod([Siemens.Engineering.Compiler.ICompilable]).Invoke($plc, @())
}

# 递归打印：Openness 默认只给最外层一句话，真正的"第几段"藏在 InnerException / Messages 里
#
# ⚠⚠ 这里的诊断一律用 Write-Host，【不要】改成 Write-Output。
#   原因（真机踩到的 bug）：调用方写的是 `$r = Invoke-TiaCompile ...`，
#   而 PowerShell 的赋值会把函数【输出流】整个吸进变量 —— 用 Write-Output 的话，
#   STATE 行和下面这一大串错误明细全进了 $r，屏幕上一条都看不见，
#   结果就是"编译有 15 个错误（见上面明细）"但上面根本没有明细。
#   而 Write-Host 走的是宿主流，不进输出流，所以既不会被赋值吞掉，
#   又照样出现在子进程的 stdout 里（`$out = & powershell.exe -File ...` 抓得到）。
function Show-TiaMessages {
    param($Messages, [int]$Depth = 0, [int]$MaxPerLevel = 40)
    $n = 0
    foreach ($x in $Messages) {
        $n++
        if ($n -gt $MaxPerLevel) { Write-Host (('  ' * $Depth) + '...(截断)'); return }
        $parts = @()
        foreach ($pn in @('Message', 'Description', 'Path', 'State', 'ErrorCode')) {
            try { $v = $x.$pn; if ($v) { $parts += ($pn + '=' + $v) } } catch { }
        }
        if ($parts.Count -eq 0) {
            foreach ($pr in $x.GetType().GetProperties()) {
                try {
                    $v = $pr.GetValue($x)
                    if ($null -ne $v -and $pr.Name -ne 'Messages') { $parts += ($pr.Name + '=' + $v) }
                } catch { }
            }
        }
        Write-Host (('  ' * $Depth) + ($parts -join ' | '))
        try { if ($x.Messages -and $x.Messages.Count -gt 0) { Show-TiaMessages -Messages $x.Messages -Depth ($Depth + 1) -MaxPerLevel $MaxPerLevel } } catch { }
    }
}

function Invoke-TiaCompile {
    param($Plc, [string]$Tag = 'compile')
    $comp = Get-Compilable $Plc
    try {
        $r = $comp.Compile()
        Write-Host ('[' + $Tag + '] STATE=' + $r.State + ' ERRORS=' + $r.ErrorCount + ' WARNINGS=' + $r.WarningCount)
        if ($r.ErrorCount -gt 0 -or $r.WarningCount -gt 0) { Show-TiaMessages -Messages $r.Messages -Depth 1 }
        return @{ state = [string]$r.State; errors = [int]$r.ErrorCount; warnings = [int]$r.WarningCount }
    } catch {
        # 异常里的 InnerException 链才是真原因
        $e = $_.Exception; $msg = ''
        while ($e) { $msg += $e.Message + ' | '; $e = $e.InnerException }
        Write-Host ('[' + $Tag + '] THREW: ' + $msg)
        return @{ state = 'Exception'; errors = 999; warnings = 0; message = $msg }
    }
}

# 把所有块的组名/块名列出来（用来确认到底导进去了没有）
function Show-BlockTree($Plc) {
    Write-Output '--- 工程里的块 ---'
    $st = New-Object System.Collections.Stack
    $st.Push($Plc.BlockGroup)
    while ($st.Count -gt 0) {
        $g = $st.Pop()
        foreach ($b in $g.Blocks) { Write-Output ('  ' + $b.Name) }
        foreach ($s in $g.Groups) { $st.Push($s) }
    }
}

# 递归找块（支持块组）
function Find-Block($Plc, [string]$Name) {
    $st = New-Object System.Collections.Stack
    $st.Push($Plc.BlockGroup)
    while ($st.Count -gt 0) {
        $g = $st.Pop()
        $b = $g.Blocks.Find($Name)
        if ($b) { return $b }
        foreach ($s in $g.Groups) { $st.Push($s) }
    }
    return $null
}
