# =============================================================================
#  build.ps1 —— 一键构建（BOM 自愈 → 编译 IR → 结构自检）
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File build.ps1 -In <程序.json>
#    可选： -OutDir <输出目录>   -ProfilePath <profile.json>   -Quiet
#
#  退出码：0 = 成功；1 = 失败（**不要拿去导入博图**）
#
#  ⚠ 必须用 powershell.exe，不要用 pwsh（pwsh 不在博图白名单）
#  ⚠ 本文件是【唯一】必须自带 UTF-8 BOM 的脚本：它负责给其它 .ps1 补 BOM。
#     如果你的编辑器把它的 BOM 弄掉了，先用这条命令补回来：
#       $e=New-Object Text.UTF8Encoding($true); $p='<本文件完整路径>';
#       [IO.File]::WriteAllText($p,[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8),$e)
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$In,
    [string]$OutDir = '',
    [string]$ProfilePath = '',
    [switch]$Quiet,
    [switch]$SkipBom
)

$ErrorActionPreference = 'Stop'
$ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PkgRoot = Split-Path -Parent $ToolDir
$Engine = Join-Path $PkgRoot '引擎\ladc.ps1'
$Lint = Join-Path $ToolDir 'lint.ps1'

# ---------------------------------------------------------------------------
# 第 0 步：给工具包里所有 .ps1 补 UTF-8 BOM
#   （PS 5.1 读无 BOM 的 .ps1 会按 GBK 解析 → 中文字节撑破引号 → 报一堆
#    "Unexpected token" 且行号乱指。旧手册里这个坑踩过多次。）
# ---------------------------------------------------------------------------
if (-not $SkipBom) {
    $enc = New-Object Text.UTF8Encoding($true)
    $fixedN = 0
    $needBootstrap = New-Object System.Collections.ArrayList
    foreach ($f in (Get-ChildItem -LiteralPath $PkgRoot -Recurse -File -ErrorAction SilentlyContinue)) {
        if ($f.Extension -ne '.ps1' -and $f.Extension -ne '.psm1') { continue }
        try {
            $fs = [IO.File]::OpenRead($f.FullName)
            if ($fs.Length -lt 3) { $fs.Dispose(); continue }
            $b = New-Object byte[] 3
            [void]$fs.Read($b, 0, 3)
            $fs.Dispose()
        } catch { continue }
        if ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { continue }
        $t = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
        [IO.File]::WriteAllText($f.FullName, $t, $enc)
        $fixedN++
        if (-not $Quiet) { Write-Output ('  [BOM] 已补: ' + $f.FullName) }
    }
    if (-not $Quiet) {
        if ($fixedN -eq 0) { Write-Output '[BOM] 全部 .ps1 都带 BOM，OK' }
        else { Write-Output ("[BOM] 补了 $fixedN 个文件") }
    }
}

# ---------------------------------------------------------------------------
# 第 1 步：编译 IR → XML
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $Engine)) { Write-Output ("FAIL 找不到引擎：" + $Engine); exit 1 }
if (-not (Test-Path -LiteralPath $In)) { Write-Output ("FAIL 找不到输入：" + $In); exit 1 }

$argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Engine, '-In', $In)
if ($OutDir) { $argv += @('-OutDir', $OutDir) }
if ($ProfilePath) { $argv += @('-ProfilePath', $ProfilePath) }
if ($Quiet) { $argv += '-Quiet' }

& powershell.exe @argv
$rc = $LASTEXITCODE
if ($rc -ne 0) {
    Write-Output ''
    Write-Output ("FAIL 编译失败（退出码 $rc）。按上面的错误提示改 IR，不要拿去导入博图。")
    exit 1
}

# ---------------------------------------------------------------------------
# 第 2 步：结构自检（lint.ps1 对生成物再独立过一遍，交叉验证）
# ---------------------------------------------------------------------------
if (Test-Path -LiteralPath $Lint) {
    Write-Output ''
    Write-Output '--- 独立复检（lint.ps1）---'
    $outDirActual = $OutDir
    if (-not $outDirActual) {
        $bname = [IO.Path]::GetFileNameWithoutExtension($In)
        $outDirActual = Join-Path $PkgRoot ('生成输出\' + $bname)
    }
    if (Test-Path -LiteralPath $outDirActual) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Lint -In $outDirActual -Quiet
        if ($LASTEXITCODE -ne 0) {
            Write-Output ''
            Write-Output 'FAIL 独立复检发现问题。'
            exit 1
        }
    }
}

Write-Output ''
Write-Output 'build.ps1 DONE —— 可以拿去导入了（工具\deploy.ps1）。'
exit 0
