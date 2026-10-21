# =============================================================================
#  set_bom.ps1 —— UTF-8 BOM 检查 / 修复
#
#  为什么必须有这个脚本：
#    PowerShell 5.1 读【不带 BOM】的 .ps1 会按 GBK 解析。
#    中文字符的字节序列会撑破字符串引号 → 报一堆莫名其妙
#    "Unexpected token ... in expression or statement"，而且报错行号经常
#    指向别的地方，极难排查。
#    ⇒ 任何编辑器/AI 工具写完 .ps1，都要跑一次本脚本。
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File set_bom.ps1 -Path <目录或通配符>
#    powershell.exe ... -File set_bom.ps1 -Path <目录> -Check      # 只查不改
#
#  退出码：0 = 全部带 BOM（或已修好）；1 = 有文件缺 BOM（-Check 模式下）
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Path,
    [string[]]$Ext = @('.ps1', '.psm1'),
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
$bom = [byte[]](0xEF, 0xBB, 0xBF)

function Test-HasBom([string]$file) {
    $fs = [IO.File]::OpenRead($file)
    try {
        if ($fs.Length -lt 3) { return $false }
        $b = New-Object byte[] 3
        [void]$fs.Read($b, 0, 3)
        return ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    } finally { $fs.Dispose() }
}

# 收集文件
$files = New-Object System.Collections.ArrayList
if (Test-Path -LiteralPath $Path -PathType Container) {
    foreach ($e in $Ext) {
        foreach ($f in (Get-ChildItem -LiteralPath $Path -Recurse -File -Filter ('*' + $e) -ErrorAction SilentlyContinue)) {
            [void]$files.Add($f)
        }
    }
} else {
    foreach ($f in (Get-Item -Path $Path -ErrorAction SilentlyContinue)) {
        if ($f.PSIsContainer) { continue }
        [void]$files.Add($f)
    }
}

if ($files.Count -eq 0) { Write-Output '没有匹配的文件'; Write-Output 'DONE'; exit 0 }

$need = 0
$fixed = 0
foreach ($f in ($files | Sort-Object FullName)) {
    if (Test-HasBom $f.FullName) { continue }
    $need++
    if ($Check) {
        Write-Output ('缺 BOM: ' + $f.FullName)
        continue
    }
    # 按 UTF-8（无 BOM 也能正确解）读原文，再带 BOM 写回
    $text = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
    $enc = New-Object Text.UTF8Encoding($true)
    [IO.File]::WriteAllText($f.FullName, $text, $enc)
    Write-Output ('已补 BOM: ' + $f.FullName)
    $fixed++
}

Write-Output ''
if ($Check) {
    Write-Output ("检查了 {0} 个文件，缺 BOM 的 {1} 个。" -f $files.Count, $need)
    if ($need -gt 0) { Write-Output 'FAIL —— 有文件缺 BOM，别用 powershell.exe 跑它们，先去掉 -Check 修一遍。'; exit 1 }
    Write-Output 'OK —— 全部带 BOM。'
    exit 0
}
Write-Output ("检查了 {0} 个文件，补了 {1} 个 BOM。" -f $files.Count, $fixed)
Write-Output 'DONE'
exit 0
