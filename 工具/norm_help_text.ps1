# =============================================================================
#  norm_help_text.ps1 —— 把 tia_help_extract.ps1 的输出整理成【可搜索】的纯文本
#
#  为什么需要它（2026-10-21 踩过）：
#    tia_help_extract.ps1 为了还原手册里"参数的数据类型"那种【按列排的表】，
#    会把【每个字】之间都塞一个制表符 —— "实例数据块" 实际写成
#    "实<TAB>例<TAB>数<TAB>据<TAB>块"。词与词之间的空格是一个【真正的空格字符】。
#    这对 manual_catalog.ps1 按列还原是对的；
#    但产物直接拿去 grep 会【一个字都搜不到】（连 TechnologicalObject 都 0 命中），
#    看起来像个能用的全文，其实是个搜不到的全文 —— 别直接给人用。
#
#  本脚本做的事：把制表符全部删掉。
#    因为词间空格本来是真空格，删完制表符就是正常可读、可搜的文本。
#    "O<TAB>p<TAB>e<TAB>n" → "Open"；"的<TAB> <TAB>A" → "的 A"（空格保留）
#
#  用法：
#    powershell.exe -NoProfile -ExecutionPolicy Bypass -File norm_help_text.ps1 `
#        -In <tia_help_extract 的产物.txt> -Out <可搜索.txt>
#
#  注意：本脚本【不要】用于 manual_catalog.ps1 的输入（那边要的就是带制表符的列格式）。
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$In,
    [Parameter(Mandatory = $true)][string]$Out
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $In)) { Write-Output ('找不到输入文件：' + $In); exit 1 }

$text = [IO.File]::ReadAllText($In, [Text.Encoding]::UTF8)

# ① 去掉每个字之间的制表符（词间空格是真空格，删完就还原了）
$norm = $text -replace "`t", ''

# ② 只清行尾空白。行首【别动】—— 手册靠行首缩进表示层级
$norm = ($norm -split "`r?`n" | ForEach-Object { $_.TrimEnd() }) -join "`r`n"

# ③ 写 UTF-8 带 BOM：PS 5.1 的 Get-Content 不带 -Encoding 也能正确读
[IO.File]::WriteAllText($Out, $norm, (New-Object Text.UTF8Encoding($true)))

$srcMb = [math]::Round((Get-Item -LiteralPath $In).Length / 1MB, 2)
$dstMb = [math]::Round((Get-Item -LiteralPath $Out).Length / 1MB, 2)
Write-Output ('已整理：' + $In + '  (' + $srcMb + ' MB)')
Write-Output ('     →  ' + $Out + '  (' + $dstMb + ' MB)')
Write-Output 'DONE'
