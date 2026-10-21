# =============================================================================
#  check_env.ps1 —— 环境自检（换新机器第一件事就跑它）
#
#  它依次检查并给出结论：
#    ① 是不是用 powershell.exe 跑的（pwsh 不在博图白名单）
#    ② 能不能自动找到 TIA 的 Openness DLL（不写死盘符）
#    ③ 有没有正在运行的 TIA Portal 实例、各自开着哪个工程
#    ④ 打开工程、定位到 PLC、试编译一次
#    ⑤ 变量表 / 工艺对象 概览（可选）
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File check_env.ps1
#    可选： -ProjectPath <xxx.ap18>   （不给就只做只读检查）
#           -Full                     （多打印一些工程内部信息）
#
#  退出码：0 = 环境可用；1 = 有问题
# =============================================================================

[CmdletBinding()]
param(
    [string]$ProjectPath = '',
    [switch]$Full
)

$ErrorActionPreference = 'Continue'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ToolDir
. (Join-Path $ToolDir 'tia_common.ps1')

$fail = 0
function Ok([string]$s) { Write-Output ('  [OK]   ' + $s) }
function No([string]$s) { $script:fail++; Write-Output ('  [FAIL] ' + $s) }
function Info([string]$s) { Write-Output ('  [..]   ' + $s) }

Write-Output '=== 环境自检 ==='
Write-Output ''

# --- ① 宿主 ---
Write-Output '① PowerShell 宿主'
if ($PSVersionTable.PSEdition -eq 'Core') {
    No ('你用的是 PowerShell ' + $PSVersionTable.PSVersion + ' (pwsh/Core)。pwsh 不在博图白名单，Openness 会静默失效。')
    Write-Output '        → 请改用：powershell.exe -NoProfile -ExecutionPolicy Bypass -File <本脚本>'
} else {
    Ok ('Windows PowerShell ' + $PSVersionTable.PSVersion + '（正确的宿主）')
}

# --- ② 配置 ---
Write-Output ''
Write-Output '② 配置 profile.json'
$profilePath = Join-Path $PkgRoot '配置\profile.json'
if (-not (Test-Path -LiteralPath $profilePath)) {
    No ('找不到 ' + $profilePath)
    exit 1
}
$profile = [IO.File]::ReadAllText($profilePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$tiaVer = [string]$profile.tia.engineeringVersion
$openVer = [string]$profile.tia.opennessVersion
$libSub = 'V18'
if ([string]$profile.tia.publicApiSubPath.lib -match 'V(\d+)') { $libSub = 'V' + $matches[1] }
Ok ('TIA 版本=' + $tiaVer + '  Openness=' + $openVer + '  API=' + $libSub)
Ok ('CPU 家族=' + $profile.cpu.family + '  名称=' + $profile.cpu.name)

# --- ③ Openness DLL ---
Write-Output ''
Write-Output '③ Openness DLL 自动发现'
$dlls = $null
try {
    $dlls = Find-TiaDlls -ProfilePath $profilePath -OpennessVersion $openVer -LibSubDir $libSub
    Ok ('安装根目录 = ' + $dlls.root)
    Ok ('  ' + (Split-Path -Leaf $dlls.d1))
    Ok ('  ' + (Split-Path -Leaf $dlls.d2))
    Ok ('  ' + (Split-Path -Leaf $dlls.d3))
} catch {
    No ($_.Exception.Message -replace "`n", "`n        ")
    Write-Output '        → 在 配置\profile.json 的 tia.installCandidates 里手填你的 TIA 安装根目录。'
}

# --- ④ 加载 + 实例 ---
if ($dlls) {
    Write-Output ''
    Write-Output '④ 加载 Openness 并列出 TIA 实例'
    try {
        foreach ($f in @($dlls.d1, $dlls.d2, $dlls.d3)) { [void][System.Reflection.Assembly]::LoadFrom($f) }
        Ok '三个 DLL 加载成功'
    } catch {
        No ('加载 DLL 失败：' + $_.Exception.Message)
    }

    try {
        $procs = @([Siemens.Engineering.TiaPortal]::GetProcesses())
        if ($procs.Count -eq 0) {
            Info '没有正在运行的 TIA Portal 实例。'
            Info '（如果博图明明开着却是 0，那多半就是白名单问题：pwsh 不在名单里会静默返回空；'
            Info '  也可能是当前账号不在 "Siemens TIA Openness" 用户组里 —— 改过要注销重登。）'
        } else {
            Ok ('找到 ' + $procs.Count + ' 个 TIA 实例')
            $i = 0
            foreach ($p in $procs) {
                $i++
                try {
                    $t = $p.Attach()
                    $pjs = @($t.Projects)
                    if ($pjs.Count -eq 0) { Info ("实例 $i ：没有打开任何工程") }
                    foreach ($pj in $pjs) {
                        $path = ''
                        try { $path = $pj.Path.FullName } catch { }
                        Ok ("实例 $i ：工程 '" + $pj.Name + "'  " + $path)
                    }
                    $t.Dispose()
                } catch {
                    Info ("实例 $i ：附加失败（权限/白名单）：" + $_.Exception.Message)
                }
            }
        }
    } catch {
        No ('GetProcesses() 失败：' + $_.Exception.Message)
    }
}

# --- ⑤ 打开工程 + 试编译 ---
if ($ProjectPath) {
    Write-Output ''
    Write-Output '⑤ 打开工程并试编译'
    if (-not (Test-Path -LiteralPath $ProjectPath)) {
        No ('工程文件不存在：' + $ProjectPath)
    } else {
        $ctx = $null
        try {
            $ctx = Open-TiaProject -ProjectPath $ProjectPath
            Ok ('已打开（模式=' + $ctx.mode + '，' + $(if ($ctx.ownProject) { '由脚本打开' } else { '附加在你的 GUI 上' }) + '）')
            $plc = Get-PlcSoftwareFromProject $ctx.proj
            if (-not $plc) { No '工程里找不到 PLC' }
            else {
                Ok ('PLC = ' + $plc.Name)
                $r = Invoke-TiaCompile -Plc $plc -Tag 'env-check'
                if ($r.errors -eq 0) { Ok ('编译通过：0 错误 / ' + $r.warnings + ' 警告') }
                else { No ('编译有 ' + $r.errors + ' 个错误（工程当前不是干净的，导入前先处理）') }

                if ($Full) {
                    $tt = 0
                    foreach ($t in $plc.TagTableGroup.Tables) { $tt++; Write-Output ('        变量表: ' + $t.Name + '  (' + $t.Tags.Count + ' 个变量)') }
                    $toN = 0
                    foreach ($to in $plc.TechnologicalObjectGroup.TechnologicalObjects) { $toN++; Write-Output ('        工艺对象: ' + $to.Name) }
                    if ($toN -eq 0) { Write-Output '        工艺对象: 无（要跑 MC_* 运动指令必须先建）' }
                }
            }
        } catch {
            No ('打开工程失败：' + $_.Exception.Message)
        } finally {
            if ($ctx) { Close-TiaContext $ctx }
        }
    }
} else {
    Write-Output ''
    Write-Output '⑤ 跳过（没给 -ProjectPath；只做了只读检查）'
    Write-Output '   想连工程一起验：加 -ProjectPath "<你的>.ap18"'
}

Write-Output ''
if ($fail -gt 0) {
    Write-Output ("check_env.ps1 FAIL —— 有 $fail 项没通过。")
    exit 1
}
Write-Output 'check_env.ps1 DONE —— 环境可用。'
exit 0
